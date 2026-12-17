// ANGLE (Metal backend) + GLES libprojectM smoke test and fps benchmark.
// One window, one preset, synthetic audio, swap interval 0, prints the renderer and fps.
// Build: tools/angle-test/build.sh (makes vendor/angle-test/angle-test and cgl-test)
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#ifdef CGL  // baseline: desktop GL 4.1 core on macOS's OpenGL-over-Metal layer (run.sh defines GL_SILENCE_DEPRECATION)
#include <OpenGL/gl3.h>
#else
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <EGL/eglext_angle.h>
#include <GLES3/gl3.h>
#endif
#include <math.h>
#include <projectM-4/projectM.h>

#ifndef CGL
static void *loadProc(const char *name, void *user) { return (void *)eglGetProcAddress(name); }

static void die(const char *what) {
    fprintf(stderr, "%s failed, EGL error 0x%x\n", what, eglGetError());
    exit(1);
}
#endif

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc < 3) { fprintf(stderr, "usage: angle-test <preset.milk> <textures dir> [seconds]\n"); return 2; }
        const char *preset = argv[1], *textures = argv[2];
        double seconds = argc > 3 ? atof(argv[3]) : 10;

        NSApplication *app = NSApplication.sharedApplication;
        app.activationPolicy = NSApplicationActivationPolicyRegular;
        NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1280, 720)
                                                       styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                         backing:NSBackingStoreBuffered defer:NO];
        NSView *view = window.contentView;
#ifndef CGL
        // The layer must be in place before the window is shown, or presentation stays vsync-locked.
        view.wantsLayer = YES;
        CAMetalLayer *layer = [CAMetalLayer layer];
        layer.contentsScale = window.backingScaleFactor;
        view.layer = layer;
#endif
        [window center];
        [window makeKeyAndOrderFront:nil];
        [app activateIgnoringOtherApps:YES];
        [app finishLaunching];

#ifdef CGL
        window.title = @"CGL baseline";
        NSOpenGLPixelFormatAttribute pfAttrs[] = {NSOpenGLPFAOpenGLProfile, NSOpenGLProfileVersion4_1Core,
                                                  NSOpenGLPFAColorSize, 24, NSOpenGLPFAAlphaSize, 8,
                                                  NSOpenGLPFADoubleBuffer, NSOpenGLPFAAccelerated, 0};
        NSOpenGLContext *gl = [[NSOpenGLContext alloc] initWithFormat:[[NSOpenGLPixelFormat alloc] initWithAttributes:pfAttrs]
                                                         shareContext:nil];
        gl.view = view;
        [gl makeCurrentContext];
        GLint zero = 0;
        [gl setValues:&zero forParameter:NSOpenGLContextParameterSwapInterval];
        projectm_handle pm = projectm_create();
#else
        window.title = @"ANGLE Metal test";

        EGLAttrib displayAttrs[] = {EGL_PLATFORM_ANGLE_TYPE_ANGLE, EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE, EGL_NONE};
        EGLDisplay dpy = eglGetPlatformDisplay(EGL_PLATFORM_ANGLE_ANGLE, (void *)EGL_DEFAULT_DISPLAY, displayAttrs);
        if (dpy == EGL_NO_DISPLAY || !eglInitialize(dpy, NULL, NULL)) die("eglInitialize");

        EGLint configAttrs[] = {EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
                                EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT, EGL_SURFACE_TYPE, EGL_WINDOW_BIT, EGL_NONE};
        EGLConfig config;
        EGLint count = 0;
        if (!eglChooseConfig(dpy, configAttrs, &config, 1, &count) || count == 0) die("eglChooseConfig");

        EGLint contextAttrs[] = {EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE};
        EGLContext ctx = eglCreateContext(dpy, config, EGL_NO_CONTEXT, contextAttrs);
        if (ctx == EGL_NO_CONTEXT) die("eglCreateContext");
        EGLSurface surface = eglCreateWindowSurface(dpy, config, (__bridge EGLNativeWindowType)layer, NULL);
        if (surface == EGL_NO_SURFACE) die("eglCreateWindowSurface");
        if (!eglMakeCurrent(dpy, surface, surface, ctx)) die("eglMakeCurrent");
        eglSwapInterval(dpy, 0);
        projectm_handle pm = projectm_create_with_opengl_load_proc(loadProc, NULL);
