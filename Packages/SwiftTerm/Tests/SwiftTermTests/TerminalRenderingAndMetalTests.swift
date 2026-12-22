#if os(macOS)
import AppKit
import Metal
import XCTest
@testable import SwiftTerm

final class TerminalRenderingAndMetalTests: XCTestCase {
    func testGlyphAtlasGrowsWithGutterAndTracksIndependentGenerations() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let atlas = try XCTUnwrap(GlyphAtlas(device: device, size: 256, maxSize: 512, format: .grayscale))
        XCTAssertEqual(atlas.generation, 0)

        let r1 = try XCTUnwrap(atlas.ensureRegion(width: 120, height: 120))
        let r2 = try XCTUnwrap(atlas.ensureRegion(width: 120, height: 120))
        // 1px gutter ensures adjacent regions never touch at texel borders.
        XCTAssertGreaterThanOrEqual(r2.x, r1.x + r1.width + 1)

        // Force growth from 256 -> 512.
        for _ in 0..<6 {
            _ = atlas.ensureRegion(width: 120, height: 120)
        }
        XCTAssertEqual(atlas.size, 512)
        XCTAssertGreaterThan(atlas.generation, 0)
    }

    func testMetalLibraryLoadsAllRequiredShaderFunctionsAndPipelines() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let library = try MetalPipelineSet.makeLibrary(device: device)
        for functionName in MetalPipelineSet.requiredShaderFunctions {
            XCTAssertNotNil(
                library.makeFunction(name: functionName),
                "Compiled Metal library must expose shader function '\(functionName)'"
            )
        }
        let pipelineSet = try MetalPipelineSet(
            device: device,
            colorPixelFormat: MetalPipelineSet.preferredColorPixelFormat
        )
        XCTAssertEqual(pipelineSet.colorPixelFormat, .bgra8Unorm_srgb)
        XCTAssertNotNil(pipelineSet.textPipeline)
        XCTAssertNotNil(pipelineSet.textGrayPipeline)
        XCTAssertNotNil(pipelineSet.colorPipeline)
        XCTAssertNotNil(pipelineSet.cellTextPipeline)
        XCTAssertNotNil(pipelineSet.cellTextGrayPipeline)
        XCTAssertNotNil(pipelineSet.cellColorPipeline)
        XCTAssertNotNil(pipelineSet.sampler)
    }

    func testMetalColorSpaceLinearSIMDMemoizesComponentColorsAndBoundsCache() {
        MetalColorSpace.resetLinearColorCacheForTesting()
        defer { MetalColorSpace.resetLinearColorCacheForTesting() }

        let c1 = NSColor(srgbRed: 0.25, green: 0.5, blue: 0.75, alpha: 0.9)
        let c1Copy = NSColor(srgbRed: 0.25, green: 0.5, blue: 0.75, alpha: 0.9)
        let expected = SIMD4<Float>(
            MetalColorSpace.srgbToLinear(0.25),
            MetalColorSpace.srgbToLinear(0.5),
            MetalColorSpace.srgbToLinear(0.75),
            0.9
        )
        let first = MetalColorSpace.linearSIMD(from: c1)
        let second = MetalColorSpace.linearSIMD(from: c1Copy)
        XCTAssertEqual(first, expected)
        XCTAssertEqual(second, first)
        XCTAssertEqual(MetalColorSpace.linearColorCacheCountForTesting, 1)

        // Dynamic catalog colors must not be cached across appearance/accent changes.
        _ = MetalColorSpace.linearSIMD(from: NSColor.textColor)
        XCTAssertEqual(MetalColorSpace.linearColorCacheCountForTesting, 1)

        // Cache remains strictly bounded under high truecolor churn.
        for i in 0..<(MetalColorSpace.maxLinearColorCacheEntries + 32) {
            let r = CGFloat((i * 37) % 256) / 255.0
            let g = CGFloat((i * 73) % 256) / 255.0
            let b = CGFloat((i * 109) % 256) / 255.0
            _ = MetalColorSpace.linearSIMD(from: NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0))
        }
        XCTAssertLessThanOrEqual(
            MetalColorSpace.linearColorCacheCountForTesting,
            MetalColorSpace.maxLinearColorCacheEntries
        )
    }
}
#endif
