import AppKit
import SwiftUI
import Synchronization

extension NSScreen {
    /// Identifies a display across launches (its `CGDirectDisplayID` isn't stable).
    var spanKey: String {
        let id = (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return "\(id)" }
        return CFUUIDCreateString(nil, uuid) as String
    }
}

/// A rectangle of the scene texture in normalized 0...1 coordinates (origin bottom-left,
/// like the texture). `.full` is the whole scene.
struct SceneRegion: Sendable {
    var x0 = 0.0, y0 = 0.0, x1 = 1.0, y1 = 1.0
    static let full = SceneRegion()

    /// Pixel rectangle of a `sw`×`sh` scene to draw into a `dw`×`dh` destination: this
    /// region, centre-cropped to the destination's aspect ratio (aspect-fill).
    func fillRect(scene sw: Double, _ sh: Double, dest dw: Double, _ dh: Double)
        -> (x0: GLint, y0: GLint, x1: GLint, y1: GLint) {
        var (a0, b0, a1, b1) = (x0 * sw, y0 * sh, x1 * sw, y1 * sh)
        let (rw, rh) = (a1 - a0, b1 - b0)
        if rw * dh > dw * rh { // region wider than destination: crop the sides
            let mid = (a0 + a1) / 2, half = rh * dw / dh / 2
            (a0, a1) = (mid - half, mid + half)
        } else {
            let mid = (b0 + b1) / 2, half = rw * dh / dw / 2
            (b0, b1) = (mid - half, mid + half)
        }
        return (GLint(a0.rounded()), GLint(b0.rounded()), GLint(a1.rounded()), GLint(b1.rounded()))
    }
}

/// Mirrors the visualizer into extra ordinary windows: "New Mirror Window" opens one you
/// can drag to another display and fullscreen like any window. Each window's GL view has
/// its own context *sharing* the main one's objects, so it can sample `ProjectMGLView`'s
/// scene texture. The scene is rendered once; every mirror aspect-fills a blit of it, so
/// presets, audio and OSC stay single.
///
/// Main thread: window lifecycle. CVDisplayLink thread: `draw`, which only takes a
/// snapshot of `windows` and then the per-context lock.
final class MirrorController: @unchecked Sendable {
    private let windows = Mutex<[MirrorWindow]>([])
    private weak var mainView: ProjectMGLView?
    /// For the keys mirror windows share with the main window (set by `AppCoordinator`).
    weak var coordinator: AppCoordinator?

    // Span mode (Display > Span Across Displays): the scene is one canvas covering every
    // display side by side, each display showing its slice. Written on the main thread,
    // read by the render thread (`ProjectMGLView`) for the canvas size and its own slice.
    private let spanState = Mutex<(canvas: (width: Int, height: Int), main: SceneRegion)?>(nil)
    /// Windows showing a slice. `owned` ones were created by span mode and are closed with it;
    /// the others are mirror windows the user opened on that display, which just get a slice.
    private var spanWindows: [(key: String, window: MirrorWindow, owned: Bool)] = [] // main thread
    private var spanSignature = "" // everything the slices depend on; a change re-slices
    /// Displays whose window the user closed while spanning: no new window is made there
    /// until span mode is turned off and on again.
    private var spanDeclined: Set<String> = []
    private var isReleasingSpanWindows = false
    /// Show `SpanTestPattern` instead of the preset (render thread reads it).
    let testPattern = Atomic<Bool>(false)
    /// Fired on the main thread when span mode turns on/off, for the menu checkmark.
    var onSpanChanged: ((Bool) -> Void)?

    var isSpanning: Bool { spanState.withLock { $0 != nil } }
    /// Pixel size of the whole canvas while spanning (before render scale), else nil.
    var spanCanvas: (width: Int, height: Int)? { spanState.withLock { $0?.canvas } }
    /// The slice the main window shows.
    var mainRegion: SceneRegion { spanState.withLock { $0?.main } ?? .full }

