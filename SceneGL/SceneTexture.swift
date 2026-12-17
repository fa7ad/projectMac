internal import CANGLE
import Metal

/// A Metal texture that projectM renders into through GL (an EGLImage over it, attached to
/// `framebuffer`) and the app's Metal presenter samples. Rows run bottom-up in GL terms (row 0
/// is the bottom of the picture), which is also row 0 of the Metal texture.
/// Create, use and drop it inside `GLContext.withCurrent`.
public final class SceneTexture {
    public let metal: MTLTexture
    /// The GL framebuffer to render into (`projectm_opengl_render_frame_fbo`).
    public let framebuffer: UInt32
    let texture: GLuint
    private let image: EGLImage
    private let display: EGLDisplay

    public var width: Int { metal.width }
    public var height: Int { metal.height }

    public init?(gl: GLContext, width: Int, height: Int) {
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

    /// Replaces the whole picture with `pixels` (one RGBA8 word per pixel, `width`×`height`,
    /// bottom row first), e.g. the span test pattern.
    public func upload(_ pixels: [UInt32]) {
        glBindTexture(GLenum(GL_TEXTURE_2D), texture)
        glTexSubImage2D(GLenum(GL_TEXTURE_2D), 0, 0, 0, GLsizei(width), GLsizei(height),
                        GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), pixels)
        glBindTexture(GLenum(GL_TEXTURE_2D), 0)
    }

    deinit {
        var (t, f) = (texture, framebuffer)
        glDeleteFramebuffers(1, &f)
        glDeleteTextures(1, &t)
        eglDestroyImage(display, image)
    }
}

/// Reads a whole scene back, scaled down to `size`×`size` RGBA8 texels (bottom row first), for
/// the OSC colour and onset analysis. A fixed-size offscreen target the scene is blitted into,
/// so the result represents the entire picture. Create and use it inside `GLContext.withCurrent`.
public final class SceneSampler {
    public let size: Int
    private var framebuffer: GLuint = 0
    private var renderbuffer: GLuint = 0

    public init(size: Int) {
        self.size = size
        glGenRenderbuffers(1, &renderbuffer)
        glBindRenderbuffer(GLenum(GL_RENDERBUFFER), renderbuffer)
        glRenderbufferStorage(GLenum(GL_RENDERBUFFER), GLenum(GL_RGBA8), GLsizei(size), GLsizei(size))
        glGenFramebuffers(1, &framebuffer)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), framebuffer)
        glFramebufferRenderbuffer(GLenum(GL_FRAMEBUFFER), GLenum(GL_COLOR_ATTACHMENT0), GLenum(GL_RENDERBUFFER), renderbuffer)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)
    }

    /// Syncs the CPU with the GPU (`glReadPixels`); a PBO would avoid that if it ever matters.
    public func read(_ scene: SceneTexture) -> [UInt8] {
        let side = GLsizei(size)
        glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), scene.framebuffer)
        glBindFramebuffer(GLenum(GL_DRAW_FRAMEBUFFER), framebuffer)
        glBlitFramebuffer(0, 0, GLint(scene.width), GLint(scene.height), 0, 0, side, side,
                          GLbitfield(GL_COLOR_BUFFER_BIT), GLenum(GL_LINEAR))
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), framebuffer)
        glReadPixels(0, 0, side, side, GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), &pixels)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)
        return pixels
    }
}
