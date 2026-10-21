import SwiftUI

struct ProjectMViewRepresentable: NSViewRepresentable {
    let coordinator: AppCoordinator

    func makeNSView(context: Context) -> ProjectMGLView {
        let view = ProjectMGLView(frame: .zero,
                                  pixelFormat: ProjectMGLView.makePixelFormat())!
        view.coordinator = coordinator
        // Before the GL surface exists: set later (in prepareOpenGL), it only took effect
        // once AppKit rebuilt the surface, e.g. after moving the window to another display.
        view.wantsBestResolutionOpenGLSurface = true
        view.wantsExtendedDynamicRangeOpenGLSurface = HDR.isActive
        return view
    }

    func updateNSView(_ nsView: ProjectMGLView, context: Context) {}
}
