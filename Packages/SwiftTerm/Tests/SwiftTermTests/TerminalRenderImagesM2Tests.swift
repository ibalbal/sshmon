import XCTest
import os
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(ImageIO)
import ImageIO
#endif
@testable import SwiftTerm

final class TerminalRenderImagesM2Tests: XCTestCase {
    private func feed(_ text: String, into state: TerminalStateGuard) {
        var input = Array(text.utf8)[...]
        while !input.isEmpty {
            let consumed = state.feed(input)
            XCTAssertGreaterThan(consumed, 0)
            input = input.dropFirst(consumed)
        }
    }

    private func makePNGData(width: Int, height: Int, rgba: (UInt8, UInt8, UInt8, UInt8) = (255, 0, 128, 255)) -> Data {
        #if canImport(CoreGraphics) && canImport(ImageIO)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            bytes[i] = rgba.0
            bytes[i + 1] = rgba.1
            bytes[i + 2] = rgba.2
            bytes[i + 3] = rgba.3
        }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        let cg = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cg, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
        #else
        return Data()
        #endif
    }

    private func kittyAPC(_ control: String, rawBytes: Data = Data()) -> String {
        let b64 = rawBytes.base64EncodedString()
        if b64.isEmpty {
            return "\u{1b}_G\(control)\u{1b}\\"
        }
        return "\u{1b}_G\(control);\(b64)\u{1b}\\"
    }

    // MARK: - Cell Metrics, CSI 16t & Relayout

    func testCellMetricsDefaultInstallCSI16tAndRelayout() {
        let state = TerminalStateGuard(options: .init(cols: 40, rows: 10, queryResponsePolicy: .localFull))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()

        XCTAssertEqual(state.cellMetrics, .default)
        feed("\u{1b}[16t", into: state)
        let responses0 = state.drainEvents().compactMap { ev -> String? in
            if case .send(let d) = ev { return String(decoding: d, as: UTF8.self) }
            return nil
        }
        XCTAssertTrue(responses0.contains("\u{1b}[6;32;16t"), "Default 8x16@2x cell should report 32x16px, got \(responses0)")

        // Place a 64x64 Kitty raw RGBA image under default metrics (16x32px -> 4 cols x 2 rows).
        let pixels = Data(repeating: 0xAA, count: 64 * 64 * 4)
        feed(kittyAPC("a=T,f=32,s=64,v=64,i=1,p=1,q=2", rawBytes: pixels), into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.images.visiblePlacements.count, 1)
        XCTAssertEqual(frame.images.visiblePlacements[0].cols, 4)
        XCTAssertEqual(frame.images.visiblePlacements[0].rows, 2)

        // Install new cell metrics (8x16 @ 1x -> 8x16px cells) -> 64x64 image relayouts to 8 cols x 4 rows.
        let inv = TerminalRenderInvalidation()
        let binding = source.bind(to: inv)
        _ = inv.takePending()
        let nextMetrics = TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 1.0, baselinePoints: 3)
        state.setCellMetrics(nextMetrics)
        XCTAssertEqual(inv.takePending(), [.content])
        state.setCellMetrics(nextMetrics) // unchanged -> must NOT notify
        XCTAssertFalse(inv.hasPending)

        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.cellMetrics, nextMetrics)
        XCTAssertEqual(frame.images.visiblePlacements.count, 1)
        XCTAssertEqual(frame.images.visiblePlacements[0].cols, 8)
        XCTAssertEqual(frame.images.visiblePlacements[0].rows, 4)

        // CSI 16t reflects installed cell metrics.
        feed("\u{1b}[16t", into: state)
        let responses1 = state.drainEvents().compactMap { ev -> String? in
            if case .send(let d) = ev { return String(decoding: d, as: UTF8.self) }
            return nil
        }
        XCTAssertTrue(responses1.contains("\u{1b}[6;16;8t"), "got \(responses1)")
        binding.unbind()
    }

    // MARK: - Kitty Regular, Alpha Flags, Same-ID Replace, In-Place Edit, Delete, LRU Non-Invalidation

    func testKittyRegularReplaceEditDeleteAlphaFlagsAndLRUNonInvalidation() throws {
        let state = TerminalStateGuard(options: .init(cols: 40, rows: 10))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()

        // 1) Raw f=32 -> straight RGBA (isPremultiplied == false).
        let rawA = Data([255, 0, 0, 128, 0, 255, 0, 128, 0, 0, 255, 128, 255, 255, 0, 128]) // 2x2 RGBA
        feed(kittyAPC("a=T,f=32,s=2,v=2,i=10,p=1,c=2,r=2,z=-5,q=2", rawBytes: rawA), into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.images.visiblePlacements.count, 1)
        let p0 = frame.images.visiblePlacements[0]
        XCTAssertEqual(p0.kind, .kittyDirect)
        XCTAssertEqual(p0.kittyImageID, 10)
        XCTAssertEqual(p0.kittyPlacementID, 1)
        XCTAssertEqual(p0.cols, 2)
        XCTAssertEqual(p0.rows, 2)
        XCTAssertEqual(p0.zIndex, -5)
        let res0 = try XCTUnwrap(frame.images.resources[p0.resourceKey])
        guard case .rgba(let bytes0, 2, 2, let premul0) = res0.payload else {
            return XCTFail("Expected straight RGBA payload")
        }
        XCTAssertFalse(premul0)
        XCTAssertEqual(bytes0, rawA)

        // 2) Same-ID image replacement (a=t,i=10) with zero dirty text rows MUST bump imageRevision & key.revision.
        let rawB = Data(repeating: 0x33, count: 16)
        let imgRev0 = frame.images.imageRevision
        feed(kittyAPC("a=t,f=32,s=2,v=2,i=10,q=2", rawBytes: rawB), into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertTrue(frame.dirtyLines.isEmpty, "Replacing Kitty payload touches no text cells")
        XCTAssertEqual(frame.images.imageRevision, imgRev0 + 1)
        let p1 = try XCTUnwrap(frame.images.visiblePlacements.first)
        XCTAssertEqual(p1.resourceKey.resourceID, p0.resourceKey.resourceID)
        XCTAssertEqual(p1.resourceKey.revision, p0.resourceKey.revision + 1)
        let res1 = try XCTUnwrap(frame.images.resources[p1.resourceKey])
        guard case .rgba(let bytes1, 2, 2, false) = res1.payload else {
            return XCTFail("Expected updated straight RGBA")
        }
        XCTAssertEqual(bytes1, rawB)

        // 3) In-place placement edit (same i=10, p=1, new c=4, r=3, C=1).
        let plRevBeforeEdit = frame.images.placementRevision
        let imgRevBeforeEdit = frame.images.imageRevision
        feed(kittyAPC("a=p,i=10,p=1,c=4,r=3,C=1,q=2"), into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertGreaterThan(frame.images.placementRevision, plRevBeforeEdit)
        XCTAssertEqual(frame.images.imageRevision, imgRevBeforeEdit, "a=p LRU access must NOT bump imageRevision")
        XCTAssertEqual(frame.images.visiblePlacements.count, 1)
        XCTAssertEqual(frame.images.visiblePlacements[0].cols, 4)
        XCTAssertEqual(frame.images.visiblePlacements[0].rows, 3)

        // 4) Pure LRU access tick MUST NOT bump imageRevision/placementRevision or make copyFrame return true.
        let revSnapshot = (frame.images.imageRevision, frame.images.placementRevision)
        state.withParserLock { terminal in
            if var img = terminal.kittyGraphicsState.imagesById[10] {
                img.lastAccessTick &+= 1
                terminal.kittyGraphicsState.imagesById[10] = img
            }
        }
        XCTAssertFalse(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.images.imageRevision, revSnapshot.0)
        XCTAssertEqual(frame.images.placementRevision, revSnapshot.1)

        // 5) Cropped PNG (B8: zero PNG decode under lock — expressed as normalized bottom-left UV metadata on `.png` payload!).
        let png = makePNGData(width: 8, height: 8, rgba: (20, 120, 220, 200))
        feed(kittyAPC("a=T,f=100,i=11,p=2,x=0,y=0,w=4,h=4,C=1,q=2", rawBytes: png), into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        let croppedPlacement = try XCTUnwrap(frame.images.visiblePlacements.first { $0.kittyImageID == 11 })
        let croppedRes = try XCTUnwrap(frame.images.resources[croppedPlacement.resourceKey])
        guard case .png(let storedPng) = croppedRes.payload else {
            return XCTFail("Expected off-lock uncropped .png payload (B8 zero-decode crop under lock), got \(croppedRes.payload)")
        }
        XCTAssertEqual(storedPng, png)
        XCTAssertEqual(croppedPlacement.uvOriginX, 0.0, accuracy: 0.001)
        XCTAssertEqual(croppedPlacement.uvWidth, 0.5, accuracy: 0.001)
        XCTAssertEqual(croppedPlacement.uvOriginY, 0.5, accuracy: 0.001, "Top-left crop y=0,h=4 of 8px maps to bottom-left v=[0.5, 1.0]")
        XCTAssertEqual(croppedPlacement.uvHeight, 0.5, accuracy: 0.001)
        #if canImport(Metal)
        let decodedCropped = try XCTUnwrap(TerminalImagePayloadDecoder.decodeToBottomLeftRGBA(croppedRes.payload))
        XCTAssertTrue(decodedCropped.isPremultiplied, "Off-lock CG-decoded PNG must mark isPremultiplied = true")
        #endif

        // 6) Kitty f=24 (24-bit RGB) converts to straight RGBA (isPremultiplied == false) & C=0 advances cursor.
        let rgb24 = Data([10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 110, 120]) // 2x2 RGB
        feed("\u{1b}[1;1H" + kittyAPC("a=T,f=24,s=2,v=2,i=12,p=3,c=3,r=2,C=0,q=2", rawBytes: rgb24), into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        let p24 = try XCTUnwrap(frame.images.visiblePlacements.first { $0.kittyImageID == 12 })
        let res24 = try XCTUnwrap(frame.images.resources[p24.resourceKey])
        guard case .rgba(let bytes24, 2, 2, let premul24) = res24.payload else {
            return XCTFail("Expected f=24 straight RGBA payload")
        }
        XCTAssertFalse(premul24)
        XCTAssertEqual(Array(bytes24.prefix(4)), [10, 20, 30, 255])
        XCTAssertEqual(frame.inputAnchor.col, 3, "C=0 must advance cursor horizontally by cols")
        XCTAssertEqual(frame.inputAnchor.viewportRow, 2, "C=0 must advance cursor vertically by rows")

        // Verify ImageSizeRequest Sendable & Equatable conformance.
        let sizeReq: any Sendable = ImageSizeRequest.cells(3)
        XCTAssertEqual(sizeReq as? ImageSizeRequest, .cells(3))

        // 7) Delete placement & free data (a=d,d=I,i=10).
        feed(kittyAPC("a=d,d=I,i=10,q=2"), into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertNil(frame.images.visiblePlacements.first { $0.kittyImageID == 10 })
        XCTAssertNil(frame.images.resources[p1.resourceKey])
    }

    // MARK: - Kitty Unicode Virtual Placements (Explicit, Implicit c==0/r==0, Omit Invalid)

    func testKittyUnicodeVirtualPlacementsExplicitImplicitAndOmitInvalid() throws {
        let state = TerminalStateGuard(options: .init(cols: 40, rows: 8))
        state.setCellMetrics(TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 1.0, baselinePoints: 3))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()

        // Transmit 32x32 image i=7 (with 8x16 cells -> implicit 4 cols x 2 rows).
        let pixels = Data(repeating: 0xEE, count: 32 * 32 * 4)
        feed(kittyAPC("a=t,f=32,s=32,v=32,i=7,q=2", rawBytes: pixels), into: state)

        // Virtual placement with c=0, r=0 -> must resolve to 4x2 (NOT 1x1!).
        feed(kittyAPC("a=p,U=1,i=7,p=1,q=2"), into: state)

        // Write U+10EEEE placeholder with ANSI256 fg color 7 (encodes imageId=7).
        feed("\u{1b}[38;5;7m\u{10EEEE}\u{1b}[0m", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        let vp1 = try XCTUnwrap(frame.images.visiblePlacements.first { $0.kind == .kittyVirtual })
        XCTAssertEqual(vp1.kittyImageID, 7)
        XCTAssertEqual(vp1.kittyPlacementID, 1)
        XCTAssertEqual(vp1.cols, 4, "c=0 must resolve from 32px / 8px = 4 cols, never 1")
        XCTAssertEqual(vp1.rows, 2, "r=0 must resolve from 32px / 16px = 2 rows, never 1")
        XCTAssertNotNil(frame.images.resources[vp1.resourceKey])

        // Edit virtual placement in-place to explicit c=6, r=3 (zero dirty text rows!).
        feed(kittyAPC("a=p,U=1,i=7,p=1,c=6,r=3,q=2"), into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertTrue(frame.dirtyLines.isEmpty)
        let vp2 = try XCTUnwrap(frame.images.visiblePlacements.first { $0.kind == .kittyVirtual })
        XCTAssertEqual(vp2.cols, 6)
        XCTAssertEqual(vp2.rows, 3)

        // Verify unresolvable virtual grid (0x0 resource dims with c=0 or r=0) returns nil instead of 1x1.
        let emptyRes = TerminalImageResource(
            key: ImageResourceKey(sourceGeneration: 1, resourceID: 99, revision: 1),
            payload: .png(Data()),
            pixelWidth: 0,
            pixelHeight: 0
        )
        let badEntry = GuardedVirtualPlacement(
            id: 1, imageId: 99, placementId: 1, col: 0, row: 0, cols: 0, rows: 0,
            pixelOffsetX: 0, pixelOffsetY: 0, zIndex: 0, isAlternateBuffer: false
        )
        XCTAssertNil(TerminalGuardImages.resolveVirtualGrid(entry: badEntry, resource: emptyRes, metrics: .default))
    }

    // MARK: - Sixel, iTerm2 Inline, History Trim & Restore Invalidation

    func testSixelITermInlineHistoryTrimAndRestoreInvalidation() async throws {
        let state = TerminalStateGuard(options: .init(cols: 20, rows: 4, scrollback: 4, queryResponsePolicy: .localFull))
        state.setCellMetrics(TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 1.0, baselinePoints: 3))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()

        // 1) Sixel 16x12 red block (2 sixel bands = 12px tall -> 2 cols x 1 row).
        let sixel = "\u{1b}Pq#0;2;100;0;0#0!16~-#0!16~-\u{1b}\\"
        feed(sixel, into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        let sixelPlacement = try XCTUnwrap(frame.images.visiblePlacements.first { $0.kind == .inline })
        XCTAssertEqual(sixelPlacement.cols, 2)
        XCTAssertEqual(sixelPlacement.rows, 1)
        let sixelRes = try XCTUnwrap(frame.images.resources[sixelPlacement.resourceKey])
        guard case .rgba(_, 16, 12, let premul) = sixelRes.payload else {
            return XCTFail("Expected Sixel RGBA payload")
        }
        XCTAssertFalse(premul, "Sixel must be straight RGBA")

        // 2) iTerm2 inline image with width=3 cells, height=auto, preserveAspectRatio=1.
        let png = makePNGData(width: 24, height: 48, rgba: (0, 200, 100, 255)) // 1:2 aspect
        let iterm = "\u{1b}]1337;File=inline=1;width=3;height=auto;preserveAspectRatio=1:\(png.base64EncodedString())\u{7}"
        feed(iterm, into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        let itermPlacement = try XCTUnwrap(frame.images.visiblePlacements.last { $0.kind == .inline })
        XCTAssertEqual(itermPlacement.cols, 3)
        XCTAssertEqual(itermPlacement.rows, 3) // 3*8 = 24px wide -> 48px tall -> 48/16 = 3 rows
        let itermRes = try XCTUnwrap(frame.images.resources[itermPlacement.resourceKey])
        guard case .encoded(let encodedData, 24, 48) = itermRes.payload else {
            return XCTFail("Expected iTerm2 encoded payload")
        }
        XCTAssertEqual(encodedData, png)

        // 3) Checkpoint restore bumps sourceGeneration and clears all images (no stale resurrection).
        let checkpoint = try state.serializeState()
        let sourceGenBefore = frame.images.sourceGeneration
        try state.restoreState(checkpoint)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertGreaterThan(frame.images.sourceGeneration, sourceGenBefore)
        XCTAssertTrue(frame.images.visiblePlacements.isEmpty)
        XCTAssertTrue(frame.images.resources.isEmpty)

        // 4) History trim: partial eviction adjusts absoluteRow/rows/UV, full eviction drops cleanly.
        let trimState = TerminalStateGuard(options: .init(cols: 20, rows: 4, scrollback: 4, queryResponsePolicy: .localFull)) // maxLength = 8
        trimState.setCellMetrics(TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 1.0, baselinePoints: 3))
        let trimSource = TerminalRenderSource(state: trimState)
        var trimFrame = TerminalRenderFrame()
        let tallPng = makePNGData(width: 16, height: 48, rgba: (80, 90, 240, 255)) // 2 cols x 3 rows (16x48 at 8x16 cell)
        let tallIterm = "\u{1b}]1337;File=inline=1;width=2;height=3;preserveAspectRatio=0:\(tallPng.base64EncodedString())\u{7}"
        feed(tallIterm, into: trimState) // occupies rows 0, 1, 2; cursor now on row 3
        XCTAssertTrue(trimSource.copyFrame(into: &trimFrame))
        let initialTall = try XCTUnwrap(trimFrame.images.visiblePlacements.first)
        XCTAssertEqual(initialTall.rows, 3)
        XCTAssertEqual(initialTall.uvOriginY, 0, accuracy: 0.001)
        XCTAssertEqual(initialTall.uvHeight, 1, accuracy: 0.001)

        // 4 newlines fill the 8-line ring; the 5th newline recycles row 0 (evicting slice 0 of the 3-row image).
        for i in 0..<5 { feed("push-\(i)\r\n", into: trimState) }
        await MainActor.run { _ = trimState.scroll(.toLine(0)) }
        XCTAssertTrue(trimSource.copyFrame(into: &trimFrame))
        let partial = try XCTUnwrap(trimFrame.images.visiblePlacements.first)
        XCTAssertEqual(partial.absoluteRow, 0)
        XCTAssertEqual(partial.rows, 2)
        XCTAssertEqual(partial.pixelHeight, 32)
        // Bottom-left UVs (v = 0 visual bottom, v = 1 visual top): trimming top row retains bottom 32/48.
        XCTAssertEqual(partial.uvOriginY, 0.0, accuracy: 0.001)
        XCTAssertEqual(partial.uvHeight, Float(32.0 / 48.0), accuracy: 0.01)
        await MainActor.run { _ = trimState.scroll(.toBottom) }

        // Push past remaining rows -> image fully evicted.
        for i in 0..<10 { feed("scroll-\(i)\r\n", into: trimState) }
        XCTAssertTrue(trimSource.copyFrame(into: &trimFrame))
        XCTAssertTrue(trimFrame.images.visiblePlacements.isEmpty)
        XCTAssertTrue(trimFrame.images.resources.isEmpty)

        // 5) Direct resetNormalBuffer() with attached images bumps placementRevision and clears placements.
        feed(sixel, into: trimState)
        XCTAssertTrue(trimSource.copyFrame(into: &trimFrame))
        XCTAssertEqual(trimFrame.images.visiblePlacements.count, 1)
        let plRevBeforeReset = trimFrame.images.placementRevision
        trimState.withLock { $0.resetNormalBuffer() }
        XCTAssertTrue(trimSource.copyFrame(into: &trimFrame))
        XCTAssertGreaterThan(trimFrame.images.placementRevision, plRevBeforeReset)
        XCTAssertTrue(trimFrame.images.visiblePlacements.isEmpty)
        XCTAssertTrue(trimFrame.images.resources.isEmpty)
    }

    // MARK: - Large Invisible Image Table O(visible) copyFrame Lock Time <= 0.5 ms

    func testLargeInvisibleImageTableCopyFrameIsOVisibleUnderHalfMillisecond() {
        let state = TerminalStateGuard(options: .init(cols: 80, rows: 24, scrollback: 2000))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()

        // Populate 600 invisible Kitty images + 200 offscreen virtual placements in history.
        let tinyPixels = Data(repeating: 0x7F, count: 4 * 4 * 4)
        let b64 = tinyPixels.base64EncodedString()
        state.withLock { terminal in
            for id in 1...600 {
                terminal.feed(text: "\u{1b}_Ga=t,f=32,s=4,v=4,i=\(id),q=2;\(b64)\u{1b}\\")
                if id <= 200 {
                    terminal.feed(text: "\u{1b}_Ga=p,U=1,i=\(id),p=1,c=2,r=1,q=2\u{1b}\\")
                }
            }
            // Place 100 direct Kitty images in history then scroll them far off-screen.
            for id in 1...100 {
                terminal.feed(text: "\u{1b}_Ga=p,i=\(id),p=2,c=2,r=1,q=2\u{1b}\\\r\n")
            }
            for i in 0..<120 {
                terminal.feed(text: "history-line-\(i)\r\n")
            }
            // Place exactly 1 visible Kitty image at current viewport.
            terminal.feed(text: "\u{1b}_Ga=p,i=600,p=9,c=2,r=1,C=1,q=2\u{1b}\\")
        }

        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.images.visiblePlacements.count, 1, "Must hand off ONLY visible placement")
        XCTAssertEqual(frame.images.resources.count, 1, "Must NEVER copy full 600-image table")
        XCTAssertEqual(frame.images.visiblePlacements[0].kittyImageID, 600)

        // Measure 200 copyFrame lock-hold durations (separated cleanly via onLock/onUnlock).
        let clock = ContinuousClock()
        var lockDurations: [Duration] = []
        lockDurations.reserveCapacity(200)
        for step in 0..<200 {
            feed("\u{1b}[2;1Htick-\(step)", into: state)
            var lockStart = clock.now
            var lockEnd = lockStart
            let updated = source.copyFrame(
                into: &frame,
                onLock: { lockStart = clock.now },
                onUnlock: { lockEnd = clock.now }
            )
            XCTAssertTrue(updated)
            XCTAssertEqual(frame.images.visiblePlacements.count, 1)
            lockDurations.append(lockEnd - lockStart)
        }
        lockDurations.sort()
        let p95 = lockDurations[Int(Double(lockDurations.count) * 0.95)]
        #if !DEBUG
        XCTAssertLessThanOrEqual(p95, .microseconds(500), "P95 copyFrame lock hold exceeded 0.5ms: \(p95)")
        #else
        // Debug builds still run well under 2ms with O(visible) complexity (no 600-image scan).
        XCTAssertLessThanOrEqual(p95, .milliseconds(2), "Debug P95 copyFrame lock hold unexpectedly slow: \(p95)")
        #endif
    }

    // MARK: - Concurrent M2 TSan Stress

    func testConcurrentKittyMutationsAndCopyFrameTSan() async {
        let state = TerminalStateGuard(options: .init(cols: 40, rows: 8, scrollback: 64))
        let source = TerminalRenderSource(state: state)
        let b64A = Data(repeating: 0x11, count: 64).base64EncodedString()
        let b64B = Data(repeating: 0x22, count: 64).base64EncodedString()

        let parser = Task.detached {
            for i in 0..<80 {
                let payload = i.isMultiple(of: 2) ? b64A : b64B
                let seq = Array("\u{1b}_Ga=T,f=32,s=4,v=4,i=1,p=1,c=2,r=1,C=1,q=2;\(payload)\u{1b}\\".utf8)
                _ = state.feed(seq[...])
                if i.isMultiple(of: 10) {
                    let del = Array("\u{1b}_Ga=d,d=i,i=1,p=1,q=2\u{1b}\\".utf8)
                    _ = state.feed(del[...])
                }
            }
        }
        let reader = Task.detached {
            var frame = TerminalRenderFrame()
            var seen = 0
            for _ in 0..<150 {
                if source.copyFrame(into: &frame) {
                    seen += 1
                    for p in frame.images.visiblePlacements {
                        XCTAssertNotNil(frame.images.resources[p.resourceKey])
                    }
                }
            }
            return seen
        }
        await parser.value
        let count = await reader.value
        XCTAssertGreaterThan(count, 0)
    }

    // MARK: - B8/C5: Fast PNG Header Parse, Predecoded Zero-Copy Path & Same-ID Replace/Delete Lock Hold

    func testKittySameIDReplaceDeleteOffLockRetirementAndPredecodedDataPath() throws {
        let state = TerminalStateGuard(options: .init(cols: 40, rows: 10))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()

        // Prepare pixels outside the parser lock and inspect the retired resource after unlocking.
        let rgba = Data(repeating: 0x5A, count: 16 * 16 * 4)
        let png = makePNGData(width: 8, height: 12, rgba: (10, 200, 30, 255))
        let retired = state.withLock { _ in
            var retired: [Any] = []
            state.owner.images.didStoreKittyImage(
                imageId: 55, payload: .rgba(bytes: rgba, width: 16, height: 16),
                replaced: nil, retired: &retired
            )
            state.owner.images.didStoreKittyImage(
                imageId: 55, payload: .png(png), replaced: nil, retired: &retired
            )
            return retired
        }
        guard let previous = retired.first as? TerminalImageResource,
              case .rgba(let pixels, 16, 16, false) = previous.payload else {
            return XCTFail("Expected the original RGBA resource")
        }
        XCTAssertEqual(pixels, rgba)
        XCTAssertEqual(retired.count, 1, "Replaced resource must be retired off-lock")
        let pngRes = try XCTUnwrap(state.withViewportLock { _ in state.owner.images.kittyResource(for: 55) })
        XCTAssertEqual(pngRes.pixelWidth, 8); XCTAssertEqual(pngRes.pixelHeight, 12)

        // Repeated same-ID replace + delete copyFrame lock-hold check (0/1 visible placement stack path).
        let raw = Data(repeating: 0x77, count: 16 * 16 * 4).base64EncodedString()
        var maxHoldNs: UInt64 = 0
        for _ in 0..<40 {
            feed("\u{1b}[1;1H\u{1b}_Ga=T,f=32,s=16,v=16,i=77,p=1,c=2,r=1,q=2;\(raw)\u{1b}\\", into: state)
            var t0: UInt64 = 0; var t1: UInt64 = 0
            XCTAssertTrue(source.copyFrame(into: &frame, onLock: { t0 = DispatchTime.now().uptimeNanoseconds }, onUnlock: { t1 = DispatchTime.now().uptimeNanoseconds }))
            maxHoldNs = max(maxHoldNs, t1 &- t0)
            feed("\u{1b}_Ga=d,d=i,i=77,q=2;\u{1b}\\", into: state)
            XCTAssertTrue(source.copyFrame(into: &frame, onLock: { t0 = DispatchTime.now().uptimeNanoseconds }, onUnlock: { t1 = DispatchTime.now().uptimeNanoseconds }))
            maxHoldNs = max(maxHoldNs, t1 &- t0)
        }
        #if !DEBUG
        XCTAssertLessThanOrEqual(maxHoldNs, 500_000, "Release max C5 copyFrame lock hold exceeded 0.5 ms: \(maxHoldNs) ns")
        #else
        XCTAssertLessThanOrEqual(maxHoldNs, 5_000_000, "Debug max C5 copyFrame lock hold unexpectedly slow: \(maxHoldNs) ns")
        #endif
    }
}
