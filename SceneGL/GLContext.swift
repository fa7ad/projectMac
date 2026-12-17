internal import CANGLE
import Foundation
import Metal
import os

// SceneGL: everything that calls OpenGL ES or EGL (ANGLE on Metal), in a module of its own.
// Its Swift sees only ANGLE's headers (CANGLE): in the app target, AppKit/QuartzCore/CoreVideo
// pull in Apple's deprecated OpenGL headers, and Clang merges those declarations with ANGLE's.
// The public API uses Swift types only, so the app needs no GL headers. Don't import AppKit,
// QuartzCore or CoreVideo here. Meant to be shared with an iOS app later.

/// The one OpenGL ES 3.0 context: ANGLE on its Metal backend, with no window surface.
/// projectM renders into `SceneTexture`s, Metal textures GL also sees, and the app presents
/// those with Metal.
///
/// Unlike CGL, an EGL context can be current on only one thread at a time, so every GL call
/// goes through `withCurrent`, which also serializes them: the render thread, preset loads
/// and scene resizes on the main thread.
public final class GLContext: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.projectmac.app", category: "GLContext")

    let display: EGLDisplay
    private let context: EGLContext
    /// ANGLE's Metal device: textures it renders into must be made on this one.
    public let device: MTLDevice
    private let lock = NSRecursiveLock()

    public init?() {
        let displayAttrs: [EGLAttrib] = [EGLAttrib(EGL_PLATFORM_ANGLE_TYPE_ANGLE),
                                         EGLAttrib(EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE), EGLAttrib(EGL_NONE)]
        guard let display = eglGetPlatformDisplay(EGLenum(EGL_PLATFORM_ANGLE_ANGLE), nil, displayAttrs),
              eglInitialize(display, nil, nil) == EGL_TRUE
        else { Self.fail("eglInitialize"); return nil }
        let contextAttrs: [EGLint] = [EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE]
        guard let context = eglCreateContext(display, nil, nil, contextAttrs)
        else { Self.fail("eglCreateContext"); return nil }

        var eglDevice: EGLAttrib = 0, mtlDevice: EGLAttrib = 0
        guard eglQueryDisplayAttribEXT(display, EGLint(EGL_DEVICE_EXT), &eglDevice) == EGL_TRUE,
              let devicePointer = EGLDeviceEXT(bitPattern: eglDevice),
              eglQueryDeviceAttribEXT(devicePointer, EGLint(EGL_METAL_DEVICE_ANGLE), &mtlDevice) == EGL_TRUE,
              let raw = UnsafeRawPointer(bitPattern: mtlDevice)
        else { Self.fail("querying ANGLE's Metal device"); return nil }

        self.display = display
        self.context = context
        self.device = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue() as! MTLDevice
        withCurrent {
            Self.logger.info("GL: \(String(cString: glGetString(GLenum(GL_RENDERER))), privacy: .public)")
        }
    }

    private static func fail(_ what: String) {
        logger.fault("\(what, privacy: .public) failed: EGL error \(String(eglGetError(), radix: 16), privacy: .public)")
    }

    /// Runs `body` with the context current on this thread, holding the context's lock.
    /// Nests: only the outermost call releases the context.
    public func withCurrent<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        let wasCurrent = eglGetCurrentContext() == context
        if !wasCurrent { eglMakeCurrent(display, nil, nil, context) }
        defer { if !wasCurrent { eglMakeCurrent(display, nil, nil, nil) } }
        return try body()
    }

    /// For `projectm_create_with_opengl_load_proc`: resolves GL functions through ANGLE.
    public static let loadProc: @convention(c) (UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? = { name, _ in
        name.flatMap { eglGetProcAddress($0) }.map { unsafeBitCast($0, to: UnsafeMutableRawPointer.self) }
    }

    /// The largest texture side GL allows. Inside `withCurrent`.
    public var maxTextureSize: Int {
        var size: GLint = 0
        glGetIntegerv(GLenum(GL_MAX_TEXTURE_SIZE), &size)
        return Int(size)
    }

    // GPU-side ordering between ANGLE's Metal command queue and ours, through an
    // MTLSharedEvent (EGL_ANGLE_metal_shared_event_sync), so neither the CPU nor either
    // queue waits longer than the work it depends on. Both inside `withCurrent`.

    /// `event` is signalled with `value` once the GL commands issued so far have finished.
    /// Flushes, so they're submitted.
    public func signal(_ event: MTLSharedEvent, value: UInt64) {
        guard let sync = makeSync(event, value: value, condition: nil) else { return }
        glFlush()
        eglDestroySync(display, sync) // deferred by EGL until it has signalled
    }

    /// GL commands issued after this wait (on the GPU) until `event` reaches `value`.
    public func wait(for event: MTLSharedEvent, value: UInt64) {
        guard let sync = makeSync(event, value: value, condition: EGL_SYNC_METAL_SHARED_EVENT_SIGNALED_ANGLE) else { return }
        eglWaitSync(display, sync, 0)
        eglDestroySync(display, sync)
    }

    private func makeSync(_ event: MTLSharedEvent, value: UInt64, condition: Int32?) -> EGLSync? {
        var attrs: [EGLAttrib] = [
            EGLAttrib(EGL_SYNC_METAL_SHARED_EVENT_OBJECT_ANGLE), EGLAttrib(bitPattern: Unmanaged.passUnretained(event).toOpaque()),
            EGLAttrib(EGL_SYNC_METAL_SHARED_EVENT_SIGNAL_VALUE_LO_ANGLE), EGLAttrib(value & 0xFFFF_FFFF),
            EGLAttrib(EGL_SYNC_METAL_SHARED_EVENT_SIGNAL_VALUE_HI_ANGLE), EGLAttrib(value >> 32),
        ]
        if let condition { attrs += [EGLAttrib(EGL_SYNC_CONDITION), EGLAttrib(condition)] }
        attrs.append(EGLAttrib(EGL_NONE))
        let sync = eglCreateSync(display, EGLenum(EGL_SYNC_METAL_SHARED_EVENT_ANGLE), attrs)
        if sync == nil {
            Self.logger.error("eglCreateSync failed: EGL error \(String(eglGetError(), radix: 16), privacy: .public)")
        }
        return sync
    }
}
