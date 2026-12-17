import Foundation
import Metal
import os

/// The app's one OpenGL ES context: ANGLE on Metal. It has no window surface: projectM
/// renders into `SceneTexture`s, Metal textures GL also sees, and `MetalPresenter` draws
/// those into the windows' Metal layers.
///
/// Unlike CGL, an EGL context can be current on only one thread at a time, so every GL call
/// goes through `withCurrent`, which also serializes them: the render thread, preset loads
/// and scene resizes on the main thread.
final class GLContext: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.projectmac.app", category: "GLContext")

    let display: EGLDisplay
    private let context: EGLContext
    /// ANGLE's Metal device: textures it renders into must be made on this one.
    let device: MTLDevice
    private let lock = NSRecursiveLock()

    init?() {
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
    func withCurrent<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        let wasCurrent = eglGetCurrentContext() == context
        if !wasCurrent { eglMakeCurrent(display, nil, nil, context) }
        defer { if !wasCurrent { eglMakeCurrent(display, nil, nil, nil) } }
        return try body()
    }

    // GPU-side ordering between ANGLE's Metal command queue and ours, through an
    // MTLSharedEvent (EGL_ANGLE_metal_shared_event_sync), so neither the CPU nor either
    // queue waits longer than the work it depends on. Both inside `withCurrent`.

    /// `event` is signalled with `value` once the GL commands issued so far have finished.
    /// Flushes, so they're submitted.
    func signal(_ event: MTLSharedEvent, value: UInt64) {
        guard let sync = makeSync(event, value: value, condition: nil) else { return }
        glFlush()
        eglDestroySync(display, sync) // deferred by EGL until it has signalled
    }

    /// GL commands issued after this wait (on the GPU) until `event` reaches `value`.
    func wait(for event: MTLSharedEvent, value: UInt64) {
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

/// A Metal texture that projectM renders into through GL (an EGLImage over it, attached to
/// `framebuffer`) and `MetalPresenter` samples. Rows run bottom-up in GL terms (row 0 is the
/// bottom of the picture), which is also row 0 of the Metal texture.
/// Create and drop it inside `GLContext.withCurrent`.
final class SceneTexture {
    let metal: MTLTexture
    let texture: GLuint
    let framebuffer: GLuint
    private let image: EGLImage
    private let display: EGLDisplay

    var width: GLsizei { GLsizei(metal.width) }
    var height: GLsizei { GLsizei(metal.height) }

    init?(gl: GLContext, width: Int, height: Int) {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .renderTarget]
        descriptor.storageMode = .private
        guard let metal = gl.device.makeTexture(descriptor: descriptor),
              let image = eglCreateImage(gl.display, nil, EGLenum(EGL_METAL_TEXTURE_ANGLE),
                                         Unmanaged.passUnretained(metal).toOpaque(), [EGLAttrib(EGL_NONE)])
        else { return nil }
        self.metal = metal
        self.image = image
        display = gl.display
        var texture: GLuint = 0, framebuffer: GLuint = 0
        glGenTextures(1, &texture)
        glBindTexture(GLenum(GL_TEXTURE_2D), texture)
        glEGLImageTargetTexture2DOES(GLenum(GL_TEXTURE_2D), image)
        glTexParameteri(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_MIN_FILTER), GL_LINEAR)
        glTexParameteri(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_MAG_FILTER), GL_LINEAR)
        glBindTexture(GLenum(GL_TEXTURE_2D), 0)
        glGenFramebuffers(1, &framebuffer)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), framebuffer)
        glFramebufferTexture2D(GLenum(GL_FRAMEBUFFER), GLenum(GL_COLOR_ATTACHMENT0), GLenum(GL_TEXTURE_2D), texture, 0)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)
        self.texture = texture
        self.framebuffer = framebuffer
    }

    deinit {
        var (t, f) = (texture, framebuffer)
        glDeleteFramebuffers(1, &f)
        glDeleteTextures(1, &t)
        eglDestroyImage(display, image)
    }
}
