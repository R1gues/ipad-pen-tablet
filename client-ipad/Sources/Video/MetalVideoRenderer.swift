import CoreVideo
import Foundation
import Metal
import QuartzCore

final class MetalVideoRenderer: @unchecked Sendable {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private var textureCache: CVMetalTextureCache?
    private weak var metalLayer: CAMetalLayer?

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 texCoord;
    };

    struct ViewportUniforms {
        float2 scale;
        float2 offset;
    };

    vertex VertexOut videoVertex(
        uint vid [[vertex_id]],
        constant ViewportUniforms &u [[buffer(0)]]
    ) {
        const float2 pos[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        const float2 uv[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0)
        };
        VertexOut out;
        out.position = float4(pos[vid] * u.scale + u.offset, 0.0, 1.0);
        out.texCoord = uv[vid];
        return out;
    }

    fragment float4 videoFragment(
        VertexOut in [[stage_in]],
        texture2d<float> yTex [[texture(0)]],
        texture2d<float> uvTex [[texture(1)]]
    ) {
        constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        float y = (yTex.sample(s, in.texCoord).r - (16.0 / 255.0)) * (255.0 / 219.0);
        float2 uv = uvTex.sample(s, in.texCoord).rg - float2(0.5, 0.5);

        float r = y + 1.402 * uv.y;
        float g = y - 0.344136 * uv.x - 0.714136 * uv.y;
        float b = y + 1.772 * uv.x;
        return float4(saturate(float3(r, g, b)), 1.0);
    }
    """

    private struct ViewportUniforms {
        var scale: SIMD2<Float>
        var offset: SIMD2<Float>
    }

    init?(layer: CAMetalLayer) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue()
        else {
            return nil
        }
        self.device = device
        self.commandQueue = queue
        self.metalLayer = layer

        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true

        guard let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
              let vFunc = library.makeFunction(name: "videoVertex"),
              let fFunc = library.makeFunction(name: "videoFragment")
        else {
            return nil
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vFunc
        desc.fragmentFunction = fFunc
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm

        guard let state = try? device.makeRenderPipelineState(descriptor: desc) else {
            return nil
        }
        self.pipelineState = state

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        self.textureCache = cache
    }

    func render(
        pixelBuffer: CVPixelBuffer,
        viewSize: CGSize,
        zoomScale: CGFloat,
        panOffset: CGPoint
    ) {
        guard let layer = metalLayer,
              let cache = textureCache,
              let drawable = layer.nextDrawable(),
              viewSize.width > 1,
              viewSize.height > 1
        else {
            return
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return }

        var yTexRef: CVMetalTexture?
        var uvTexRef: CVMetalTexture?

        let yStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pixelBuffer,
            nil,
            .r8Unorm,
            width,
            height,
            0,
            &yTexRef
        )
        let uvStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pixelBuffer,
            nil,
            .rg8Unorm,
            width / 2,
            height / 2,
            1,
            &uvTexRef
        )
        guard yStatus == kCVReturnSuccess,
              uvStatus == kCVReturnSuccess,
              let yTex = yTexRef.flatMap(CVMetalTextureGetTexture),
              let uvTex = uvTexRef.flatMap(CVMetalTextureGetTexture)
        else {
            return
        }

        let videoRect = Self.computeVideoRect(
            videoSize: CGSize(width: width, height: height),
            in: CGRect(origin: .zero, size: viewSize),
            zoomScale: zoomScale,
            panOffset: panOffset
        )

        let scaleX = Float(videoRect.width / viewSize.width)
        let scaleY = Float(videoRect.height / viewSize.height)
        let offsetX = Float(((videoRect.midX / viewSize.width) * 2.0) - 1.0)
        let offsetY = Float(1.0 - ((videoRect.midY / viewSize.height) * 2.0))
        var uniforms = ViewportUniforms(
            scale: SIMD2<Float>(scaleX, scaleY),
            offset: SIMD2<Float>(offsetX, offsetY)
        )

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)

        guard let cmdBuf = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: pass)
        else {
            return
        }

        encoder.setRenderPipelineState(pipelineState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<ViewportUniforms>.stride, index: 0)
        encoder.setFragmentTexture(yTex, index: 0)
        encoder.setFragmentTexture(uvTex, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    static func computeVideoRect(
        videoSize: CGSize,
        in bounds: CGRect,
        zoomScale: CGFloat,
        panOffset: CGPoint
    ) -> CGRect {
        guard videoSize.width > 0, videoSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return bounds
        }
        let videoAspect = videoSize.width / videoSize.height
        let viewAspect = bounds.width / bounds.height

        var baseW = bounds.width
        var baseH = bounds.height
        if videoAspect > viewAspect {
            baseH = bounds.width / videoAspect
        } else {
            baseW = bounds.height * videoAspect
        }

        let w = baseW * zoomScale
        let h = baseH * zoomScale
        let x = (bounds.width - w) * 0.5 + panOffset.x
        let y = (bounds.height - h) * 0.5 + panOffset.y
        return CGRect(x: x, y: y, width: w, height: h)
    }
}