    /// Called from `ProjectMGLView.prepareOpenGL`, once its context exists.
    func attach(mainView: ProjectMGLView) {
        self.mainView = mainView
        // Re-slice when displays are added/removed/rearranged or the main window changes display.
        let relayout: @Sendable (Notification) -> Void = { [weak self] _ in
            DispatchQueue.main.async { self?.relayoutSpan() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: nil, using: relayout)
        // Every Settings change lands here, and a slider drag sends dozens a second; a relayout
        // resizes the scene texture, so run at most one per interval (it reads the latest values).
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { [weak self] _ in
            DispatchQueue.main.async {
                self?.scheduleRelayout()
                self?.syncMirrorFullscreen()
            }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification, object: nil, queue: nil) { [weak self] n in
            let isMain = (n.object as? NSWindow) === self?.mainView?.window
            if isMain { DispatchQueue.main.async { self?.relayoutSpan() } }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveMirrors() }
        }
        DispatchQueue.main.async { self.restoreMirrors() }
    }

    /// The mirrors the user opened (not span mode's or the main cover), for the next launch.
    @MainActor
    private func saveMirrors() {
        let entries: [[String: Any]] = windows.withLock { $0 }.filter { !$0.isSpanOwned && !$0.isMainCover }.compactMap { mirror in
            guard let key = mirror.screen?.spanKey else { return nil }
            var entry: [String: Any] = ["display": key, "fullscreen": mirror.isVisualizerFullscreen]
            if let frame = mirror.windowedFrame { entry["frame"] = NSStringFromRect(frame) }
            return entry
        }
        UserDefaults.standard.set(entries, forKey: AppSettingsKeys.savedMirrors)
    }

    /// Reopens the saved mirrors, each on its own display. One whose display is gone goes to a
    /// display with no window of ours yet, or is dropped (and so not saved again) if none is free.
    @MainActor
    private func restoreMirrors() {
        guard let ctx = mainView?.openGLContext,
              let saved = UserDefaults.standard.array(forKey: AppSettingsKeys.savedMirrors) as? [[String: Any]] else { return }
        let screens = NSScreen.screens
        var taken = Set([mainView?.window?.screen?.spanKey].compactMap { $0 })
        var placed: [(screen: NSScreen, entry: [String: Any])] = []
        var homeless: [[String: Any]] = []
        for entry in saved {
            if let screen = screens.first(where: { $0.spanKey == entry["display"] as? String }) {
                placed.append((screen, entry))
                taken.insert(screen.spanKey)
            } else {
                homeless.append(entry)
            }
        }
        for var entry in homeless {
            guard let screen = screens.first(where: { !taken.contains($0.spanKey) }) else { break }
            taken.insert(screen.spanKey)
            entry["frame"] = nil // it was on the old display
            placed.append((screen, entry))
        }
        for (screen, entry) in placed {
            let mirror = makeMirror(sharing: ctx)
            if let frame = (entry["frame"] as? String).map(NSRectFromString) {
                mirror.setFrame(frame, display: false)
            } else {
                mirror.center(on: screen)
            }
            mirror.makeKeyAndOrderFront(nil)
            if entry["fullscreen"] as? Bool == true { mirror.toggleFullScreen(nil) }
        }
    }

    /// Main thread: how much the scene (`width`×`height` pixels) must grow so that every
    /// mirror's aspect-fill crop of it has at least one scene pixel per screen pixel.
    @MainActor
    func coverFactor(width: Double, height: Double) -> Double {
        windows.withLock { $0 }.reduce(1) { factor, mirror in
            let backing = mirror.glView.convertToBacking(mirror.glView.bounds)
            return max(factor, backing.width / width, backing.height / height)
        }
    }

    @MainActor
    func setSpan(_ on: Bool) {
        spanSignature = ""
        spanDeclined = []
        guard on else { return endSpan() }
        buildSpan()
    }

    private var relayoutScheduled = false

    // Borderless fullscreen for the main window. It's a SwiftUI window, so it can't be turned
    // into a borderless one that still gets keys, and a titled window can't cover the notch.
    // Instead a borderless mirror window covers its display, showing the main window's slice
    // of the scene (all of it unless spanning), and the main window stays underneath.
    private var mainCover: MirrorWindow?
    private var isLeavingMainNativeFullscreen = false

