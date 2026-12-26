import XCTest
@testable import SwiftTerm
#if canImport(QuartzCore)
import QuartzCore
#endif
#if canImport(Metal)
import Metal
#endif
#if os(macOS)
import AppKit
#endif

final class TerminalViewportFitAndGravityTests: XCTestCase {
    // MARK: - 1. Viewport Scale Policy (naturalScale vs autoFit vs iOS manual pinch precedence)

    func testViewportTransformNaturalScalePreservesOverflowPanBoundsAndManualPinchPrecedence() {
        let bounds = TerminalRect(x: 0, y: 0, width: 400, height: 320)
        let insets = TerminalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8)
        // Natural grid = 160*8 = 1280pt x 48*16 = 768pt; usable = 384pt x 312pt.

        let autoFit = TerminalViewportTransform.compute(
            gridCols: 160,
            gridRows: 48,
            cellWidthPoints: 8.0,
            cellHeightPoints: 16.0,
            viewportBoundsPoints: bounds,
            contentInsets: insets,
            minViewportScale: 0.5,
            manualViewportScale: nil,
            requestedPanOffset: TerminalPoint(x: 50, y: 20),
            scalePolicy: .autoFit
        )
        XCTAssertEqual(autoFit.scale, 0.5, accuracy: 1e-6)
        XCTAssertEqual(autoFit.maxPanOffset.x, 640.0 - 384.0, accuracy: 0.5)
        XCTAssertEqual(autoFit.maxPanOffset.y, 384.0 - 312.0, accuracy: 0.5)

        // Converging (.naturalScale): scale MUST stay 1.0, while STILL computing full overflow & pan bounds!
        let natural = TerminalViewportTransform.compute(
            gridCols: 160,
            gridRows: 48,
            cellWidthPoints: 8.0,
            cellHeightPoints: 16.0,
            viewportBoundsPoints: bounds,
            contentInsets: insets,
            minViewportScale: 0.5,
            manualViewportScale: nil,
            requestedPanOffset: TerminalPoint(x: 100, y: 40),
            scalePolicy: .naturalScale
        )
        XCTAssertEqual(natural.scale, 1.0, accuracy: 1e-6)
        XCTAssertFalse(natural.isScaled)
        XCTAssertTrue(natural.canPanHorizontally)
        XCTAssertTrue(natural.canPanVertically)
        XCTAssertEqual(natural.maxPanOffset.x, 1280.0 - 384.0, accuracy: 0.5)
        XCTAssertEqual(natural.maxPanOffset.y, 768.0 - 312.0, accuracy: 0.5)
        XCTAssertEqual(natural.panOffset.x, 100.0, accuracy: 0.5)
        XCTAssertEqual(natural.panOffset.y, 40.0, accuracy: 0.5)