#endif
        printf("GL_RENDERER: %s\nGL_VERSION:  %s\n", glGetString(GL_RENDERER), glGetString(GL_VERSION));
        if (!pm) { fprintf(stderr, "projectm_create failed\n"); return 1; }
        NSSize px = [view convertSizeToBacking:view.bounds.size];
        projectm_set_window_size(pm, (size_t)px.width, (size_t)px.height);
        projectm_set_texture_search_paths(pm, &textures, 1);
        projectm_set_preset_locked(pm, true);
        projectm_set_fps(pm, 60);
        projectm_load_preset_file(pm, preset, false);
        printf("Preset: %s\nSize: %.0fx%.0f px\n", preset, px.width, px.height);

        // Render into our own texture, as the app does, so the timed part never waits for a drawable.
        GLint w = (GLint)px.width, h = (GLint)px.height;
        GLuint tex, fbo;
        glGenTextures(1, &tex);
        glBindTexture(GL_TEXTURE_2D, tex);
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, w, h, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
        glGenFramebuffers(1, &fbo);
        glBindFramebuffer(GL_FRAMEBUFFER, fbo);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex, 0);
        glBindFramebuffer(GL_FRAMEBUFFER, 0);

        // Synthetic audio: a 110 Hz tone with a 2 Hz kick envelope, 735 stereo frames per frame (44.1 kHz / 60).
        enum { FRAMES = 735 };
        float pcm[FRAMES * 2];
        double phase = 0, t = 0;
        double start = CACurrentMediaTime(), warmup = 2, measureStart = 0;
        long frames = 0;
        // NOPRESENT=1: never touch the window, so nothing can wait on vsync or a drawable.
        bool present = !getenv("NOPRESENT");
        double renderTime = 0;  // render + glFinish only: the GPU cost, whatever presentation is capped at
        while (window.isVisible) {
            NSEvent *event;
            while ((event = [app nextEventMatchingMask:NSEventMaskAny untilDate:nil inMode:NSDefaultRunLoopMode dequeue:YES]))
                [app sendEvent:event];

            for (int i = 0; i < FRAMES; i++, t += 1.0 / 44100) {
                float env = expf(-8 * fmod(t, 0.5));
                phase += 2 * M_PI * 110 / 44100;
                pcm[2 * i] = pcm[2 * i + 1] = 0.8f * env * sinf(phase);
            }
            projectm_pcm_add_float(pm, pcm, FRAMES, PROJECTM_STEREO);
            double r0 = CACurrentMediaTime();
            projectm_opengl_render_frame_fbo(pm, fbo);
            glFinish();
            double r1 = CACurrentMediaTime();
            if (present) {
                glBindFramebuffer(GL_READ_FRAMEBUFFER, fbo);
                glBindFramebuffer(GL_DRAW_FRAMEBUFFER, 0);
                glBlitFramebuffer(0, 0, w, h, 0, 0, w, h, GL_COLOR_BUFFER_BIT, GL_NEAREST);
#ifdef CGL
                [gl flushBuffer];
#else
                eglSwapBuffers(dpy, surface);
#endif
            }

            double now = CACurrentMediaTime() - start;
            if (now < warmup) continue;
            if (measureStart == 0) measureStart = now;
            frames++;
            renderTime += r1 - r0;
            if (now - measureStart >= seconds) break;
        }
        double elapsed = CACurrentMediaTime() - start - measureStart;
        printf("fps: %.1f presented (%ld frames in %.1f s, after %.0f s warmup)\n", frames / elapsed, frames, elapsed, warmup);
        printf("render: %.2f ms/frame (%.0f fps if not presentation-bound)\n", 1000 * renderTime / frames, frames / renderTime);

        projectm_destroy(pm);
#ifndef CGL
        eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        eglTerminate(dpy);
#endif
    }
    return 0;
}
