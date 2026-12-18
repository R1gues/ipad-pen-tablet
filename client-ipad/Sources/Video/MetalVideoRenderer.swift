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
        float2 halfSize;
        float2 center;
        float2 viewSize;
        float2 cosSin;
    };

    vertex VertexOut videoVertex(
        uint vid [[vertex_id]],
        constant ViewportUniforms &u [[buffer(0)]]
    ) {
        // Signs in UIKit Y-down space: (-1,-1)=top-left, (1,-1)=top-right, (-1,1)=bottom-left, (1,1)=bottom-right
        const float2 corner[4] = {
            float2(-1.0,  1.0),
            float2( 1.0,  1.0),
            float2(-1.0, -1.0),
            float2( 1.0, -1.0)
        };
        const float2 uv[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0)
        };

        float2 local = corner[vid] * u.halfSize;
        float c = u.cosSin.x;
        float s = u.cosSin.y;
        float2 rotated = float2(
            local.x * c - local.y * s,
            local.x * s + local.y * c
        );
        float2 viewPt = u.center + rotated;
        float ndcX = (viewPt.x / u.viewSize.x) * 2.0 - 1.0;
        float ndcY = 1.0 - (viewPt.y / u.viewSize.y) * 2.0;

        VertexOut out;
        out.position = float4(ndcX, ndcY, 0.0, 1.0);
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
        var halfSize: SIMD2<Float>
        var center: SIMD2<Float>
        var viewSize: SIMD2<Float>
        var cosSin: SIMD2<Float>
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

    func flushTextureCache() {
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    func render(
        pixelBuffer: CVPixelBuffer,
        viewSize: CGSize,
        zoomScale: CGFloat,
        panOffset: CGPoint,
        rotationRadians: CGFloat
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

        let baseSize = Self.computeBaseVideoSize(
            videoSize: CGSize(width: width, height: height),
            in: viewSize
        )
        let halfW = Float(baseSize.width * zoomScale * 0.5)
        let halfH = Float(baseSize.height * zoomScale * 0.5)
        let centerX = Float(viewSize.width * 0.5 + panOffset.x)
        let centerY = Float(viewSize.height * 0.5 + panOffset.y)
        let cosAngle = Float(cos(rotationRadians))
        let sinAngle = Float(sin(rotationRadians))

        var uniforms = ViewportUniforms(
            halfSize: SIMD2<Float>(halfW, halfH),
            center: SIMD2<Float>(centerX, centerY),
            viewSize: SIMD2<Float>(Float(viewSize.width), Float(viewSize.height)),
            cosSin: SIMD2<Float>(cosAngle, sinAngle)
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

    static func computeBaseVideoSize(videoSize: CGSize, in viewSize: CGSize) -> CGSize {
        guard videoSize.width > 0, videoSize.height > 0, viewSize.width > 0, viewSize.height > 0 else {
            return viewSize
        }
        let videoAspect = videoSize.width / videoSize.height
        let viewAspect = viewSize.width / viewSize.height

        if videoAspect > viewAspect {
            return CGSize(width: viewSize.width, height: viewSize.width / videoAspect)
        } else {
            return CGSize(width: viewSize.height * videoAspect, height: viewSize.height)
        }
    }
}