        // iOS manual pinch precedence: explicit manualViewportScale overrides .naturalScale too!
        let manual = TerminalViewportTransform.compute(
            gridCols: 160,
            gridRows: 48,
            cellWidthPoints: 8.0,
            cellHeightPoints: 16.0,
            viewportBoundsPoints: bounds,
            contentInsets: insets,
            minViewportScale: 0.5,
            manualViewportScale: 0.75,
            requestedPanOffset: .zero,
            scalePolicy: .naturalScale
        )
        XCTAssertEqual(manual.scale, 0.75, accuracy: 1e-6)
    }

    func testRowModelBuildAndZeroReshapeUpdateTransformHonorScalePolicy() {
        let model = TerminalRowModel()
        var presentation = TerminalRenderFixtureBuilder.makePresentation(
            cols: 48, rows: 24, scale: 2.0, cellWidthPoints: 8.0, cellHeightPoints: 16.0
        )
        presentation.transform.minViewportScale = 0.5
        presentation.transform.viewportScalePolicy = .naturalScale

        let frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: [String(repeating: "X", count: 160)] + Array(repeating: "row", count: 47),
            cols: 160, rows: 48,
            cursor: TerminalFrameCursor(col: 0, row: 0)
        )

        let sceneConverging = model.buildScene(
            frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1
        )
        let shapedCount = model.underlyingShapeRowCallCount
        XCTAssertEqual(sceneConverging.layout.viewportTransform.scale, 1.0, accuracy: 1e-6)
        XCTAssertEqual(sceneConverging.layout.viewportTransform.maxPanOffset.x, 1280.0 - 384.0, accuracy: 0.5)

        // Transition to .autoFit via zero-reshape updateTransform -> shrinks to 0.5 with ZERO shapeRow calls!
        var constrainedTransform = presentation.transform
        constrainedTransform.transformRevision = 2
        constrainedTransform.viewportScalePolicy = .autoFit
        let sceneConstrained = model.updateTransform(
            for: sceneConverging, transform: constrainedTransform, sceneRevision: 2
        )
        XCTAssertEqual(model.underlyingShapeRowCallCount, shapedCount, "Scale policy transition must be zero-reshape")
        XCTAssertEqual(sceneConstrained.layout.viewportTransform.scale, 0.5, accuracy: 1e-6)
    }

    // MARK: - 2. Metal Layer contentsGravity Applied & Preserved Across Layer Swap + AppKit Backing Mount

    #if os(macOS) && canImport(QuartzCore) && canImport(Metal)
    @MainActor
    func testMacOSMetalLayerConfigurationAppliesTopLeftGravityAndSurvivesSwapAndWindowMount() throws {
        XCTAssertEqual(TerminalMetalLayerConfiguration.default.contentsGravity, .topLeft)

        let layer = TerminalTokenizedMetalLayer(token: 1)
        TerminalMetalLayerConfiguration.default.apply(to: layer)
        XCTAssertEqual(layer.contentsGravity, .topLeft)

        // Swap driver clone preserves contentsGravity
        let containerLayer = CALayer()
        containerLayer.addSublayer(layer)
        let driver = TerminalMetalLayerSwapDriver(initialLayer: layer, containerLayer: containerLayer)
        _ = driver.swapToFreshLayer(forSessionID: 42, clearColor: .black)
        let swapped = try XCTUnwrap(driver.currentMetalLayer)
        XCTAssertNotIdentical(swapped, layer)
        XCTAssertEqual(swapped.contentsGravity, .topLeft)

        // Real MacTerminalSurfaceView mounted inside an NSWindow must keep .topLeft AND exact geometry flip flags.
        _ = NSApplication.shared
        let surfaceView = MacTerminalSurfaceView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = surfaceView
        surfaceView.layoutSubtreeIfNeeded()
        CATransaction.flush()

        XCTAssertEqual(surfaceView.isFlipped, true)
        XCTAssertEqual(surfaceView.layer?.isGeometryFlipped, true)
        XCTAssertEqual(surfaceView.metalBackingView?.isFlipped, false)
        XCTAssertEqual(surfaceView.metalBackingView?.layerContentsPlacement, .topLeft)
        XCTAssertEqual(surfaceView.currentMetalLayer?.isGeometryFlipped, true)
        XCTAssertEqual(surfaceView.currentMetalLayer?.contentsAreFlipped(), false)
        XCTAssertEqual(surfaceView.currentMetalLayer?.contentsGravity, .topLeft)

        // Cross-session swap inside live mounted view also keeps .topLeft + exact flip flags!
        _ = surfaceView.layerSwapDriver.swapToFreshLayer(forSessionID: 99, clearColor: .black)
        surfaceView.layoutSubtreeIfNeeded()
        CATransaction.flush()
        XCTAssertEqual(surfaceView.metalBackingView?.layerContentsPlacement, .topLeft)
        XCTAssertEqual(surfaceView.currentMetalLayer?.isGeometryFlipped, true)
        XCTAssertEqual(surfaceView.currentMetalLayer?.contentsAreFlipped(), false)
        XCTAssertEqual(surfaceView.currentMetalLayer?.contentsGravity, .topLeft)

        // updateViewportScalePolicy updates presentationState cleanly.
        let layout = surfaceView.computeLayoutSnapshot(boundsSize: CGSize(width: 320, height: 200), backingScale: 2.0)
        if let layout {
            surfaceView.applyLayout(TerminalLayoutPresentation(
                layoutRevision: 1,
                layout: TerminalLayoutSnapshot(
                    revision: 1,
                    drawableSize: layout.drawableSize,
                    scale: layout.scale,
                    cellMetrics: layout.cellMetrics,
                    columns: 160,
                    rows: 48,
                    contentInsets: .zero,
                    subrowOffset: 0
                ),
                font: .default
            ))
        }
        surfaceView.updateViewportScalePolicy(.naturalScale)
        XCTAssertEqual(surfaceView.presentationState.transform.viewportScalePolicy, .naturalScale)
        surfaceView.updateViewportScalePolicy(.autoFit)
        XCTAssertEqual(surfaceView.presentationState.transform.viewportScalePolicy, .autoFit)
    }

    /// Real `CAMetalLayer` (`TerminalTokenizedMetalLayer`) + real `CAMetalDrawable` + `CARenderer(mtlTexture:)`
    /// pixel verification matching the exact `isGeometryFlipped == true` / `contentsAreFlipped() == false`
    /// coordinates verified on live `MacTerminalSurfaceView`:
    /// 1. Expand 40x40 -> 100x100 without presenting a new drawable keeps 4 quadrants 1:1 at visual top-left.
    /// 2. Shrink 100x100 -> 40x40 keeps 40x40 clipped 1:1 inside the top-left Red quadrant.
    /// 3. Post-swap cloned `TerminalTokenizedMetalLayer` preserves identical top-left 1:1 anchoring.
    /// 4. Negative control (`.bottomLeft`) proves visual top-left would be blank and Red would shift to bottom.
    @MainActor
    func testMacOSRealMetalDrawableExpandShrinkAndSwapAnchoringWithoutStretching() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            throw XCTSkip("Metal device unavailable in headless environment")
        }

        func makeFourCornerBGRA(size: Int) -> [UInt8] {
            var bgra = [UInt8](repeating: 0, count: size * size * 4)
            for y in 0..<size {
                for x in 0..<size {
                    let i = (y * size + x) * 4
                    let top = y < size / 2
                    let left = x < size / 2
                    if top && left { bgra[i + 2] = 255; bgra[i + 3] = 255 }                  // Red (TL)
                    else if top && !left { bgra[i + 1] = 255; bgra[i + 3] = 255 }            // Green (TR)
                    else if !top && left { bgra[i + 0] = 255; bgra[i + 3] = 255 }            // Blue (BL)
                    else { bgra[i + 1] = 255; bgra[i + 2] = 255; bgra[i + 3] = 255 }         // Yellow (BR)
                }
            }
            return bgra
        }

        func compositeMetalDrawableResize(
            configuration: TerminalMetalLayerConfiguration,
            initialSize: Int,
            resizedSize: Int,
            afterSwap: Bool
        ) throws -> (layer: CAMetalLayer, pixels: [UInt8]) {
            let canvasSize = max(initialSize, resizedSize)
            let root = CALayer()
            root.bounds = CGRect(x: 0, y: 0, width: canvasSize, height: canvasSize)
            root.position = CGPoint(x: Double(canvasSize) / 2.0, y: Double(canvasSize) / 2.0)
            root.backgroundColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)

            // Match exact live MacTerminalSurfaceView -> MacTerminalDirectMetalBackingView flip geometry.
            let host = CALayer()
            host.isGeometryFlipped = true
            host.frame = CGRect(x: 0, y: 0, width: canvasSize, height: canvasSize)
            root.addSublayer(host)

            let initialLayer = TerminalTokenizedMetalLayer(token: 1)
            initialLayer.device = device
            initialLayer.pixelFormat = .bgra8Unorm
            initialLayer.contentsScale = 1.0
            initialLayer.isGeometryFlipped = true
            initialLayer.masksToBounds = true
            initialLayer.backgroundColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
            configuration.apply(to: initialLayer)
            // Keep production contentsGravity from `configuration.apply(to:)`, while enabling
            // synchronous transaction presentation for deterministic offscreen CARenderer readback.
            initialLayer.framebufferOnly = false
            initialLayer.presentsWithTransaction = true
            initialLayer.frame = CGRect(x: 0, y: 0, width: initialSize, height: initialSize)
            initialLayer.drawableSize = CGSize(width: initialSize, height: initialSize)
            host.addSublayer(initialLayer)

            let activeLayer: CAMetalLayer
            if afterSwap {
                let swapDriver = TerminalMetalLayerSwapDriver(initialLayer: initialLayer, containerLayer: host)
                _ = swapDriver.swapToFreshLayer(forSessionID: 77, clearColor: .black)
                let swapped = try XCTUnwrap(swapDriver.currentMetalLayer)
                swapped.framebufferOnly = false
                swapped.presentsWithTransaction = true
                swapped.isGeometryFlipped = true
                swapped.masksToBounds = true
                swapped.frame = CGRect(x: 0, y: 0, width: initialSize, height: initialSize)
                swapped.drawableSize = CGSize(width: initialSize, height: initialSize)
                activeLayer = swapped
            } else {
                activeLayer = initialLayer
            }

            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: canvasSize, height: canvasSize, mipmapped: false
            )
            desc.usage = [.renderTarget, .shaderRead]
            desc.storageMode = .managed
            let target = try XCTUnwrap(device.makeTexture(descriptor: desc))
            let renderer = CARenderer(
                mtlTexture: target,
                options: [
                    kCARendererColorSpace: CGColorSpaceCreateDeviceRGB(),
                    kCARendererMetalCommandQueue: queue
                ]
            )
            renderer.bounds = CGRect(x: 0, y: 0, width: canvasSize, height: canvasSize)
            renderer.layer = root
            defer { renderer.layer = nil }

            renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
            renderer.addUpdate(renderer.bounds)
            renderer.render()
            renderer.endFrame()

            let drawable = try XCTUnwrap(activeLayer.nextDrawable())
            let bgra = makeFourCornerBGRA(size: initialSize)
            drawable.texture.replace(
                region: MTLRegionMake2D(0, 0, initialSize, initialSize),
                mipmapLevel: 0,
                withBytes: bgra,
                bytesPerRow: initialSize * 4
            )
            let commitCmd = try XCTUnwrap(queue.makeCommandBuffer())
            commitCmd.commit()
            commitCmd.waitUntilCompleted()
            CATransaction.begin()
            drawable.present()
            CATransaction.commit()
            CATransaction.flush()

            // Resize layer frame WITHOUT presenting a new Metal drawable -> tests stale-frame compositing!
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            activeLayer.frame = CGRect(x: 0, y: 0, width: resizedSize, height: resizedSize)
            CATransaction.commit()
            CATransaction.flush()

            renderer.beginFrame(atTime: CACurrentMediaTime() + 0.016, timeStamp: nil)
            renderer.addUpdate(renderer.bounds)
            renderer.render()
            renderer.endFrame()

            let blitCmd = try XCTUnwrap(queue.makeCommandBuffer())
            let blit = try XCTUnwrap(blitCmd.makeBlitCommandEncoder())
            blit.synchronize(resource: target)
            blit.endEncoding()
            blitCmd.commit()
            blitCmd.waitUntilCompleted()

            var out = [UInt8](repeating: 0, count: canvasSize * canvasSize * 4)
            target.getBytes(
                &out, bytesPerRow: canvasSize * 4,
                from: MTLRegionMake2D(0, 0, canvasSize, canvasSize), mipmapLevel: 0
            )
            return (activeLayer, out)
        }

        // In CARenderer(mtlTexture:), visual top-down y maps to texture row (height - 1 - y).
        func visualRGB(_ buf: [UInt8], size: Int, x: Int, y: Int) -> [UInt8] {
            let texY = (size - 1) - y
            let i = (texY * size + x) * 4
            return [buf[i + 2], buf[i + 1], buf[i + 0]]
        }

        // 1. Expand 40x40 -> 100x100 with production default (.topLeft): exact 1:1 visual top-left, zero stretch.
        let expanded = try compositeMetalDrawableResize(
            configuration: .default, initialSize: 40, resizedSize: 100, afterSwap: false
        )
        XCTAssertTrue(expanded.layer.isGeometryFlipped)
        XCTAssertFalse(expanded.layer.contentsAreFlipped())
        XCTAssertEqual(expanded.layer.contentsGravity, .topLeft)
        XCTAssertEqual(visualRGB(expanded.pixels, size: 100, x: 10, y: 10), [255, 0, 0], "Red TL stays 1:1")
        XCTAssertEqual(visualRGB(expanded.pixels, size: 100, x: 30, y: 10), [0, 255, 0], "Green TR stays 1:1")
        XCTAssertEqual(visualRGB(expanded.pixels, size: 100, x: 10, y: 30), [0, 0, 255], "Blue BL stays 1:1")
        XCTAssertEqual(visualRGB(expanded.pixels, size: 100, x: 30, y: 30), [255, 255, 0], "Yellow BR stays 1:1")
        XCTAssertEqual(visualRGB(expanded.pixels, size: 100, x: 90, y: 10), [0, 0, 0], "Right margin stays clear")
        XCTAssertEqual(visualRGB(expanded.pixels, size: 100, x: 10, y: 90), [0, 0, 0], "Bottom margin stays clear")

        // 2. Shrink 100x100 -> 40x40 with production default (.topLeft): clipped 1:1 inside 50x50 Red TL quadrant.
        let shrunk = try compositeMetalDrawableResize(
            configuration: .default, initialSize: 100, resizedSize: 40, afterSwap: false
        )
        XCTAssertEqual(visualRGB(shrunk.pixels, size: 100, x: 5, y: 5), [255, 0, 0])
        XCTAssertEqual(visualRGB(shrunk.pixels, size: 100, x: 35, y: 35), [255, 0, 0], "Shrunk 40x40 stays unscaled Red")

        // 3. Post-swap cloned TerminalTokenizedMetalLayer preserves identical 1:1 top-left anchoring!
        let swappedExpanded = try compositeMetalDrawableResize(
            configuration: .default, initialSize: 40, resizedSize: 100, afterSwap: true
        )
        XCTAssertEqual(swappedExpanded.layer.contentsGravity, .topLeft)
        XCTAssertEqual(visualRGB(swappedExpanded.pixels, size: 100, x: 10, y: 10), [255, 0, 0])
        XCTAssertEqual(visualRGB(swappedExpanded.pixels, size: 100, x: 30, y: 10), [0, 255, 0])
        XCTAssertEqual(visualRGB(swappedExpanded.pixels, size: 100, x: 90, y: 10), [0, 0, 0])

        // 4. Negative control (.bottomLeft): proves inverted gravity leaves visual TL blank and shifts Red to bottom.
        let wrongConfig = TerminalMetalLayerConfiguration(contentsGravity: .bottomLeft)
        let wrongExpanded = try compositeMetalDrawableResize(
            configuration: wrongConfig, initialSize: 40, resizedSize: 100, afterSwap: false
        )
        XCTAssertEqual(visualRGB(wrongExpanded.pixels, size: 100, x: 10, y: 10), [0, 0, 0], "bottomLeft leaves TL blank")
        XCTAssertEqual(visualRGB(wrongExpanded.pixels, size: 100, x: 10, y: 70), [255, 0, 0], "bottomLeft shifts Red to bottom")
    }
    #endif
}
