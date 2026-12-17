import AppKit
import Metal
import QuartzCore
import SceneGL
import Synchronization
import os

/// The main visualizer view. projectM renders through OpenGL ES (ANGLE on Metal, `GLContext`)
/// into `scene`, a Metal texture; `MetalPresenter` then draws it into this view's
/// `CAMetalLayer` and every mirror's, on the render thread.
///
/// The render thread is its own thread running a display link (`startDisplayLink`); it calls
/// `renderFrame`. Everything marked `nonisolated(unsafe)` below is shared with it: safe by
/// construction (set up before the link starts, or only touched inside `gl.withCurrent`, or
/// render thread only), not by isolation.
final class ProjectMGLView: NSView {

    private var displayLink: CADisplayLink?
    nonisolated(unsafe) private var pm: projectm_handle?
    nonisolated(unsafe) private(set) var gl: GLContext?
    nonisolated(unsafe) private(set) var presenter: MetalPresenter?
    nonisolated(unsafe) private let metalLayer = CAMetalLayer() // the render thread only asks it for drawables

    /// Set by `ProjectMViewRepresentable.makeNSView` before the view reaches a window, so
    /// non-nil by the time anything here can fire.
    nonisolated(unsafe) var coordinator: AppCoordinator!

    private let logger = Logger(subsystem: "com.projectmac.app", category: "ProjectMGLView")

    // Render thread only: FPS counting, and the audio peak between FPS samples.
    nonisolated(unsafe) private var frameCount = 0
    nonisolated(unsafe) private var lastFPSSampleTime = CFAbsoluteTimeGetCurrent()
    nonisolated(unsafe) private var peakSinceLastSample: Float = 0

    // Render thread only: lets a broadcast re-enable reset the audio analyzers,
    // whose sample-counted windows would otherwise span the gap.
    nonisolated(unsafe) private var wasBroadcasting = false

    // The whole scene scaled down for OSC colour analysis; 32×32 (widened from 8) so k-means
    // (DominantColor) has enough texels to resolve clusters.
    nonisolated(unsafe) private var sampler: SceneSampler?

    // projectM renders into this rather than a window, so every window (this one, mirrors,
    // span slices) can draw it. Sized by `updateWindowSize`; replaced and read only inside
    // `gl.withCurrent`.
    nonisolated(unsafe) private var scene: SceneTexture?
    // The last frame's presentation, for a resize to wait on before dropping `scene`.
    nonisolated(unsafe) private var lastCommandBuffer: MTLCommandBuffer?
    // GPU-side handoff of `scene` between ANGLE's queue and the presenter's, per frame: GL
    // signals `frameValue + 1` when the scene is drawn, Metal waits for it and signals
    // `frameValue + 2` when done reading, which the next frame's GL waits for. Render thread.
    nonisolated(unsafe) private var sceneEvent: MTLSharedEvent?
    nonisolated(unsafe) private var frameValue: UInt64 = 0
    nonisolated(unsafe) private var metalDoneValue: UInt64? // only set once a frame's command buffer is committed
    private var didSetUp = false
    private var didApplyLaunchFullscreen = false
    private var projectMSize = (0, 0) // what projectM was last told, to skip redundant resizes
    private var appliedRenderScale = 1.0 // main thread (reshape)
    /// This window's display headroom (HDR only), refreshed on the main thread.
    let headroom = AtomicFloat(1)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    override func makeBackingLayer() -> CALayer { metalLayer }

    override var acceptsFirstResponder: Bool { true }

