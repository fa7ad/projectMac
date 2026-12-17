import AppKit
import Metal
import QuartzCore
import SceneGL

/// Puts the scene texture on screen: draws a crop of it into a window's `CAMetalLayer` (the
/// main window, each mirror and span slice), boosting highlights when HDR is on. Render thread
/// only, apart from `configure`.
final class MetalPresenter: @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState

    /// What every layer draws in: 8-bit for SDR, half-float extended linear sRGB for HDR.
    static var pixelFormat: MTLPixelFormat { HDR.isActive ? .rgba16Float : .bgra8Unorm }

    // Compiled at launch rather than built from a .metal file, so building needs no Metal
    // toolchain (a separate Xcode download). Draws a crop of the scene over the whole drawable
    // as one triangle; uv is in the texture's own terms (row 0 is the bottom of the picture,
    // as GL wrote it). HDR (peak > 0): decodes sRGB to linear light (the layer is extended
    // linear sRGB) and scales it up to `peak` over the top half of (encoded) luma, so
    // mid-tones and blacks pass unchanged.
    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct Params { float2 uvOffset; float2 uvScale; float peak; };
    struct VertexOut { float4 position [[position]]; float2 uv; };

    vertex VertexOut presentVertex(uint vid [[vertex_id]], constant Params &p [[buffer(0)]]) {
        float2 pos = float2((vid << 1) & 2, vid & 2);
        VertexOut out;
        out.position = float4(pos * 2.0 - 1.0, 0.0, 1.0);
        out.uv = p.uvOffset + pos * p.uvScale;
        return out;
    }

    fragment float4 presentFragment(VertexOut in [[stage_in]], texture2d<float> scene [[texture(0)]],
                                    constant Params &p [[buffer(0)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float3 c = scene.sample(s, in.uv).rgb;
        if (p.peak == 0.0) return float4(c, 1.0);
        float3 linear = mix(c / 12.92, pow((c + 0.055) / 1.055, float3(2.4)), step(0.04045, c));
        float luma = dot(c, float3(0.2126, 0.7152, 0.0722));
        return float4(linear * mix(1.0, p.peak, smoothstep(0.5, 1.0, luma)), 1.0);
    }
    """

    /// The Swift side of the shader's `Params` (same layout: float2, float2, float).
    private struct Params {
        var uvOffset: SIMD2<Float>
        var uvScale: SIMD2<Float>
        var peak: Float // 0 = SDR: pass the texture through
    }

    init?(device: MTLDevice) {
        guard let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.shaderSource, options: nil)
        else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "presentVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "presentFragment")
        descriptor.colorAttachments[0].pixelFormat = Self.pixelFormat
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
    }

    /// Sets up a view's layer to be drawn into. Main thread.
    static func configure(_ layer: CAMetalLayer, device: MTLDevice) {
        layer.device = device
        layer.pixelFormat = pixelFormat
        layer.framebufferOnly = true
        layer.isOpaque = true
        if HDR.isActive {
            layer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
            layer.wantsExtendedDynamicRangeContent = true
        }
    }

    /// Keeps a layer's drawable at its view's backing size.
    @MainActor
    static func resize(_ layer: CAMetalLayer, for view: NSView) {
        layer.contentsScale = view.window?.backingScaleFactor ?? layer.contentsScale
        let backing = view.convertToBacking(view.bounds).size
        layer.drawableSize = CGSize(width: max(1, backing.width), height: max(1, backing.height))
    }

    /// Encodes drawing `region` of `scene`, aspect-filled, into `layer`'s next drawable and its
    /// presentation. `peak` is the HDR highlight peak (ignored without HDR).
    func present(_ scene: SceneTexture, region: SceneRegion, into layer: CAMetalLayer,
                 peak: Float, on commandBuffer: MTLCommandBuffer) {
        guard let drawable = layer.nextDrawable() else { return }
        let (sw, sh) = (Double(scene.width), Double(scene.height))
        let r = region.fillRect(scene: sw, sh, dest: Double(drawable.texture.width), Double(drawable.texture.height))
        let offset = SIMD2(Float(Double(r.x0) / sw), Float(Double(r.y0) / sh))
        let scale = SIMD2(Float(Double(r.x1 - r.x0) / sw), Float(Double(r.y1 - r.y0) / sh))
        var params = Params(uvOffset: offset, uvScale: scale, peak: HDR.isActive ? peak : 0)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(pipeline)
        withUnsafeBytes(of: &params) { bytes in
            encoder.setVertexBytes(bytes.baseAddress!, length: bytes.count, index: 0)
            encoder.setFragmentBytes(bytes.baseAddress!, length: bytes.count, index: 0)
        }
        encoder.setFragmentTexture(scene.metal, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        commandBuffer.present(drawable)
    }
}
