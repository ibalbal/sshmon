#if canImport(Metal)
import Foundation
import Metal

/// Owns compiled Metal shader pipelines and sampler state configured for linear-space sRGB blending.
struct MetalPipelineSet: Sendable {
    /// Linear-space sRGB render target format for physically accurate gamma-correct blending.
    static let preferredColorPixelFormat: MTLPixelFormat = .bgra8Unorm_srgb

    static let requiredShaderFunctions: [String] = [
        "terminal_text_vertex",
        "terminal_cell_text_vertex",
        "terminal_text_fragment",
        "terminal_text_fragment_gray",
        "terminal_color_vertex",
        "terminal_cell_color_vertex",
        "terminal_color_fragment"
    ]

    let colorPixelFormat: MTLPixelFormat
    let textPipeline: MTLRenderPipelineState
    let textGrayPipeline: MTLRenderPipelineState
    let colorPipeline: MTLRenderPipelineState
    let cellTextPipeline: MTLRenderPipelineState
    let cellTextGrayPipeline: MTLRenderPipelineState
    let cellColorPipeline: MTLRenderPipelineState
    let sampler: MTLSamplerState

    init(
        device: MTLDevice,
        colorPixelFormat: MTLPixelFormat = MetalPipelineSet.preferredColorPixelFormat
    ) throws {
        let library = try Self.makeLibrary(device: device)
        let textPipeline = try Self.makeTextPipeline(
            device: device,
            library: library,
            colorPixelFormat: colorPixelFormat,
            vertexName: "terminal_text_vertex",
            fragmentName: "terminal_text_fragment"
        )
        let textGrayPipeline = try Self.makeTextPipeline(
            device: device,
            library: library,
            colorPixelFormat: colorPixelFormat,
            vertexName: "terminal_text_vertex",
            fragmentName: "terminal_text_fragment_gray"
        )
        let cellTextPipeline = try Self.makeTextPipeline(
            device: device,
            library: library,
            colorPixelFormat: colorPixelFormat,
            vertexName: "terminal_cell_text_vertex",
            fragmentName: "terminal_text_fragment"
        )
        let cellTextGrayPipeline = try Self.makeTextPipeline(
            device: device,
            library: library,
            colorPixelFormat: colorPixelFormat,
            vertexName: "terminal_cell_text_vertex",
            fragmentName: "terminal_text_fragment_gray"
        )
        let colorPipeline = try Self.makeColorPipeline(
            device: device,
            library: library,
            colorPixelFormat: colorPixelFormat,
            vertexName: "terminal_color_vertex",
            fragmentName: "terminal_color_fragment"
        )
        let cellColorPipeline = try Self.makeColorPipeline(
            device: device,
            library: library,
            colorPixelFormat: colorPixelFormat,
            vertexName: "terminal_cell_color_vertex",
            fragmentName: "terminal_color_fragment"
        )

        let samplerDesc = MTLSamplerDescriptor()
        samplerDesc.minFilter = .linear
        samplerDesc.magFilter = .linear
        samplerDesc.sAddressMode = .clampToEdge
        samplerDesc.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: samplerDesc) else {
            throw MetalError.samplerUnavailable
        }

        self.colorPixelFormat = colorPixelFormat
        self.textPipeline = textPipeline
        self.textGrayPipeline = textGrayPipeline
        self.colorPipeline = colorPipeline
        self.cellTextPipeline = cellTextPipeline
        self.cellTextGrayPipeline = cellTextGrayPipeline
        self.cellColorPipeline = cellColorPipeline
        self.sampler = sampler
    }

    static func makeLibrary(device: MTLDevice) throws -> MTLLibrary {
        let library: MTLLibrary
        do {
            library = try device.makeDefaultLibrary(bundle: .module)
        } catch {
            throw MetalError.shaderLibraryLoadFailed(String(describing: error))
        }
        let missing = requiredShaderFunctions.filter { library.makeFunction(name: $0) == nil }
        if !missing.isEmpty {
            throw MetalError.shaderFunctionMissing(missing.joined(separator: ", "))
        }
        return library
    }

    private static func makeTextPipeline(
        device: MTLDevice,
        library: MTLLibrary,
        colorPixelFormat: MTLPixelFormat,
        vertexName: String,
        fragmentName: String
    ) throws -> MTLRenderPipelineState {
        guard let vertex = library.makeFunction(name: vertexName) else {
            throw MetalError.shaderFunctionMissing(vertexName)
        }
        guard let fragment = library.makeFunction(name: fragmentName) else {
            throw MetalError.shaderFunctionMissing(fragmentName)
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        guard let attachment = descriptor.colorAttachments[0] else {
            throw MetalError.pipelineCreationFailed("\(vertexName)/\(fragmentName): missing color attachment 0")
        }
        attachment.pixelFormat = colorPixelFormat
        attachment.isBlendingEnabled = true
        attachment.rgbBlendOperation = .add
        attachment.alphaBlendOperation = .add
        attachment.sourceRGBBlendFactor = .one
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        do {
            return try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            throw MetalError.pipelineCreationFailed("\(vertexName)/\(fragmentName): \(error)")
        }
    }

    private static func makeColorPipeline(
        device: MTLDevice,
        library: MTLLibrary,
        colorPixelFormat: MTLPixelFormat,
        vertexName: String,
        fragmentName: String
    ) throws -> MTLRenderPipelineState {
        guard let vertex = library.makeFunction(name: vertexName) else {
            throw MetalError.shaderFunctionMissing(vertexName)
        }
        guard let fragment = library.makeFunction(name: fragmentName) else {
            throw MetalError.shaderFunctionMissing(fragmentName)
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        guard let attachment = descriptor.colorAttachments[0] else {
            throw MetalError.pipelineCreationFailed("\(vertexName)/\(fragmentName): missing color attachment 0")
        }
        attachment.pixelFormat = colorPixelFormat
        attachment.isBlendingEnabled = true
        attachment.rgbBlendOperation = .add
        attachment.alphaBlendOperation = .add
        attachment.sourceRGBBlendFactor = .sourceAlpha
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        do {
            return try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            throw MetalError.pipelineCreationFailed("\(vertexName)/\(fragmentName): \(error)")
        }
    }
}
#endif