    /// Whether Esc should leave fullscreen rather than close the window: the window is
    /// fullscreen, or it's the main window with the borderless cover up (the main window can
    /// be the key one under it, e.g. right after launch).
    @MainActor
    func isFullscreen(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return window.isVisualizerFullscreen || (mainCover != nil && (window === mainView?.window || window === mainCover))
    }

    /// F, double-click and Esc in any visualizer window.
    @MainActor
    func toggleFullscreen(of window: NSWindow?) {
        guard let window else { return }
        if window === mainView?.window || window === mainCover { toggleMainFullscreen() } else { window.toggleFullScreen(nil) }
    }

    /// Borderless for the main window ("all windows" in Settings).
    private var mainWantsBorderless: Bool { AppSettingsKeys.borderlessForMain }

    /// Main window fullscreen: native, or borderless per the settings.
    @MainActor
    func toggleMainFullscreen() {
        guard let main = mainView?.window else { return }
        if mainCover != nil {
            closeMainCover()
        } else if main.styleMask.contains(.fullScreen) {
            main.toggleFullScreen(nil)
        } else if mainWantsBorderless, let screen = main.screen, let ctx = mainView?.openGLContext {
            let cover = makeMirror(sharing: ctx)
            cover.isMainCover = true
            cover.onToggleFullscreen = { [weak self] in MainActor.assumeIsolated { self?.toggleMainFullscreen() } }
            cover.glView.setRegion(mainRegion)
            cover.setFrameOrigin(screen.frame.origin)
            cover.makeKeyAndOrderFront(nil)
            cover.enterBorderless(on: screen)
            if let coordinator { cover.showOverlays(of: coordinator) }
            NSApp.activate() // at launch the app may not be active yet, and keys would go nowhere
            mainCover = cover
        } else {
            main.toggleFullScreen(nil)
        }
    }

    @MainActor
    private func closeMainCover() {
        guard let cover = mainCover else { return }
        mainCover = nil
        cover.close()
    }

    /// The main window follows the borderless setting too when it is flipped while fullscreen.
    @MainActor
    private func syncMainFullscreen() {
        guard let main = mainView?.window, !isLeavingMainNativeFullscreen else { return }
        let wantBorderless = mainWantsBorderless
        if wantBorderless, main.styleMask.contains(.fullScreen) {
            isLeavingMainNativeFullscreen = true
            var token: NSObjectProtocol?
            token = NotificationCenter.default.addObserver(forName: NSWindow.didExitFullScreenNotification, object: main, queue: .main) { [weak self] _ in
                if let token { NotificationCenter.default.removeObserver(token) }
                MainActor.assumeIsolated {
                    self?.isLeavingMainNativeFullscreen = false
                    self?.toggleMainFullscreen() // not native any more, so this opens the cover
                }
            }
            main.toggleFullScreen(nil)
        } else if !wantBorderless, mainCover != nil {
            closeMainCover()
            main.toggleFullScreen(nil)
        }
    }

    /// Applies the borderless-fullscreen setting to mirrors that are already fullscreen.
    @MainActor
    private func syncMirrorFullscreen() {
        windows.withLock { $0 }.forEach { $0.syncFullscreenMode() }
        syncMainFullscreen()
    }

