#if os(macOS)
import Foundation
import Metal
import MetalKit

/// Owns compiled Metal shader pipelines and sampler state configured for linear-space sRGB blending.
struct MetalPipelineSet {
    /// Linear-space sRGB render target format for physically accurate gamma-correct blending.
    static let preferredColorPixelFormat: MTLPixelFormat = .bgra8Unorm_srgb

    let textPipeline: MTLRenderPipelineState
    let textGrayPipeline: MTLRenderPipelineState
    let colorPipeline: MTLRenderPipelineState
    let cellTextPipeline: MTLRenderPipelineState
    let cellTextGrayPipeline: MTLRenderPipelineState
    let cellColorPipeline: MTLRenderPipelineState
    let sampler: MTLSamplerState

    init(device: MTLDevice, view: MTKView) throws {
        let library = try Self.makeLibrary(device: device)
        guard let textPipeline = Self.makeTextPipeline(device: device, library: library, view: view,
                                                       vertexName: "terminal_text_vertex",
                                                       fragmentName: "terminal_text_fragment"),
              let textGrayPipeline = Self.makeTextPipeline(device: device, library: library, view: view,
                                                           vertexName: "terminal_text_vertex",
                                                           fragmentName: "terminal_text_fragment_gray"),
              let cellTextPipeline = Self.makeTextPipeline(device: device, library: library, view: view,
                                                           vertexName: "terminal_cell_text_vertex",
                                                           fragmentName: "terminal_text_fragment"),
              let cellTextGrayPipeline = Self.makeTextPipeline(device: device, library: library, view: view,
                                                               vertexName: "terminal_cell_text_vertex",
                                                               fragmentName: "terminal_text_fragment_gray"),
              let colorPipeline = Self.makeColorPipeline(device: device, library: library, view: view,
                                                         vertexName: "terminal_color_vertex",
                                                         fragmentName: "terminal_color_fragment"),
              let cellColorPipeline = Self.makeColorPipeline(device: device, library: library, view: view,
                                                             vertexName: "terminal_cell_color_vertex",
                                                             fragmentName: "terminal_color_fragment") else {
            throw MetalError.pipelineCreationFailed("text/color/cell")
        }
        let samplerDesc = MTLSamplerDescriptor()
        samplerDesc.minFilter = .linear
        samplerDesc.magFilter = .linear
        samplerDesc.sAddressMode = .clampToEdge
        samplerDesc.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: samplerDesc) else {
            throw MetalError.samplerUnavailable
        }
        self.textPipeline = textPipeline
        self.textGrayPipeline = textGrayPipeline
        self.colorPipeline = colorPipeline
        self.cellTextPipeline = cellTextPipeline
        self.cellTextGrayPipeline = cellTextGrayPipeline
        self.cellColorPipeline = cellColorPipeline
        self.sampler = sampler
    }

    private static func makeTextPipeline(
        device: MTLDevice,
        library: MTLLibrary,
        view: MTKView,
        vertexName: String,
        fragmentName: String
    ) -> MTLRenderPipelineState? {
        guard let vertex = library.makeFunction(name: vertexName),
              let fragment = library.makeFunction(name: fragmentName) else {
            return nil
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        let attachment = descriptor.colorAttachments[0]!
        attachment.pixelFormat = view.colorPixelFormat
        attachment.isBlendingEnabled = true
        attachment.rgbBlendOperation = .add
        attachment.alphaBlendOperation = .add
        attachment.sourceRGBBlendFactor = .one
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return try? device.makeRenderPipelineState(descriptor: descriptor)
    }

    private static func makeColorPipeline(
        device: MTLDevice,
        library: MTLLibrary,
        view: MTKView,
        vertexName: String,
        fragmentName: String
    ) -> MTLRenderPipelineState? {
        guard let vertex = library.makeFunction(name: vertexName),
              let fragment = library.makeFunction(name: fragmentName) else {
            return nil
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        let attachment = descriptor.colorAttachments[0]!
        attachment.pixelFormat = view.colorPixelFormat
        attachment.isBlendingEnabled = true
        attachment.rgbBlendOperation = .add
        attachment.alphaBlendOperation = .add
        attachment.sourceRGBBlendFactor = .sourceAlpha
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return try? device.makeRenderPipelineState(descriptor: descriptor)
    }

    private static func makeLibrary(device: MTLDevice) throws -> MTLLibrary {
        if let source = loadShaderSource() {
            do {
                let library = try device.makeLibrary(source: source, options: nil)
                if libraryHasRequiredFunctions(library) {
                    return library
                }
                throw MetalError.shaderFunctionMissing(requiredShaderFunctions().joined(separator: ", "))
            } catch let error as MetalError {
                throw error
            } catch {
                throw MetalError.shaderCompilationFailed(String(describing: error))
            }
        }
        if let library = device.makeDefaultLibrary(),
           libraryHasRequiredFunctions(library) {
            return library
        }
        if let url = findMetallibURL() {
            do {
                let library = try device.makeLibrary(URL: url)
                if libraryHasRequiredFunctions(library) {
                    return library
                }
            } catch {
                throw MetalError.shaderLibraryLoadFailed(String(describing: error))
            }
        }
        throw MetalError.shaderSourceMissing("Apple/Metal/Shaders.metal")
    }

    private static func libraryHasRequiredFunctions(_ library: MTLLibrary) -> Bool {
        requiredShaderFunctions().allSatisfy { library.makeFunction(name: $0) != nil }
    }

    private static func requiredShaderFunctions() -> [String] {
        [
            "terminal_text_vertex",
            "terminal_cell_text_vertex",
            "terminal_text_fragment",
            "terminal_text_fragment_gray",
            "terminal_color_vertex",
            "terminal_cell_color_vertex",
            "terminal_color_fragment"
        ]
    }

    private static func loadShaderSource() -> String? {
        for bundle in candidateBundles() {
            if let url = bundle.url(forResource: "Shaders", withExtension: "metal")
                ?? bundle.url(forResource: "Shaders.metal", withExtension: "txt"),
               let source = try? String(contentsOf: url, encoding: .utf8) {
                return source
            }
        }
        return nil
    }

    private static func findMetallibURL() -> URL? {
        for bundle in candidateBundles() {
            if let url = bundle.url(forResource: "default", withExtension: "metallib") {
                return url
            }
            if let resourceURL = bundle.resourceURL,
               let urls = try? FileManager.default.contentsOfDirectory(
                   at: resourceURL,
                   includingPropertiesForKeys: nil,
                   options: [.skipsHiddenFiles]
               ),
               let match = urls.first(where: { $0.pathExtension == "metallib" }) {
                return match
            }
        }
        return nil
    }

    private static func candidateBundles() -> [Bundle] {
        var bundles: [Bundle] = []
        #if SWIFT_PACKAGE
        if let resourceURL = Bundle.main.resourceURL,
           let packaged = Bundle(url: resourceURL.appendingPathComponent("SwiftTerm_SwiftTerm.bundle")) {
            bundles.append(packaged)
        } else {
            bundles.append(Bundle.module)
        }
        #endif
        bundles.append(Bundle(for: MetalTerminalRenderer.self))
        bundles.append(Bundle.main)
        return bundles
    }
}
#endif
