import Foundation

/// Shared between `@AppStorage` in `SettingsView` and
/// `AppCoordinator.applyPersistedSettings()`, so the two can't drift.
enum AppSettingsKeys {
    static let beatSensitivity = "beatSensitivity"
    static let presetDuration = "presetDuration"
    static let meshSizeX = "meshSizeX"
    static let meshSizeY = "meshSizeY"
    static let shufflePresets = "shufflePresets"
    static let broadcastSceneStream = "broadcastSceneStream"
    static let oscDestination = "oscDestination"
    static let hdrEnabled = "hdrEnabled" // read once at launch (pixel format)
    static let hdrBoost = "hdrBoost" // percent of the display's headroom
    /// "off" | "others" (mirror and span windows) | "all" (the main window too); read at toggle time.
    static let borderlessMode = "borderlessMode"
    static var borderlessForMirrors: Bool { UserDefaults.standard.string(forKey: borderlessMode) != "off" }
    static var borderlessForMain: Bool { UserDefaults.standard.string(forKey: borderlessMode) == "all" }

    /// Replaces the two older settings ("borderlessFullscreen" plus "borderlessMainWindow") with
    /// the one above, keeping what the user had. Run before the defaults are registered.
    static func migrateBorderlessSetting() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: borderlessMode) == nil,
              let old = defaults.object(forKey: "borderlessFullscreen") as? Bool else { return }
        let includesMain = defaults.object(forKey: "borderlessMainWindow") as? Bool ?? true
        defaults.set(old ? (includesMain ? "all" : "others") : "off", forKey: borderlessMode)
    }
    static let fullscreenOnLaunch = "fullscreenOnLaunch" // read once at launch
    /// The mirror windows open at quit (display, windowed frame, fullscreen), reopened at launch.
    static let savedMirrors = "savedMirrors"
    static let hideIdleCursor = "hideIdleCursor" // read at each mouse event
    static let hideCursorDelay = "hideCursorDelay" // seconds
    static let spanLayout = "spanLayout" // "displays" | "arrangement"
    static let renderScale = "renderScale" // scene pixels per window pixel (0.5...2)
    static let spanPhysicalSize = "spanPhysicalSize" // start from the displays' real sizes (default on)
    /// Per-display span tuning, keyed by `NSScreen.spanKey`: how big that display's picture is
    /// (1 = as laid out), its vertical shift as a fraction of its height, and its horizontal
    /// shift (bezels and gaps) as a fraction of its width.
    static func spanScaleKey(_ display: String) -> String { "spanScale.\(display)" }
    static func spanOffsetKey(_ display: String) -> String { "spanOffset.\(display)" }
    static func spanOffsetXKey(_ display: String) -> String { "spanOffsetX.\(display)" }
    static let defaultOSCDestination = "127.0.0.1:9000"

    static var defaults: [String: Any] {[
        beatSensitivity: 1.0,
        presetDuration: 15.0,
        meshSizeX: 96,
        meshSizeY: 72,
        shufflePresets: false,
        broadcastSceneStream: false,
        oscDestination: defaultOSCDestination,
        hdrEnabled: false,
        hdrBoost: 100.0,
        borderlessMode: "off",
        renderScale: 1.0,
        spanLayout: "displays",
        spanPhysicalSize: true,
        fullscreenOnLaunch: false,
        hideIdleCursor: true,
        hideCursorDelay: 2.5,
    ]}
}