    @MainActor
    private func scheduleRelayout() {
        guard isSpanning, !relayoutScheduled else { return }
        relayoutScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.relayoutScheduled = false
            self?.relayoutSpan()
        }
    }

    @MainActor
    private func relayoutSpan() {
        guard isSpanning else { return }
        buildSpan()
    }

    @MainActor
    private func endSpan() {
        let was = isSpanning
        releaseSpanWindows()
        spanState.withLock { $0 = nil }
        mainCover?.glView.setRegion(.full)
        if was { mainView?.reshape() }
        onSpanChanged?(false)
    }

    /// Slices the canvas per `AppSettingsKeys.spanLayout`. Every layout is a rectangle per
    /// display in some common unit; the canvas is the bounding box of those, at the pixel
    /// density of the sharpest display, and a display's region is its rectangle within it.
    @MainActor
    private func buildSpan() {
        let screens = NSScreen.screens.sorted { $0.frame.minX < $1.frame.minX }
        guard let mainView, let mainScreen = mainView.window?.screen, screens.count > 1 else { return endSpan() }
        let defaults = UserDefaults.standard
        let layout = defaults.string(forKey: AppSettingsKeys.spanLayout) ?? "displays"
        let tuning = screens.map { s in let t = Self.tuning(for: s); return "\(t.scale),\(t.offset),\(t.offsetX)" }.joined(separator: "|")
        let adoptable = screens.map { adoptableMirrors(on: $0).map { ObjectIdentifier($0).hashValue } }
        let signature = "\(layout)|\(screens.map(\.frame))|\(mainScreen.frame)|\(tuning)|\(Self.physicalFactors(for: screens))|\(adoptable)|\(spanDeclined.sorted())"
        guard signature != spanSignature else { return }
        spanSignature = signature

        let rects = Self.tuned(Self.spanRects(for: screens, layout: layout), screens: screens)
        let bounds = rects.dropFirst().reduce(rects[0]) { $0.union($1) }
        let pixelsPerUnit = zip(screens, rects).map { $0.frame.width * $0.backingScaleFactor / $1.width }.max()!
        let canvas = (width: Int((bounds.width * pixelsPerUnit).rounded()), height: Int((bounds.height * pixelsPerUnit).rounded()))
        let slices = zip(screens, rects).map { screen, r in
            (screen, SceneRegion(x0: (r.minX - bounds.minX) / bounds.width, y0: (r.minY - bounds.minY) / bounds.height,
                                 x1: (r.maxX - bounds.minX) / bounds.width, y1: (r.maxY - bounds.minY) / bounds.height))
        }
        let mainRegion = slices.first { $0.0 == mainScreen }?.1 ?? .full
        spanState.withLock { $0 = (canvas, mainRegion) }
        mainCover?.glView.setRegion(mainRegion)

        // Give every other display a window showing its slice: the user's own mirror if it has
        // one, else one of ours (unless they closed it), keeping ours across re-slices.
        let old = spanWindows
        var windowsNow: [(key: String, window: MirrorWindow, owned: Bool)] = []
        for (screen, region) in slices where screen != mainScreen {
            let key = screen.spanKey
            let theirs = adoptableMirrors(on: screen)
            let ours = old.first { $0.key == key && $0.owned }
            if !theirs.isEmpty {
                if let ours { closeSpanWindow(ours.window) }
                for mirror in theirs {
                    mirror.glView.setRegion(region)
                    windowsNow.append((key, mirror, false))
                }
            } else if let ours {
                ours.window.glView.setRegion(region)
                windowsNow.append(ours)
            } else if !spanDeclined.contains(key), let ctx = mainView.openGLContext {
                let mirror = makeMirror(sharing: ctx)
                mirror.isSpanOwned = true
                mirror.glView.setRegion(region)
                mirror.setFrameOrigin(screen.frame.origin)
                mirror.makeKeyAndOrderFront(nil)
                mirror.toggleFullScreen(nil) // borderless or native, like any mirror, per the setting
                windowsNow.append((key, mirror, true))
            }
        }
        for entry in old where !windowsNow.contains(where: { $0.window === entry.window }) {
            if entry.owned { closeSpanWindow(entry.window) } else { entry.window.glView.setRegion(.full) }
        }
        spanWindows = windowsNow
        mainView.reshape() // re-sizes the scene to the canvas
        onSpanChanged?(true)
    }

    /// A display's span tuning from Settings: picture size (1 = as laid out), vertical shift,
    /// and horizontal shift (moving a slice away from its neighbour skips the canvas hidden
    /// behind the bezels).
    private static func tuning(for screen: NSScreen) -> (scale: Double, offset: Double, offsetX: Double) {
        let defaults = UserDefaults.standard
        let scale = defaults.double(forKey: AppSettingsKeys.spanScaleKey(screen.spanKey))
        let offset = defaults.double(forKey: AppSettingsKeys.spanOffsetKey(screen.spanKey))
        let offsetX = defaults.double(forKey: AppSettingsKeys.spanOffsetXKey(screen.spanKey))
        return (scale > 0 ? min(max(scale, 0.5), 2) : 1, min(max(offset, -0.5), 0.5), min(max(offsetX, -0.5), 0.5))
    }

    /// How many canvas units each display must cover for things to be the same physical size
    /// on all of them, from the size each display reports (EDID). A display whose points are
    /// physically bigger covers more of the canvas (its picture comes out smaller): the
    /// reference is the display with the smallest points and gets 1. All 1 when the setting
    /// is off or any display doesn't report a size (some projectors and TVs don't).
    private static func physicalFactors(for screens: [NSScreen]) -> [Double] {
        let none = screens.map { _ in 1.0 }
        guard UserDefaults.standard.bool(forKey: AppSettingsKeys.spanPhysicalSize) else { return none }
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        let mmPerPoint = screens.map { screen -> Double in
            let id = (screen.deviceDescription[key] as? NSNumber)?.uint32Value ?? 0
            return CGDisplayScreenSize(id).width / screen.frame.width
        }
        guard mmPerPoint.allSatisfy({ $0 > 0 }), let reference = mmPerPoint.min() else { return none }
        return mmPerPoint.map { $0 / reference }
    }

    /// Applies each display's real-size factor and its tuning to its rectangle. Picture size
    /// below 1 makes a display cover more of the canvas (so its content looks smaller). A
    /// rectangle grows away from the seam, from the edge facing the middle of the arrangement,
    /// so it keeps touching its neighbour; vertically it grows upward from its bottom edge
    /// (displays usually share a bottom line, which is how macOS arranges them by default),
    /// then shifts by `offset` and `offsetX`. (With three or more displays the middle ones can
    /// overlap a neighbour slightly.)
    private static func tuned(_ rects: [CGRect], screens: [NSScreen]) -> [CGRect] {
        let middle = rects.dropFirst().reduce(rects[0]) { $0.union($1) }.midX
        let physical = physicalFactors(for: screens)
        return zip(zip(screens, rects), physical).map { pair, factor in
            let (screen, r) = pair
            let t = tuning(for: screen)
            let size = CGSize(width: r.width * factor / t.scale, height: r.height * factor / t.scale)
            let x = (r.midX < middle ? r.maxX - size.width : r.minX) + t.offsetX * r.width
            return CGRect(origin: CGPoint(x: x, y: r.minY + t.offset * r.height), size: size)
        }
    }

    /// One rectangle per screen (y up), in a unit shared by all of them.
    /// - `displays`: side by side at equal height, each at its own aspect ratio. Nothing is
    ///   cropped or left empty; arrangement and physical size are ignored.
    /// - `arrangement`: the frames from System Settings > Displays, in points, so vertical
    ///   offsets and gaps are honoured and uncovered canvas is simply not shown. Points are
    ///   not physical: a display in a scaled mode shows things bigger or smaller.
    private static func spanRects(for screens: [NSScreen], layout: String) -> [CGRect] {
        switch layout {
        case "arrangement":
            return screens.map(\.frame)
        default:
            var x = 0.0
            return screens.map { screen in
                let aspect = screen.frame.width / screen.frame.height
                defer { x += aspect }
                return CGRect(x: x, y: 0, width: aspect, height: 1)
            }
        }
    }

    /// Closes the windows span mode made and gives the others their whole picture back.
    @MainActor
    private func releaseSpanWindows() {
        for (_, window, owned) in spanWindows {
            if owned { closeSpanWindow(window) } else { window.glView.setRegion(.full) }
        }
        spanWindows = []
    }

    /// Closing a window ourselves must not count as the user closing it.
    @MainActor
    private func closeSpanWindow(_ window: MirrorWindow) {
        isReleasingSpanWindows = true
        window.close()
        isReleasingSpanWindows = false
    }

    /// Mirror windows the user opened that are on `screen`.
    @MainActor
    private func adoptableMirrors(on screen: NSScreen) -> [MirrorWindow] {
        windows.withLock { $0 }.filter { !$0.isSpanOwned && !$0.isMainCover && $0.screen?.spanKey == screen.spanKey }
    }

    @MainActor
    private func makeMirror(sharing ctx: NSOpenGLContext) -> MirrorWindow {
        let mirror = MirrorWindow(sharing: ctx)
        mirror.glView.onKeyDown = { [weak self, weak mirror] event in
            MainActor.assumeIsolated {
                guard let coordinator = self?.coordinator else { return false }
                return handleVisualizerKey(event, in: mirror, coordinator: coordinator)
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: mirror, queue: .main
        ) { [weak self, weak mirror] _ in
            guard let self else { return }
            self.windows.withLock { list in list.removeAll { $0 === mirror } }
            self.mainView?.reshape() // the scene may no longer need to cover it
            self.spanWindows.removeAll { $0.window === mirror }
            if mirror?.isMainCover == true {
                self.mainCover = nil
            } else if self.isSpanning, !self.isReleasingSpanWindows, let key = mirror?.screen?.spanKey {
                self.spanDeclined.insert(key) // closed on purpose: don't make another there
            }
            self.scheduleRelayout()
        }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeScreenNotification, object: mirror, queue: .main
        ) { [weak self] _ in self?.relayoutSpan() }
        mirror.glView.onBackingSizeChange = { [weak self] in self?.mainView?.reshape() }
        windows.withLock { $0.append(mirror) }
        return mirror
    }

    @MainActor
    func openMirrorWindow() {
        guard let ctx = mainView?.openGLContext else { return }
        let mirror = makeMirror(sharing: ctx)
        // On another display if there is one, straight to fullscreen there.
        let other = NSScreen.screens.first(where: { $0 != mainView?.window?.screen })
        if let other { mirror.center(on: other) }
        mirror.makeKeyAndOrderFront(nil)
        if other != nil { mirror.toggleFullScreen(nil) }
    }

    /// CVDisplayLink thread, after the main view's frame is flushed (so the texture's
    /// commands are submitted before another context reads it).
    func draw(texture: GLuint, width: GLsizei, height: GLsizei, boost: Float) {
        let current = windows.withLock { $0 }
        for mirror in current { mirror.glView.draw(texture: texture, width: width, height: height, boost: boost) }
    }

    /// Each mirror's display headroom, for the HDR boost.
    @MainActor
    func updateHeadroom() {
        for mirror in windows.withLock({ $0 }) { mirror.glView.headroom.value = HDR.headroom(of: mirror.screen) }
    }
}

