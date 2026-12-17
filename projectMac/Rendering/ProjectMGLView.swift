import AppKit
import CoreVideo
import Metal
import QuartzCore
import Synchronization
import os

/// The main visualizer view. projectM renders through OpenGL ES (ANGLE on Metal, `GLContext`)
/// into `scene`, a Metal texture; `MetalPresenter` then draws it into this view's
/// `CAMetalLayer` and every mirror's, on the CVDisplayLink thread.
final class ProjectMGLView: NSView {

    // Touched from both the main and CVDisplayLink threads; safe by construction (the
    // display link's lifecycle), not by isolation.
    private var displayLink: CVDisplayLink?
    private var pm: projectm_handle?
    private(set) var gl: GLContext?
    private(set) var presenter: MetalPresenter?
    private let metalLayer = CAMetalLayer()

    /// Set by `ProjectMViewRepresentable.makeNSView` before the view reaches a window, so
    /// non-nil by the time anything here can fire.
    var coordinator: AppCoordinator!

    private let logger = Logger(subsystem: "com.projectmac.app", category: "ProjectMGLView")

    // CVDisplayLink thread only: FPS counting, and the audio peak between FPS samples.
    private var frameCount = 0
    private var lastFPSSampleTime = CFAbsoluteTimeGetCurrent()
    private var peakSinceLastSample: Float = 0

    // CVDisplayLink thread only: lets a broadcast re-enable reset the audio analyzers,
    // whose sample-counted windows would otherwise span the gap.
    private var wasBroadcasting = false

    // Widened from 8 so k-means (DominantColor) has enough texels to resolve clusters.
    private let colorSampleSize: GLsizei = 32
    // Offscreen target `readFramebufferPixels` blits the whole frame down into,
    // so the average represents the entire scene rather than one small patch of it.
    private var sceneSampleFramebuffer: GLuint = 0
    private var sceneSampleRenderbuffer: GLuint = 0

    // projectM renders into this rather than a window, so every window (this one, mirrors,
    // span slices) can draw it. Sized by `updateWindowSize`; replaced and read only inside
    // `gl.withCurrent`.
    private var scene: SceneTexture?
    // The last frame's presentation, for a resize to wait on before dropping `scene`.
    private var lastCommandBuffer: MTLCommandBuffer?
    // GPU-side handoff of `scene` between ANGLE's queue and the presenter's, per frame: GL
    // signals `frameValue + 1` when the scene is drawn, Metal waits for it and signals
    // `frameValue + 2` when done reading, which the next frame's GL waits for. Render thread.
    private var sceneEvent: MTLSharedEvent?
    private var frameValue: UInt64 = 0
    private var metalDoneValue: UInt64? // only set once a frame's command buffer is committed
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
            setupSceneSampleTarget()
            pm = projectm_create_with_opengl_load_proc({ name, _ in
                name.flatMap { eglGetProcAddress($0) }.map { unsafeBitCast($0, to: UnsafeMutableRawPointer.self) }
            }, nil)
            updateWindowSize()
        }
        if let pm {
            // Informational only, for presets' own calculations; CVDisplayLink drives the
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
            guard let self, self.renderScale != self.appliedRenderScale else { return }
            self.reshape()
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
        var maxSide: GLint = 0
        glGetIntegerv(GLenum(GL_MAX_TEXTURE_SIZE), &maxSide) // 200% of a big display can exceed it
        // Shrink both sides by the same factor if the larger exceeds the texture limit (keeps the aspect).
        let fit = min(1, Double(maxSide) / (Double(max(base.width, base.height)) * scale))
        let w = max(1, Int(Double(base.width) * scale * fit))
        let h = max(1, Int(Double(base.height) * scale * fit))
        if scene?.width != GLsizei(w) || scene?.height != GLsizei(h) {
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

    private func startDisplayLink() {
        CVDisplayLinkCreateWithActiveCGDisplays(&displayLink)
        guard let dl = displayLink else { return }
        CVDisplayLinkSetOutputCallback(dl, { _, _, _, _, _, ctx -> CVReturn in
            Unmanaged<ProjectMGLView>.fromOpaque(ctx!).takeUnretainedValue().renderFrame()
            return kCVReturnSuccess
        }, Unmanaged.passUnretained(self).toOpaque())
        CVDisplayLinkStart(dl)
    }

    private func renderFrame() {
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
            if broadcastEnabled {
                coordinator.sceneReducer.processFrame(pixels: readFramebufferPixels(scene), gridSize: Int(colorSampleSize))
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

    private var patternSize: (width: GLsizei, height: GLsizei) = (0, 0)

    /// Puts `SpanTestPattern` on the scene texture instead of rendering the preset. The
    /// texture only needs writing when the pattern is first shown or the scene is resized.
    private func drawTestPattern(_ scene: SceneTexture) {
        guard patternSize != (scene.width, scene.height) else { return }
        patternSize = (scene.width, scene.height)
        let pixels = SpanTestPattern.rgba(width: Int(scene.width), height: Int(scene.height))
        glBindTexture(GLenum(GL_TEXTURE_2D), scene.texture)
        glTexSubImage2D(GLenum(GL_TEXTURE_2D), 0, 0, 0, scene.width, scene.height,
                        GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), pixels)
        glBindTexture(GLenum(GL_TEXTURE_2D), 0)
    }

    /// Allocates the fixed-size offscreen target `readFramebufferPixels` blits into.
    /// Sized once — `glBlitFramebuffer` rescales into it regardless of source size.
    private func setupSceneSampleTarget() {
        glGenRenderbuffers(1, &sceneSampleRenderbuffer)
        glBindRenderbuffer(GLenum(GL_RENDERBUFFER), sceneSampleRenderbuffer)
        glRenderbufferStorage(GLenum(GL_RENDERBUFFER), GLenum(GL_RGBA8), colorSampleSize, colorSampleSize)

        glGenFramebuffers(1, &sceneSampleFramebuffer)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), sceneSampleFramebuffer)
        glFramebufferRenderbuffer(GLenum(GL_FRAMEBUFFER), GLenum(GL_COLOR_ATTACHMENT0), GLenum(GL_RENDERBUFFER), sceneSampleRenderbuffer)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)
    }

    /// Downsamples the whole scene into `sceneSampleFramebuffer` and reads it back as a raw
    /// RGBA8 texel array. The one GL-bound step that can't move off the render thread; inside
    /// `gl.withCurrent`.
    private func readFramebufferPixels(_ scene: SceneTexture) -> [UInt8] {
        glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), scene.framebuffer)
        glBindFramebuffer(GLenum(GL_DRAW_FRAMEBUFFER), sceneSampleFramebuffer)
        glBlitFramebuffer(
            0, 0, scene.width, scene.height,
            0, 0, colorSampleSize, colorSampleSize,
            GLbitfield(GL_COLOR_BUFFER_BIT), GLenum(GL_LINEAR)
        )

        var pixels = [UInt8](repeating: 0, count: Int(colorSampleSize * colorSampleSize) * 4)
        glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), sceneSampleFramebuffer)
        glReadPixels(0, 0, colorSampleSize, colorSampleSize, GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), &pixels)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)

        return pixels
    }

    private func sampleFPS() -> Int? {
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
        if let dl = displayLink { CVDisplayLinkStop(dl) }
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        if let dl = displayLink { CVDisplayLinkStart(dl) }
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
        if let dl = displayLink { CVDisplayLinkStop(dl) }
        coordinator.stop()
        gl?.withCurrent {
            if let pm { projectm_destroy(pm) }
            scene = nil
        }
    }
}
