import AppKit
import CoreGraphics
import Foundation
import Metal
import QuartzCore

final class DirectMetalBackingView: NSView {
    let metalLayer: CAMetalLayer

    init(frame: NSRect, metalLayer: CAMetalLayer) {
        self.metalLayer = metalLayer
        super.init(frame: frame)
        self.wantsLayer = true
        self.layerContentsRedrawPolicy = .duringViewResize
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        metalLayer
    }
}

final class ProbeMetalRenderer: @unchecked Sendable {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let pipelineState: MTLRenderPipelineState

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float4 color;
    };

    struct FrameUniforms {
        float4 color;
        float2 offset;
        float2 pad;
    };

    vertex VertexOut probeVertex(uint vid [[vertex_id]], constant FrameUniforms& u [[buffer(0)]]) {
        float2 positions[3] = {
            float2(-0.25, -0.25),
            float2( 0.25, -0.25),
            float2( 0.00,  0.25)
        };
        VertexOut out;
        out.position = float4(positions[vid] + u.offset, 0.0, 1.0);
        out.color = u.color;
        return out;
    }

    fragment float4 probeFragment(VertexOut in [[stage_in]]) {
        return in.color;
    }
    """

    struct FrameUniforms {
        var color: SIMD4<Float>
        var offset: SIMD2<Float>
        var pad: SIMD2<Float> = .zero
    }

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw NSError(domain: "MetalLatencyProbe", code: 1, userInfo: [NSLocalizedDescriptionKey: "MTLCreateSystemDefaultDevice() returned nil"])
        }
        guard let queue = device.makeCommandQueue() else {
            throw NSError(domain: "MetalLatencyProbe", code: 2, userInfo: [NSLocalizedDescriptionKey: "makeCommandQueue() returned nil"])
        }
        let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
        guard let vert = library.makeFunction(name: "probeVertex"),
              let frag = library.makeFunction(name: "probeFragment") else {
            throw NSError(domain: "MetalLatencyProbe", code: 3, userInfo: [NSLocalizedDescriptionKey: "Missing probe shader functions"])
        }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vert
        desc.fragmentFunction = frag
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
        let pso = try device.makeRenderPipelineState(descriptor: desc)

        self.device = device
        self.commandQueue = queue
        self.pipelineState = pso
    }

    @MainActor
    func makeConfiguredLayer(
        sizePoints: CGSize,
        scale: CGFloat,
        maxDrawableCount: Int
    ) -> CAMetalLayer {
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm_srgb
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.isOpaque = true
        layer.backgroundColor = CGColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1.0)
        layer.wantsExtendedDynamicRangeContent = false
        layer.framebufferOnly = true
        layer.displaySyncEnabled = true
        layer.presentsWithTransaction = false
        layer.allowsNextDrawableTimeout = true
        layer.maximumDrawableCount = maxDrawableCount
        layer.contentsScale = scale
        layer.frame = CGRect(origin: .zero, size: sizePoints)
        layer.drawableSize = CGSize(
            width: round(sizePoints.width * scale),
            height: round(sizePoints.height * scale)
        )
        return layer
    }

    @MainActor
    func installLayer(
        mode: LayerMode,
        in window: NSWindow,
        maxDrawableCount: Int
    ) -> (contentView: NSView, metalLayer: CAMetalLayer) {
        let bounds = window.contentLayoutRect.size
        let scale = max(1.0, window.backingScaleFactor)
        let metalLayer = makeConfiguredLayer(
            sizePoints: bounds,
            scale: scale,
            maxDrawableCount: maxDrawableCount
        )

        let contentView: NSView
        switch mode {
        case .backing:
            let view = DirectMetalBackingView(
                frame: NSRect(origin: .zero, size: bounds),
                metalLayer: metalLayer
            )
            window.contentView = view
            // Re-assert exact properties after AppKit attaches backing layer.
            metalLayer.contentsScale = scale
            metalLayer.drawableSize = CGSize(
                width: round(bounds.width * scale),
                height: round(bounds.height * scale)
            )
            metalLayer.isOpaque = true
            metalLayer.backgroundColor = CGColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1.0)
            metalLayer.wantsExtendedDynamicRangeContent = false
            metalLayer.framebufferOnly = true
            metalLayer.displaySyncEnabled = true
            metalLayer.presentsWithTransaction = false
            metalLayer.allowsNextDrawableTimeout = true
            metalLayer.maximumDrawableCount = maxDrawableCount
            contentView = view

        case .sublayer:
            let view = NSView(frame: NSRect(origin: .zero, size: bounds))
            let hostLayer = CALayer()
            hostLayer.frame = CGRect(origin: .zero, size: bounds)
            hostLayer.contentsScale = scale
            hostLayer.isOpaque = true
            hostLayer.backgroundColor = CGColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1.0)
            view.layer = hostLayer
            view.wantsLayer = true
            metalLayer.frame = hostLayer.bounds
            hostLayer.addSublayer(metalLayer)
            window.contentView = view
            contentView = view
        }

        window.displayIfNeeded()
        CATransaction.flush()
        return (contentView, metalLayer)
    }

    func encodeAndSubmit(
        drawable: CAMetalDrawable,
        tokenID: UInt64,
        frameIndex: Int,
        onCompleted: @escaping @Sendable (_ cbTime: Double, _ gpuStart: Double, _ gpuEnd: Double, _ status: String) -> Void,
        onPresented: @escaping @Sendable (_ cbTime: Double, _ presentedTime: Double) -> Void
    ) -> Double? {
        guard let cmd = commandQueue.makeCommandBuffer() else {
            return nil
        }

        let r = 0.08 + 0.05 * Double(tokenID % 7) / 6.0
        let g = 0.09 + 0.05 * Double((tokenID / 7) % 7) / 6.0
        let b = 0.12 + 0.05 * Double(frameIndex % 5) / 4.0

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: r, green: g, blue: b, alpha: 1.0)

        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else {
            return nil
        }
        enc.setRenderPipelineState(pipelineState)
        var uniforms = FrameUniforms(
            color: SIMD4<Float>(
                0.25 + 0.65 * Float(tokenID % 11) / 10.0,
                0.35 + 0.55 * Float((tokenID / 11) % 11) / 10.0,
                0.85,
                1.0
            ),
            offset: SIMD2<Float>(
                Float(sin(Double(frameIndex) * 0.13) * 0.35),
                Float(cos(Double(frameIndex) * 0.17) * 0.25)
            )
        )
        enc.setVertexBytes(&uniforms, length: MemoryLayout<FrameUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()

        drawable.addPresentedHandler { presented in
            let cbTime = CACurrentMediaTime()
            onPresented(cbTime, presented.presentedTime)
        }
        cmd.addCompletedHandler { completed in
            let cbTime = CACurrentMediaTime()
            let statusStr: String
            switch completed.status {
            case .completed: statusStr = "completed"
            case .error: statusStr = "error"
            case .committed: statusStr = "committed"
            case .scheduled: statusStr = "scheduled"
            case .enqueued: statusStr = "enqueued"
            case .notEnqueued: statusStr = "notEnqueued"
            @unknown default: statusStr = "unknown(\(completed.status.rawValue))"
            }
            onCompleted(cbTime, completed.gpuStartTime, completed.gpuEndTime, statusStr)
        }
        cmd.present(drawable)
        cmd.commit()
        return CACurrentMediaTime()
    }
}