private final class MirrorWindow: NSWindow {
    let glView: MirrorGLView

    init(sharing mainContext: NSOpenGLContext) {
        let size = NSSize(width: 960, height: 540)
        glView = MirrorGLView(frame: NSRect(origin: .zero, size: size), sharing: mainContext)
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable],
                   backing: .buffered, defer: false)
        title = "projectMac Mirror"
        contentView = glView
        contentAspectRatio = size
        isReleasedWhenClosed = false
        collectionBehavior = [.fullScreenPrimary]
        if HDR.isActive { colorSpace = HDR.colorSpace }
        center()
        // Borderless windows only stay above everything (menu bar included) while we're the
        // active app, so Cmd-Tab and clicking another app bring it in front, like a game.
        let center = NotificationCenter.default
        center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if self?.borderless != nil { self?.level = .normal } }
        }
        center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if self?.borderless != nil { self?.level = Self.borderlessLevel } }
        }
    }

    /// Above the menu bar, so a borderless window covers it and the notch band.
    private static let borderlessLevel = NSWindow.Level.mainMenu + 1

    /// Made by span mode (not opened by the user): otherwise an ordinary mirror, it follows the
    /// borderless setting too; the only difference is that span mode closes it.
    var isSpanOwned = false
    /// Covers the main window's display in borderless mode (see `MirrorController.toggleMainFullscreen`).
    var isMainCover = false
    private var overlayWindow: NSWindow?

    /// Puts the main window's overlays (debug, loading, audio error) over the scene, for the
    /// cover. A transparent child window rather than a subview: a view over an `NSOpenGLView`
    /// ends up under its surface. Call once the cover has its final frame.
    func showOverlays(of coordinator: AppCoordinator) {
        let overlay = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        overlay.isReleasedWhenClosed = false
        overlay.backgroundColor = .clear
        overlay.isOpaque = false
        overlay.hasShadow = false
        overlay.ignoresMouseEvents = true // clicks and keys stay with the cover
        // The hosting view goes inside a plain view: as the content view itself it would resize
        // the window to fit its content, and the window must span the whole cover.
        let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
        container.wantsLayer = true
        let hosting = NSHostingView(rootView: VisualizerOverlays(coordinator: coordinator))
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)
        overlay.contentView = container
        overlay.setFrame(frame, display: true)
        addChildWindow(overlay, ordered: .above)
        overlayWindow = overlay
    }

    override func close() {
        overlayWindow?.close()
        overlayWindow = nil
        super.close()
    }

    /// Set on the main cover: what double-click, the View menu and the like should do instead.
    var onToggleFullscreen: (() -> Void)?

    /// True between asking a native-fullscreen window to leave and it having left, so a second
    /// settings change in that window of time doesn't toggle it back in.
    private var isLeavingNativeFullscreen = false

    /// Set while in borderless fullscreen: what to put back on exit.
    private var borderless: (frame: NSRect, style: NSWindow.StyleMask, level: NSWindow.Level)?
    var isBorderless: Bool { borderless != nil }
    /// The frame to restore it to windowed: nil in native fullscreen, which keeps that itself.
    var windowedFrame: NSRect? { borderless?.frame ?? (styleMask.contains(.fullScreen) ? nil : frame) }

    func center(on screen: NSScreen) {
        let visible = screen.visibleFrame
        setFrameOrigin(NSPoint(x: visible.midX - frame.width / 2, y: visible.midY - frame.height / 2))
    }

    // A borderless window refuses key status by default, which would kill the keys.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// With the "borderless fullscreen" setting: a plain window covering the whole screen
    /// frame (menu bar, Dock and notch area included) instead of a native Space.
    override func toggleFullScreen(_ sender: Any?) {
        if let onToggleFullscreen { // the main cover: leaving it closes it, it isn't a window to keep
            onToggleFullscreen()
        } else if borderless != nil {
            leaveBorderless()
        } else if AppSettingsKeys.borderlessForMirrors,
                  !styleMask.contains(.fullScreen), let screen {
            enterBorderless(on: screen)
        } else {
            super.toggleFullScreen(sender)
        }
    }

    private func leaveBorderless() {
        guard let saved = borderless else { return }
        borderless = nil
        styleMask = saved.style
        level = saved.level
        setFrame(saved.frame, display: true)
        makeFirstResponder(glView)
    }

    /// Makes an already fullscreen window follow the "borderless fullscreen" setting, so
    /// flipping it takes effect on open mirrors, not just the next time `F` is pressed.
    /// The main cover is left alone (the controller handles the main window).
    func syncFullscreenMode() {
        guard !isMainCover, !isLeavingNativeFullscreen else { return }
        let wantBorderless = AppSettingsKeys.borderlessForMirrors
        if wantBorderless, styleMask.contains(.fullScreen) {
            // Leave the native Space first; once it has finished, fill the screen without one.
            isLeavingNativeFullscreen = true
            var token: NSObjectProtocol?
            token = NotificationCenter.default.addObserver(forName: NSWindow.didExitFullScreenNotification, object: self, queue: .main) { [weak self] _ in
                if let token { NotificationCenter.default.removeObserver(token) }
                guard let self else { return }
                self.isLeavingNativeFullscreen = false
                if let screen = self.screen { self.enterBorderless(on: screen) }
            }
            super.toggleFullScreen(nil)
        } else if !wantBorderless, borderless != nil {
            leaveBorderless()
            super.toggleFullScreen(nil)
        }
    }

    func enterBorderless(on screen: NSScreen) {
        borderless = (frame, styleMask, level)
        styleMask = .borderless
        level = Self.borderlessLevel
        setFrame(screen.frame, display: true)
        makeKeyAndOrderFront(nil) // a borderless window isn't key by default; without it keys go elsewhere
        makeFirstResponder(glView) // changing styleMask drops first responder, so F would go nowhere
    }

    // Titled windows get pushed below the menu bar; the borderless one must not be.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        borderless == nil ? super.constrainFrameRect(frameRect, to: screen) : frameRect
    }
}

