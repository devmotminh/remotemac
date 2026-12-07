import IOSurface
import Metal
import QuartzCore

/// Draws a session's IOSurface framebuffer into a CAMetalLayer. The surface is wrapped as a Metal texture
/// without copying: the RDP engine writes dirty regions into it in place and each present samples it.
@MainActor
final class MetalFrameRenderer {
    /// Device, queue and pipeline shared by every session view.
    private final class Shared {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let pipeline: MTLRenderPipelineState

        init?() {
            guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
            do {
                let library = try device.makeLibrary(source: MetalFrameRenderer.shaderSource, options: nil)
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = library.makeFunction(name: "frame_vertex")
                descriptor.fragmentFunction = library.makeFunction(name: "frame_fragment")
                descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
                pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            } catch {
                appLog.error("Metal pipeline creation failed: \(error.localizedDescription, privacy: .public)")
                return nil
            }
            self.device = device
            self.queue = queue
        }
    }

    private static let shared = Shared()

    private nonisolated static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct VOut { float4 position [[position]]; float2 uv; };
    // rect = (left, top, right, bottom) in normalised device coordinates.
    vertex VOut frame_vertex(uint vid [[vertex_id]], constant float4 &rect [[buffer(0)]]) {
        float2 uv = float2((vid & 1) ? 1.0 : 0.0, (vid & 2) ? 1.0 : 0.0);
        VOut out;
        out.position = float4(mix(rect.x, rect.z, uv.x), mix(rect.y, rect.w, uv.y), 0.0, 1.0);
        out.uv = uv;
        return out;
    }
    fragment float4 frame_fragment(VOut in [[stage_in]], texture2d<float> frame [[texture(0)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        return float4(frame.sample(s, in.uv).rgb, 1.0);
    }
    """

    private var surface: IOSurfaceRef?
    private var texture: MTLTexture?

    static var device: MTLDevice? { shared?.device }

    /// Size of the current framebuffer in pixels, or zero before the first frame.
    var surfaceSize: CGSize {
        guard let surface else { return .zero }
        return CGSize(width: IOSurfaceGetWidth(surface), height: IOSurfaceGetHeight(surface))
    }

    /// Points the renderer at a framebuffer. A new texture is made only when the surface itself changes;
    /// returns true in that case.
    @discardableResult
    func setSurface(_ newSurface: IOSurfaceRef) -> Bool {
        if let surface, surface === newSurface, texture != nil { return false }
        surface = newSurface
        texture = Self.makeTexture(for: newSurface)
        return true
    }

    func clear() {
        surface = nil
        texture = nil
    }

    /// Draws the frame aspect-fitted into the layer's drawable (letterboxed in black). `onPresented` runs on
    /// the main queue with the host time (seconds) at which the frame reached the display, or 0 when the
    /// window server dropped it. Returns false when nothing was drawn.
    @discardableResult
    func draw(in layer: CAMetalLayer, onPresented: (@MainActor (CFTimeInterval) -> Void)? = nil) -> Bool {
        guard let shared = Self.shared, let texture else { return false }
        let drawableSize = layer.drawableSize
        guard drawableSize.width >= 1, drawableSize.height >= 1, let drawable = layer.nextDrawable(),
              let commands = shared.queue.makeCommandBuffer() else { return false }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return false }

        let fit = SessionGeometry.fitRect(content: surfaceSize, in: CGRect(origin: .zero, size: drawableSize))
        var rect = SIMD4<Float>(
            Float(fit.minX / drawableSize.width * 2 - 1),
            Float(fit.maxY / drawableSize.height * 2 - 1),
            Float(fit.maxX / drawableSize.width * 2 - 1),
            Float(fit.minY / drawableSize.height * 2 - 1))
        encoder.setRenderPipelineState(shared.pipeline)
        encoder.setVertexBytes(&rect, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        if let onPresented {
            drawable.addPresentedHandler { presented in
                let time = presented.presentedTime
                DispatchQueue.main.async { MainActor.assumeIsolated { onPresented(time) } }
            }
        }
        commands.present(drawable)
        commands.commit()
        return true
    }

    private static func makeTexture(for surface: IOSurfaceRef) -> MTLTexture? {
        guard let device = shared?.device else { return nil }
        let format: MTLPixelFormat
        switch IOSurfaceGetPixelFormat(surface) {
        case 0, 0x4247_5241: format = .bgra8Unorm   // unspecified or 'BGRA'
        case 0x5247_4241: format = .rgba8Unorm      // 'RGBA'
        case let other:
            appLog.error("Unsupported IOSurface pixel format \(other, privacy: .public)")
            return nil
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: IOSurfaceGetWidth(surface), height: IOSurfaceGetHeight(surface), mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        return device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0)
    }
}
