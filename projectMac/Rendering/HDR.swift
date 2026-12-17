import AppKit
import Synchronization

/// Opt-in HDR (extended dynamic range) output. Presets are authored for 0...1, so
/// nothing exceeds SDR white on its own: `MetalPresenter` boosts the bright parts of the
/// frame past 1.0 into half-float, extended-linear-sRGB layers (`Present.metal`), up to the
/// window's display's *potential* headroom. Deliberately not the current grant: where macOS
/// grants less (or none, e.g. an external display over HDMI without 10-bit), the boost still
/// gives a brighter, clipped-highlight look rather than none. Blacks are untouched (the boost
/// is gated on luma). Not true 10-bit HDR: projectM renders into RGBA8 targets (upstream
/// projectm#1024), so this stretches 8-bit steps. Read once at launch: the layers' pixel
/// format and the presenter's pipeline are set up for it.
enum HDR {
    /// Fixed for the process lifetime; read when the views set up their layers.
    static let isActive = UserDefaults.standard.bool(forKey: AppSettingsKeys.hdrEnabled)

    /// Linear peak for a highlight: `boost` (0...1) of the display's headroom above SDR white.
    static func peak(boost: Float, headroom: Float) -> Float {
        1 + boost * max(headroom - 1, 0)
    }

    /// The most headroom `screen` can give (1 on SDR displays). Main thread.
    static func headroom(of screen: NSScreen?) -> Float {
        Float(screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1)
    }
}

/// A float shared between the main thread (writer) and the render thread (reader).
final class AtomicFloat: @unchecked Sendable {
    private let bits: Atomic<UInt32>
    init(_ value: Float) { bits = Atomic(value.bitPattern) }
    var value: Float {
        get { Float(bitPattern: bits.load(ordering: .relaxed)) }
        set { bits.store(newValue.bitPattern, ordering: .relaxed) }
    }
}
