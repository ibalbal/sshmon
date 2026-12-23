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
}
#endif