/// Aspect-fills the shared scene texture. All GL happens under the context lock.
private final class MirrorGLView: NSOpenGLView {
    private var readFramebuffer: GLuint = 0
    private var expandPass: ExpandPass? // HDR only; created lazily in this view's context
    let headroom = AtomicFloat(1) // this window's display headroom, set by `updateHeadroom`
    private var backingSize = (width: GLint(1), height: GLint(1)) // under the context lock
    private var region = SceneRegion.full // under the context lock

    func setRegion(_ r: SceneRegion) {
        guard let ctx = openGLContext else { return }
        ctx.lock()
        region = r
        ctx.unlock()
    }

    init(frame: NSRect, sharing mainContext: NSOpenGLContext) {
        let format = ProjectMGLView.makePixelFormat()
        super.init(frame: frame, pixelFormat: format)!
        openGLContext = NSOpenGLContext(format: format, share: mainContext)
        wantsBestResolutionOpenGLSurface = true
        wantsExtendedDynamicRangeOpenGLSurface = HDR.isActive
        // Don't block the render thread on this display's vsync as well as the main one's.
        openGLContext?.setValues([0], for: .swapInterval)
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    override var acceptsFirstResponder: Bool { true }

    private let cursorHider = CursorAutoHider()

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        cursorHider.updateTracking(on: self)
    }