    /// First time in a window: create the GL context, projectM and the presenter, then
    /// start rendering. The order matters, see CLAUDE.md ("Startup order").
    private func setUp() {
        guard let gl = GLContext(), let presenter = MetalPresenter(device: gl.device) else {
            logger.fault("No OpenGL ES (ANGLE) context or Metal presenter; nothing will render")
            return
        }
        self.gl = gl
        self.presenter = presenter
        sceneEvent = gl.device.makeSharedEvent()
        MetalPresenter.configure(metalLayer, device: gl.device)
        MetalPresenter.resize(metalLayer, for: self)

        gl.withCurrent {
            sampler = SceneSampler(size: 32)
            pm = projectm_create_with_opengl_load_proc(GLContext.loadProc, nil)
            updateWindowSize()
        }
        if let pm {
            // Informational only, for presets' own calculations; the display link drives the
            // real cadence at the display's native rate.
            projectm_set_fps(pm, 60)
            logger.debug("projectm_pcm_get_max_samples() = \(projectm_pcm_get_max_samples())")
            let manager = PresetManager(pm: pm, gl: gl)
            coordinator.attach(presetManager: manager)
            manager.start(shuffle: UserDefaults.standard.bool(forKey: AppSettingsKeys.shufflePresets))
            coordinator.applyPersistedSettings()
        }
        coordinator.mirrorController.attach(mainView: self)
        // Settings writes UserDefaults directly; re-size the scene when the scale changes.
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.renderScale != self.appliedRenderScale else { return }
                self.reshape()
            }
        }
        if HDR.isActive {
            // Polled: covers the window (or a mirror) moving to another display.
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let headroom = HDR.headroom(of: self.window?.screen)
                    if headroom != self.headroom.value {
                        self.logger.info("HDR headroom \(headroom) on \(self.window?.screen?.localizedName ?? "?", privacy: .public)")
                    }
                    self.headroom.value = headroom
                    self.coordinator.renderStats.hdrHeadroom = NSScreen.screens.map {
                        ($0.localizedName, $0.maximumExtendedDynamicRangeColorComponentValue,
                         $0.maximumPotentialExtendedDynamicRangeColorComponentValue)
                    }
                    self.coordinator.mirrorController.updateHeadroom()
                }
            }
        }
        startDisplayLink()
        coordinator.start()
    }

    /// Re-sizes the drawable and the scene to the view (and the mirrors, and span canvas).
    func reshape() {
        MetalPresenter.resize(metalLayer, for: self)
        // Inside the context: resizing the scene can't interleave with the render thread's frame.
        gl?.withCurrent { updateWindowSize() }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        reshape()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        reshape()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, !didSetUp {
            didSetUp = true
            setUp()
        }
        window?.makeFirstResponder(self)
        // The View menu's "Enter Full Screen" and the green button both send toggleFullScreen:
        // (the menu item down the responder chain, which reaches this view first), so they
        // follow the borderless setting like F and double-click do.
        if let zoom = window?.standardWindowButton(.zoomButton) {
            zoom.target = self
            zoom.action = #selector(toggleFullScreen(_:))
        }
        if !didApplyLaunchFullscreen, let window {
            didApplyLaunchFullscreen = true
            if UserDefaults.standard.bool(forKey: AppSettingsKeys.fullscreenOnLaunch) {
                // After the window is on screen; fullscreening from inside the view setup is ignored.
                DispatchQueue.main.async { [weak self] in
                    if !window.styleMask.contains(.fullScreen) { MainActor.assumeIsolated { self?.coordinator.mirrorController.toggleMainFullscreen() } }
                }
            }
        }
    }

    /// Inside `gl.withCurrent`.
    private func updateWindowSize() {
        let backing = convertToBacking(bounds)
        guard let pm, let gl else { return }
        let scale = renderScale
        appliedRenderScale = scale
        // While spanning, the scene is the canvas covering every display; otherwise this
        // window's shape, grown so the largest mirror isn't upscaled.
        let mirrors = coordinator.mirrorController
        let cover = mirrors.coverFactor(width: backing.width, height: backing.height)
        let base = mirrors.spanCanvas ?? (width: Int(backing.width * cover), height: Int(backing.height * cover))
        let maxSide = gl.maxTextureSize // 200% of a big display can exceed it
        // Shrink both sides by the same factor if the larger exceeds the texture limit (keeps the aspect).
        let fit = min(1, Double(maxSide) / (Double(max(base.width, base.height)) * scale))
        let w = max(1, Int(Double(base.width) * scale * fit))
        let h = max(1, Int(Double(base.height) * scale * fit))
        if scene?.width != w || scene?.height != h {
            lastCommandBuffer?.waitUntilCompleted() // Metal may still be reading the old one
            scene = SceneTexture(gl: gl, width: w, height: h)
            patternSize = (0, 0)
            if scene == nil { logger.error("Couldn't create a \(w)x\(h) scene texture") }
        }
        if projectMSize != (w, h) {
            projectMSize = (w, h)
            projectm_set_window_size(pm, w, h)
        }
    }

    /// Scene pixels per window pixel (Settings); presenting scales the scene to fit each window.
    private var renderScale: Double {
        let v = UserDefaults.standard.double(forKey: AppSettingsKeys.renderScale)
        return v > 0 ? min(v, 2) : 1
    }

    /// A screen's display link, not this view's: a view's can stop while the view is covered,
    /// and in borderless fullscreen the main window sits under the cover, which would freeze
    /// every window. It runs on its own high-priority thread and run loop, so main-thread work
    /// can't hold frames up.
    private func startDisplayLink() {
        guard let screen = window?.screen ?? NSScreen.main else { return }
        let link = screen.displayLink(target: RenderTick(self), selector: #selector(RenderTick.tick))
        displayLink = link
        nonisolated(unsafe) let unsafeLink = link // handed to the render thread, which owns it from here
        let thread = Thread {
            unsafeLink.add(to: .current, forMode: .common)
            RunLoop.current.run() // returns once the link is invalidated (deinit)
        }
        thread.name = "projectMac render"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// The display link's target. The link retains its target, so this holds the view weakly.
    private final class RenderTick: NSObject {
        nonisolated(unsafe) weak var view: ProjectMGLView?
        init(_ view: ProjectMGLView) { self.view = view }
        @objc func tick(_ link: CADisplayLink) { view?.renderFrame() }
    }

    /// Render thread.
    nonisolated private func renderFrame() {
        guard let gl, let presenter, let pm else { return }
        gl.withCurrent {
            guard let scene, let sceneEvent else { return }
            // Metal is done reading `scene` before GL draws into it again (a GPU wait).
            if let metalDoneValue { gl.wait(for: sceneEvent, value: metalDoneValue) }
            let broadcastEnabled = coordinator.sceneStreamBroadcaster.isEnabled.load(ordering: .relaxed)
            if broadcastEnabled && !wasBroadcasting { coordinator.sceneReducer.resetAudio() }
            wasBroadcasting = broadcastEnabled
            let sampleRate = coordinator.audioFeed.sampleRate
            let reducer = coordinator.sceneReducer
            coordinator.audioFeed.drainInto(pm: pm) { samples in
                guard broadcastEnabled else { return }
                // Beat/band analysis runs on the reducer's queue, off this thread.
                reducer.pushAudio(Array(samples), sampleRate: sampleRate, at: CFAbsoluteTimeGetCurrent())
            }
            peakSinceLastSample = max(peakSinceLastSample, coordinator.audioFeed.consumePeakLevel())
            if let fps = sampleFPS() {
                let stats = coordinator.renderStats
                let peak = peakSinceLastSample
                let overflows = coordinator.audioFeed.totalOverflowCount
                let backlog = coordinator.audioFeed.backlogFrames
                let capacityFrames = coordinator.audioFeed.capacityFrames
                peakSinceLastSample = 0
                DispatchQueue.main.async {
                    stats.fps = fps
                    stats.audioPeakLevel = peak
                    stats.audioOverflowCount = overflows
                    stats.audioBacklogFrames = backlog
                    stats.audioCapacityFrames = capacityFrames
                }
            }
            if coordinator.mirrorController.testPattern.load(ordering: .relaxed) {
                drawTestPattern(scene)
            } else {
                patternSize = (0, 0)
                projectm_opengl_render_frame_fbo(pm, scene.framebuffer)
            }
            if broadcastEnabled, let sampler {
                coordinator.sceneReducer.processFrame(pixels: sampler.read(scene), gridSize: sampler.size)
            }
            let (glDone, metalDone) = (frameValue + 1, frameValue + 2)
            frameValue += 2
            gl.signal(sceneEvent, value: glDone)

            guard let commandBuffer = presenter.queue.makeCommandBuffer() else { return }
            commandBuffer.encodeWaitForEvent(sceneEvent, value: glDone)
            let boost = coordinator.hdrBoost.value
            // The whole scene, or this window's slice of it while spanning displays.
            presenter.present(scene, region: coordinator.mirrorController.mainRegion, into: metalLayer,
                              peak: HDR.peak(boost: boost, headroom: headroom.value), on: commandBuffer)
            coordinator.mirrorController.present(scene, with: presenter, boost: boost, on: commandBuffer)
            commandBuffer.encodeSignalEvent(sceneEvent, value: metalDone)
            commandBuffer.commit()
            lastCommandBuffer = commandBuffer
            metalDoneValue = metalDone
        }
    }

    nonisolated(unsafe) private var patternSize = (width: 0, height: 0) // inside `gl.withCurrent`

    /// Puts `SpanTestPattern` on the scene texture instead of rendering the preset. The
    /// texture only needs writing when the pattern is first shown or the scene is resized.
    nonisolated private func drawTestPattern(_ scene: SceneTexture) {
        guard patternSize != (scene.width, scene.height) else { return }
        patternSize = (scene.width, scene.height)
        scene.upload(SpanTestPattern.rgba(width: scene.width, height: scene.height))
    }

    nonisolated private func sampleFPS() -> Int? {
        frameCount += 1
        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - lastFPSSampleTime
        guard elapsed >= 1.0 else { return nil }
        let fps = Int((Double(frameCount) / elapsed).rounded())
        frameCount = 0
        lastFPSSampleTime = now
        return fps
    }

    override func viewDidHide() {
        super.viewDidHide()
        displayLink?.isPaused = true
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        displayLink?.isPaused = false
    }

    private let cursorHider = CursorAutoHider()

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        cursorHider.updateTracking(on: self)
    }

    override func mouseMoved(with event: NSEvent) { cursorHider.poke(self) }

    @objc func toggleFullScreen(_ sender: Any?) {
        coordinator.mirrorController.toggleMainFullscreen()
    }

    override func mouseDown(with event: NSEvent) {
        cursorHider.poke(self)
        guard event.clickCount == 2 else {
            super.mouseDown(with: event)
            return
        }
        coordinator.mirrorController.toggleFullscreen(of: window)
    }

    override func keyDown(with event: NSEvent) {
        cursorHider.poke(self)
        if !handleVisualizerKey(event, in: window, coordinator: coordinator) { super.keyDown(with: event) }
    }

    /// `isolated` so teardown can touch main-actor state without an `unsafe` opt-out. A
    /// release off the main thread hops here first; the view outlives the body either way,
    /// so the display link always stops before dealloc.
    isolated deinit {
        displayLink?.invalidate() // also ends the render thread's run loop
        coordinator.stop()
        gl?.withCurrent {
            if let pm { projectm_destroy(pm) }
            scene = nil
        }
    }
}