    override func mouseMoved(with event: NSEvent) { cursorHider.poke(self) }

    override func mouseDown(with event: NSEvent) {
        cursorHider.poke(self)
        if event.clickCount == 2 { window?.toggleFullScreen(nil) } else { super.mouseDown(with: event) }
    }

    /// Set by `MirrorController`; the same key handling as the main window.
    var onKeyDown: ((NSEvent) -> Bool)?

    override func keyDown(with event: NSEvent) {
        cursorHider.poke(self)
        if onKeyDown?(event) != true { super.keyDown(with: event) }
    }

    override func reshape() {
        super.reshape()
        updateBackingSize()
    }

    // `reshape` can run before the view has a window/screen, which measures at 1x; these
    // re-measure once the real backing scale is known (and when it changes).
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateBackingSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBackingSize()
    }

    /// Set by `MirrorController`: the scene grows to cover the largest mirror.
    var onBackingSizeChange: (() -> Void)?

    private func updateBackingSize() {
        guard let ctx = openGLContext else { return }
        ctx.lock()
        ctx.update()
        let backing = convertToBacking(bounds)
        let size = (GLint(backing.width), GLint(backing.height))
        let changed = size != backingSize
        backingSize = size
        ctx.unlock()
        // After unlocking: the render thread takes the main lock, then this one.
        if changed { onBackingSizeChange?() }
    }

    func draw(texture: GLuint, width: GLsizei, height: GLsizei, boost: Float) {
        guard let ctx = openGLContext else { return }
        ctx.lock()
        defer { ctx.unlock() }
        ctx.makeCurrentContext()
        if HDR.isActive && expandPass == nil { expandPass = ExpandPass() }
        // This view's slice of the scene, centre-cropped to the destination's aspect ratio.
        let (sw, sh) = (Double(width), Double(height))
        let r = region.fillRect(scene: sw, sh, dest: Double(backingSize.width), Double(backingSize.height))

        if let expandPass {
            expandPass.draw(texture: texture,
                            uvOffset: (Float(r.x0) / Float(width), Float(r.y0) / Float(height)),
                            uvScale: (Float(r.x1 - r.x0) / Float(width), Float(r.y1 - r.y0) / Float(height)),
                            peak: HDR.peak(boost: boost, headroom: headroom.value), width: backingSize.width, height: backingSize.height)
        } else {
            if readFramebuffer == 0 { glGenFramebuffers(1, &readFramebuffer) }
            glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), readFramebuffer)
            glFramebufferTexture2D(GLenum(GL_READ_FRAMEBUFFER), GLenum(GL_COLOR_ATTACHMENT0), GLenum(GL_TEXTURE_2D), texture, 0)
            glBindFramebuffer(GLenum(GL_DRAW_FRAMEBUFFER), 0)
            glBlitFramebuffer(
                r.x0, r.y0, r.x1, r.y1,
                0, 0, backingSize.width, backingSize.height,
                GLbitfield(GL_COLOR_BUFFER_BIT), GLenum(GL_LINEAR)
            )
        }
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)
        ctx.flushBuffer()
    }
}
