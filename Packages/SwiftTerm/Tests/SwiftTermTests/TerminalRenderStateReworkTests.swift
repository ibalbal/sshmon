import XCTest
@testable import SwiftTerm

final class TerminalRenderStateReworkTests: XCTestCase {
    private func feed(_ text: String, into state: TerminalStateGuard) {
        var input = Array(text.utf8)[...]
        while !input.isEmpty {
            let consumed = state.feed(input)
            XCTAssertGreaterThan(consumed, 0)
            input = input.dropFirst(consumed)
        }
    }

    private func buildSnapshot(
        source: TerminalRenderSource, frame: inout TerminalRenderFrame, model: TerminalRowModel,
        cols: Int, rows: Int, revision: UInt64
    ) -> TerminalPresentedSnapshot {
        _ = source.copyFrame(into: &frame)
        let pres = TerminalRenderFixtureBuilder.makePresentation(
            cols: cols, rows: rows, scale: 2.0, cellWidthPoints: 8.0, cellHeightPoints: 16.0, layoutRevision: revision
        )
        return model.buildScene(
            frame: frame, presentation: pres, sessionID: source.sourceID, bindingGeneration: 1, sceneRevision: revision
        ).presentedSnapshot
    }

    /// Generates a minimal valid PNG (8-bit RGBA, stored zlib block) with exact dimensions.
    private func makeValidPNG(width: Int, height: Int) -> Data {
        func be32(_ v: UInt32) -> [UInt8] {
            [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        }
        func crc32(_ bytes: [UInt8]) -> UInt32 {
            var crc: UInt32 = 0xFFFF_FFFF
            for b in bytes {
                crc ^= UInt32(b)
                for _ in 0..<8 { crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : (crc >> 1) }
            }
            return crc ^ 0xFFFF_FFFF
        }
        func chunk(_ type: [UInt8], _ payload: [UInt8]) -> [UInt8] {
            let body = type + payload
            return be32(UInt32(payload.count)) + body + be32(crc32(body))
        }
        var s1: UInt32 = 1, s2: UInt32 = 0
        var raw = [UInt8]()
        raw.reserveCapacity(height * (1 + width * 4))
        for _ in 0..<height {
            raw.append(0)
            raw.append(contentsOf: repeatElement(0x80, count: width * 4))
        }
        for b in raw { s1 = (s1 + UInt32(b)) % 65521; s2 = (s2 + s1) % 65521 }
        let len = UInt16(raw.count), nlen = ~len
        let zlib = [0x78, 0x01, 0x01, UInt8(len & 0xFF), UInt8(len >> 8), UInt8(nlen & 0xFF), UInt8(nlen >> 8)]
            + raw + be32((s2 << 16) | s1)
        let ihdr = be32(UInt32(width)) + be32(UInt32(height)) + [8, 6, 0, 0, 0]
        return Data(
            [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
                + chunk([0x49, 0x48, 0x44, 0x52], ihdr)
                + chunk([0x49, 0x44, 0x41, 0x54], zlib)
                + chunk([0x49, 0x45, 0x4E, 0x44], [])
        )
    }

    // MARK: - B8: Off-Lock Staged Resize, 3-Timestamp Hooks, UV Crop & Indexed Relayout

    @MainActor
    func testOffLockStagedResizePreservesAnchorAndReportsThreePhaseHooks() {
        let state = TerminalStateGuard(options: .init(cols: 24, rows: 6, scrollback: 10_000))
        let source = TerminalRenderSource(state: state)
        var bulk = ""
        for i in 0..<4_000 {
            bulk += "line-\(String(format: "%05d", i))-payload\r\n"
        }
        feed(bulk, into: state)

        _ = state.scroll(.toLine(1_500))
        var frameBefore = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frameBefore))
        let reflowBefore = frameBefore.updateHint.reflowGeneration

        var events: [String] = []
        let measurement = state.resizeMeasured(
            cols: 12,
            rows: 6,
            onLock: { events.append("lock") },
            onUnlock: { events.append("unlock") }
        )

        XCTAssertEqual(measurement.lockAcquisitions, 2, "Off-lock staged resize must acquire lock only for snapshot + O(1) commit")
        XCTAssertEqual(events, ["lock", "unlock", "lock", "unlock"])
        XCTAssertGreaterThan(measurement.offLockNs, measurement.maxSingleHoldNs, "Bulk reflow must run off-lock")

        var frameAfter = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frameAfter))
        XCTAssertEqual(frameAfter.updateHint.reflowGeneration, reflowBefore + 1)
        XCTAssertEqual(frameAfter.cols, 12)
        let visOffset = frameAfter.scroll.topLine - frameAfter.firstLineAbsoluteIndex
        let topText = String(frameAfter.lines[visOffset].cells.prefix { $0.code != 0 }.map { $0.getCharacter() })
        XCTAssertTrue(topText.hasPrefix("line-01500"), "Reading anchor must survive off-lock reflow, got: \(topText)")

        // Verify 3-timestamp hooks on scroll, withLock, and copyFrame.
        var scrollHooks: [String] = []
        _ = state.scroll(.lines(1), onLock: { scrollHooks.append("L") }, onUnlock: { scrollHooks.append("U") })
        XCTAssertEqual(scrollHooks, ["L", "U"])

        var lockHooks: [String] = []
        state.withLock(onLock: { lockHooks.append("L") }, onUnlock: { lockHooks.append("U") }) { _ in }
        XCTAssertEqual(lockHooks, ["L", "U"])

        var copyHooks: [String] = []
        _ = source.copyFrame(into: &frameAfter, onLock: { copyHooks.append("L") }, onUnlock: { copyHooks.append("U") })
        XCTAssertEqual(copyHooks, ["L", "U"])
    }

    func testKittyCropUsesUVMetadataReusingBackingResourceAndRejectsInvalidCrop() throws {
        let state = TerminalStateGuard(options: .init(cols: 40, rows: 10, scrollback: 200, queryResponsePolicy: .localFull))
        state.setCellMetrics(TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 2.0, baselinePoints: 4))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()

        // 1. Transmit 8x8 PNG (id=42) without displaying (`a=t,f=100`).
        let pngBase64 = makeValidPNG(width: 8, height: 8).base64EncodedString()
        feed("\u{1b}_Ga=t,f=100,i=42,q=2;\(pngBase64)\u{1b}\\", into: state)

        // 2. Display cropped subrect (x=2, y=2, w=4, h=4) at cursor (`a=p`).
        feed("\u{1b}[1;1H\u{1b}_Ga=p,i=42,p=7,x=2,y=2,w=4,h=4,c=2,r=2,q=2;\u{1b}\\", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        let placement = try XCTUnwrap(frame.images.visiblePlacements.first)
        XCTAssertEqual(placement.kittyImageID, 42)
        XCTAssertEqual(placement.uvOriginX, 0.25, accuracy: 1e-4)
        XCTAssertEqual(placement.uvOriginY, 0.25, accuracy: 1e-4)
        XCTAssertEqual(placement.uvWidth, 0.5, accuracy: 1e-4)
        XCTAssertEqual(placement.uvHeight, 0.5, accuracy: 1e-4)
        XCTAssertEqual(frame.images.resources.count, 1, "UV crop must reuse backing Kitty resource without copying pixels")
        if case .png = frame.images.resources[placement.resourceKey]?.payload {
            // Expected: backing resource stayed untouched encoded PNG (zero PNG decode under lock!).
        } else {
            XCTFail("Expected cropped placement to reference original encoded PNG resource")
        }

        // 3. Invalid out-of-bounds crop MUST still return Kitty `EINVAL: bad crop` response.
        _ = state.drainEvents()
        feed("\u{1b}_Ga=p,i=42,p=8,x=20,y=0,w=4,h=4;\u{1b}\\", into: state)
        let responses = state.drainEvents().compactMap { event -> String? in
            if case .send(let d) = event { return String(decoding: d, as: UTF8.self) }
            return nil
        }
        XCTAssertTrue(responses.contains { $0.contains("EINVAL: bad crop") }, "responses=\(responses)")
    }

    func testIndexedImageRelayoutUpdatesPlacementsWithoutFullHistoryScan() throws {
        let state = TerminalStateGuard(options: .init(cols: 40, rows: 6, scrollback: 2_000, queryResponsePolicy: .localFull))
        state.setCellMetrics(TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 1.0, baselinePoints: 4))
        let source = TerminalRenderSource(state: state)
        feed(String(repeating: "history\r\n", count: 1_000), into: state)

        // Place a 32x32 RGBA Kitty image (auto cell grid: 32/8=4 cols x 32/16=2 rows at scale 1x).
        let rgbaBase64 = Data(repeating: 0xCC, count: 32 * 32 * 4).base64EncodedString()
        feed("\u{1b}_Ga=T,f=32,s=32,v=32,i=9,q=2;\(rgbaBase64)\u{1b}\\", into: state)

        var frame1 = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame1))
        let p1 = try XCTUnwrap(frame1.images.visiblePlacements.first)
        XCTAssertEqual(p1.cols, 4)
        XCTAssertEqual(p1.rows, 2)

        // Confirm buffer image row index only tracks the 2 rows containing the image (not all 1000+ rows).
        let indexedRowCount = state.readContent { terminal in
            terminal.buffer.rowsContainingImages(in: 0..<terminal.buffer.lines.count).count
        }
        XCTAssertLessThanOrEqual(indexedRowCount, 3)

        // Double cell pixel dimensions (scale 2x -> 16x32 px cells -> 32x32 image becomes 2x1 cells).
        state.setCellMetrics(TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 2.0, baselinePoints: 4))
        var frame2 = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame2))
        let p2 = try XCTUnwrap(frame2.images.visiblePlacements.first)
        XCTAssertEqual(p2.cols, 2)
        XCTAssertEqual(p2.rows, 1)
    }

    // MARK: - S2: History-Anchored Selection Both-Endpoints Validation & Deterministic Reflow

    @MainActor
    func testAnchoredSelectionPreservesSourceGenerationAndRejectsCrossGenerationDrag() throws {
        let state = TerminalStateGuard(options: .init(cols: 20, rows: 4, scrollback: 20))
        let source = TerminalRenderSource(state: state)
        let model = TerminalRowModel()
        var frame = TerminalRenderFrame()
        feed("row0\r\nrow1\r\nrow2\r\nrow3", into: state)

        let snap1 = buildSnapshot(source: source, frame: &frame, model: model, cols: 20, rows: 4, revision: 1)
        let hitStart = try XCTUnwrap(snap1.hitTest(point: TerminalPoint(x: 4, y: 8)))

        // Enter alt screen -> advances bufferGeneration.
        feed("\u{1b}[?1049halt0\r\nalt1", into: state)
        let snap2 = buildSnapshot(source: source, frame: &frame, model: model, cols: 20, rows: 4, revision: 2)
        let hitEnd = try XCTUnwrap(snap2.hitTest(point: TerminalPoint(x: 12, y: 24)))
        XCTAssertNotEqual(hitStart.bufferGeneration, hitEnd.bufferGeneration)

        // Request built via snap2 MUST preserve hitStart's original bufferGeneration (NEVER overwrite from snap2!).
        let req = snap2.makeAnchoredSelectionRequest(from: hitStart, to: hitEnd)
        XCTAssertEqual(req.bufferGeneration, hitStart.bufferGeneration)
        XCTAssertEqual(req.endBufferGeneration, hitEnd.bufferGeneration)
        XCTAssertEqual(state.applyAnchoredSelection(req), .rejectedBufferChanged)
    }

    @MainActor
    func testAnchoredSelectionRejectsTrimmedOriginalAnchorNeverClampsToRow0() throws {
        let state = TerminalStateGuard(options: .init(cols: 20, rows: 4, scrollback: 6))
        let source = TerminalRenderSource(state: state)
        let model = TerminalRowModel()
        var frame = TerminalRenderFrame()

        // Fill scrollback completely (rows 0..9 in buffer).
        for i in 0..<10 {
            feed("line-\(i)\r\n", into: state)
        }
        _ = state.scroll(.toLine(0))
        let snap1 = buildSnapshot(source: source, frame: &frame, model: model, cols: 20, rows: 4, revision: 1)
        let hitTop = try XCTUnwrap(snap1.hitTest(point: TerminalPoint(x: 4, y: 8)))    // absoluteRow 0
        let hitLow = try XCTUnwrap(snap1.hitTest(point: TerminalPoint(x: 20, y: 56)))  // absoluteRow 3

        let forwardReq = snap1.makeAnchoredSelectionRequest(from: hitTop, to: hitLow)
        let reverseReq = snap1.makeAnchoredSelectionRequest(from: hitLow, to: hitTop)

        // Evict 2 oldest lines so row 0 is trimmed while row 3 STILL exists in buffer!
        feed("evict1\r\nevict2\r\n", into: state)

        XCTAssertEqual(
            state.applyAnchoredSelection(forwardReq),
            .rejectedTrimmed,
            "Trimmed mouse-down anchor MUST reject explicitly, NEVER clamp to row 0"
        )
        XCTAssertEqual(
            state.applyAnchoredSelection(reverseReq),
            .rejectedTrimmed,
            "Trimmed reverse-drag endpoint MUST reject explicitly, NEVER clamp to row 0"
        )
        XCTAssertNil(state.withViewportLock { $0.viewportSelection })

        // Non-trimmed drag (row 2 -> row 3 from snap1) MUST still translate cleanly to row 0 -> row 1.
        let hitRow2 = try XCTUnwrap(snap1.hitTest(point: TerminalPoint(x: 4, y: 40)))
        let survivingReq = snap1.makeAnchoredSelectionRequest(from: hitRow2, to: hitLow)
        guard case .applied(let range) = state.applyAnchoredSelection(survivingReq) else {
            return XCTFail("Expected surviving anchored selection to apply cleanly")
        }
        XCTAssertEqual(range.startRow, 0)
        XCTAssertEqual(range.endRow, 1)
    }

    @MainActor
    func testAnchoredSelectionReflowMapsDeterministicallyAndRejectsStaleOrTrimmed() throws {
        let state = TerminalStateGuard(options: .init(cols: 24, rows: 6, scrollback: 20))
        let source = TerminalRenderSource(state: state)
        let model = TerminalRowModel()
        var frame = TerminalRenderFrame()
        feed("ALPHA_0123456789_OMEGA\r\nSECOND_ROW", into: state)

        let snapWide = buildSnapshot(source: source, frame: &frame, model: model, cols: 24, rows: 6, revision: 1)
        // '0' is at col 6, '9' is at col 15 on row 0.
        let hit0 = try XCTUnwrap(snapWide.hitTest(point: TerminalPoint(x: 6 * 8 + 2, y: 8)))
        let hit9 = try XCTUnwrap(snapWide.hitTest(point: TerminalPoint(x: 15 * 8 + 2, y: 8)))
        let preReflowReq = snapWide.makeAnchoredSelectionRequest(from: hit0, to: hit9)
        XCTAssertNotNil(preReflowReq.startLogicalLineID)

        // Narrow to cols=12 so "ALPHA_012345" is row 0 and "6789_OMEGA" wraps onto row 1!
        state.resize(cols: 12, rows: 6)
        guard case .applied(let mapped) = state.applyAnchoredSelection(preReflowReq) else {
            return XCTFail("Expected deterministic logical-line reflow mapping to succeed")
        }
        XCTAssertEqual(mapped, TerminalSelectionRange(startRow: 0, startCol: 6, endRow: 1, endCol: 4))

        let snapNarrow = buildSnapshot(source: source, frame: &frame, model: model, cols: 12, rows: 6, revision: 2)
        XCTAssertEqual(snapNarrow.selectedTextInVisibleLines(), "0123456789")

        // Cross-reflow drag: start captured before resize (hit0 on snapWide), end captured after resize ('9' at row 1 col 3).
        let hit9Narrow = try XCTUnwrap(snapNarrow.hitTest(point: TerminalPoint(x: 3 * 8 + 2, y: 24)))
        let crossReflowReq = snapNarrow.makeAnchoredSelectionRequest(from: hit0, to: hit9Narrow)
        XCTAssertNotEqual(crossReflowReq.startReflowGeneration, crossReflowReq.endReflowGeneration)
        XCTAssertEqual(state.applyAnchoredSelection(crossReflowReq), .applied(mapped))

        // Stale request without logical anchor across reflow MUST explicitly reject.
        var staleReq = preReflowReq
        staleReq.startLogicalLineID = nil
        staleReq.endLogicalLineID = nil
        XCTAssertEqual(state.applyAnchoredSelection(staleReq), .rejectedBufferChanged)

        // Trimming the logical paragraph out of scrollback after reflow MUST return `.rejectedTrimmed`.
        for i in 0..<30 { feed("fill-\(i)\r\n", into: state) }
        XCTAssertEqual(state.applyAnchoredSelection(preReflowReq), .rejectedTrimmed)
    }

    // MARK: - S4: Palette Explicit vs Default Source (Identical-RGB Revision Bump)

    func testPaletteExplicitSourceTracksIdenticalRGBAndBumpsRevisionOnReset() throws {
        let state = TerminalStateGuard(options: .init(cols: 20, rows: 4, queryResponsePolicy: .localFull))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.palette.foregroundSource, .default)
        XCTAssertEqual(frame.palette.backgroundSource, .default)
        XCTAssertEqual(frame.palette.cursorSource, .default)
        XCTAssertTrue(frame.palette.explicitAnsiMask.isEmpty)

        // Set OSC 10 to EXACT default foreground RGB, OSC 11 to EXACT #000000, OSC 12 to exact theme cursor RGB.
        let rev0 = frame.palette.revision
        let fgHex = String(
            format: "rgb:%04x/%04x/%04x",
            frame.palette.foreground.red,
            frame.palette.foreground.green,
            frame.palette.foreground.blue
        )
        let ansi1 = frame.palette.ansiColor(at: 1)
        let ansi1Hex = String(format: "rgb:%04x/%04x/%04x", ansi1.red, ansi1.green, ansi1.blue)
        var lightPres = TerminalRenderFixtureBuilder.makePresentation(cols: 20, rows: 4, scale: 2.0)
        lightPres.appearance.defaultBackground = TerminalFrameColor(red8: 250, green8: 250, blue8: 245)
        lightPres.appearance.defaultForeground = TerminalFrameColor(red8: 120, green8: 120, blue8: 125)
        lightPres.appearance.cursorColor = TerminalFrameColor(red8: 0, green8: 120, blue8: 255)
        lightPres.accessibility.increasedContrast = true
        let cursorHex = String(
            format: "rgb:%04x/%04x/%04x",
            lightPres.appearance.cursorColor.red,
            lightPres.appearance.cursorColor.green,
            lightPres.appearance.cursorColor.blue
        )

        feed("X\u{1b}[1;1H\u{1b}]10;\(fgHex)\u{7}\u{1b}]11;#000000\u{7}\u{1b}]12;\(cursorHex)\u{7}\u{1b}]4;1;\(ansi1Hex)\u{7}", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame), "Default->Explicit flip with identical RGB MUST invalidate")
        XCTAssertGreaterThan(frame.palette.revision, rev0)
        XCTAssertEqual(frame.palette.foregroundSource, .explicit)
        XCTAssertEqual(frame.palette.backgroundSource, .explicit)
        XCTAssertEqual(frame.palette.cursorSource, .explicit)
        XCTAssertTrue(frame.palette.isAnsiColorExplicit(at: 1))
        XCTAssertFalse(frame.palette.isAnsiColorExplicit(at: 2))

        // OSC 10/11/12 query values MUST equal rendered scene pixel colors verbatim even under Light + increasedContrast!
        _ = state.drainEvents()
        feed("\u{1b}]10;?\u{7}\u{1b}]11;?\u{7}\u{1b}]12;?\u{7}", into: state)
        let queryResponses = state.drainEvents().compactMap { event -> String? in
            if case .send(let d) = event { return String(decoding: d, as: UTF8.self) }
            return nil
        }
        XCTAssertTrue(queryResponses.contains { $0.contains("10;\(fgHex)") }, "responses=\(queryResponses)")
        XCTAssertTrue(queryResponses.contains { $0.contains("11;rgb:0000/0000/0000") }, "responses=\(queryResponses)")
        XCTAssertTrue(queryResponses.contains { $0.contains("12;\(cursorHex)") }, "responses=\(queryResponses)")

        let model = TerminalRowModel()
        let explicitScene = model.buildScene(frame: frame, presentation: lightPres, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        XCTAssertEqual(explicitScene.clearColor, MetalColorSpace.linearColor(from: .defaultBackground, alpha: 1.0))
        XCTAssertEqual(explicitScene.rows[0].content.glyphs.first?.color, MetalColorSpace.linearColor(from: .defaultForeground, alpha: 1.0))
        XCTAssertEqual(explicitScene.cursor?.quads.first?.color, MetalColorSpace.linearColor(from: lightPres.appearance.cursorColor, alpha: 1.0))

        // OSC 110/111/112/104 reset back to `.default` with IDENTICAL RGB MUST bump palette revision & restore Light theme!
        let revExplicit = frame.palette.revision
        feed("\u{1b}]110\u{7}\u{1b}]111\u{7}\u{1b}]112\u{7}\u{1b}]104;1\u{7}", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame), "Explicit->Default flip with identical RGB MUST invalidate")
        XCTAssertGreaterThan(frame.palette.revision, revExplicit)
        XCTAssertEqual(frame.palette.foregroundSource, .default)
        XCTAssertEqual(frame.palette.backgroundSource, .default)
        XCTAssertEqual(frame.palette.cursorSource, .default)
        XCTAssertNil(frame.palette.cursor)
        XCTAssertFalse(frame.palette.isAnsiColorExplicit(at: 1))

        let resetScene = model.buildScene(frame: frame, presentation: lightPres, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)
        let lightBgLinear = MetalColorSpace.linearColor(from: lightPres.appearance.defaultBackground, alpha: 1.0)
        XCTAssertEqual(resetScene.clearColor, lightBgLinear)
        let resetFg = try XCTUnwrap(resetScene.rows[0].content.glyphs.first?.color)
        XCTAssertGreaterThanOrEqual(
            MetalColorSpace.contrastRatio(resetFg, lightBgLinear),
            7.0,
            "Reset default fg restores Light + increasedContrast >= 7.0"
        )
    }

    // MARK: - S6: copyFrame Clears dirtyLines Before DEC 2026 Early Return

    func testCopyFrameClearsPreviousDirtyLinesBeforeDEC2026EarlyReturn() {
        let state = TerminalStateGuard(options: .init(cols: 20, rows: 4))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()

        feed("hello\r\nworld", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertFalse(frame.dirtyLines.isEmpty, "Initial frame must carry dirty lines")

        feed("\u{1b}[?2026hmid-sync-update", into: state)
        XCTAssertFalse(source.copyFrame(into: &frame), "Active DEC 2026 must return false")
        XCTAssertTrue(frame.dirtyLines.isEmpty, "copyFrame MUST clear previous round dirtyLines before DEC 2026 early return")
    }

    @MainActor
    func testConcurrentOffLockResizeScrollAndCopyFrameIsDataRaceFree() async {
        let state = TerminalStateGuard(options: .init(cols: 40, rows: 10, scrollback: 2_000))
        let source = TerminalRenderSource(state: state)
        var text = ""
        for i in 0..<800 {
            text += "concurrent-resize-line-\(String(format: "%04d", i))-abcdefgh\r\n"
        }
        feed(text, into: state)

        let resizer = Task.detached {
            let widths = [20, 48, 30, 60, 24, 40]
            for round in 0..<18 {
                let c = widths[round % widths.count]
                state.resize(cols: c, rows: 10 + (round % 3))
            }
        }
        let reader = Task.detached {
            var localFrame = TerminalRenderFrame()
            for _ in 0..<200 {
                _ = source.copyFrame(into: &localFrame)
                XCTAssertTrue(localFrame.lines.allSatisfy { $0.cells.count == localFrame.cols })
            }
        }
        for step in 0..<200 {
            _ = state.scroll(.toLine(step % 300))
        }
        await resizer.value
        await reader.value
        XCTAssertGreaterThanOrEqual(state.readContent { $0.reflowGeneration }, 18)
    }

    @MainActor
    func testViewportMutationResetsStaleChangedRowCountFromPriorFeed() {
        let state = TerminalStateGuard(options: .init(cols: 20, rows: 6, scrollback: 40))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()

        // Full-screen feed produces changedRowCount == rows (6).
        feed(String(repeating: "scroll-line\r\n", count: 12), into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.changedRowCount, 6)

        // Viewport scroll / selection mutation MUST reset changedRowCount to 0 (no stale burst trigger).
        _ = state.scroll(.lines(-1))
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.changedRowCount, 0)

        feed(String(repeating: "more-lines\r\n", count: 8), into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertGreaterThan(frame.updateHint.changedRowCount, 0)

        state.setSelection(TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 0, endCol: 4))
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.changedRowCount, 0)
    }

    func testStreamingKittyChunkedRGB24UnalignedSplitsDecodeExactRGBAWithLowSliceHold() throws {
        let state = TerminalStateGuard(options: .init(cols: 100, rows: 30, scrollback: 200))
        state.setCellMetrics(TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 2.0, baselinePoints: 4))
        let source = TerminalRenderSource(state: state)
        func buildChunked(header: String, b64: String, chunkLen: Int) -> String {
            var out = "", offset = b64.startIndex, first = true
            while offset < b64.endIndex {
                let end = b64.index(offset, offsetBy: chunkLen, limitedBy: b64.endIndex) ?? b64.endIndex
                let more = end < b64.endIndex ? 1 : 0
                out += first ? "\u{1b}_G\(header),m=\(more);\(b64[offset..<end])\u{1b}\\" : "\u{1b}_Gm=\(more);\(b64[offset..<end])\u{1b}\\"
                first = false; offset = end
            }
            return out
        }
        // 1. Odd chunk size (333) over 64x64 RGB24 verifying carry handling & exact pixel values.
        var rgb = Data(capacity: 64 * 64 * 3)
        for p in 0..<(64 * 64) { rgb.append(contentsOf: [UInt8(p & 0xFF), UInt8((p >> 4) & 0xFF), 0xA5]) }
        feed(buildChunked(header: "a=T,f=24,s=64,v=64,x=8,y=8,w=32,h=32,i=91,p=1,c=4,r=2,q=2", b64: rgb.base64EncodedString(), chunkLen: 333), into: state)
        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame))
        let p91 = try XCTUnwrap(frame.images.visiblePlacements.first { $0.kittyImageID == 91 })
        guard case .rgba(let decoded, let w, let h, let premul) = frame.images.resources[p91.resourceKey]?.payload else {
            return XCTFail("Expected RGBA resource payload")
        }
        XCTAssertEqual(w, 64); XCTAssertEqual(h, 64); XCTAssertFalse(premul); XCTAssertEqual(decoded.count, 64 * 64 * 4)
        for p in [0, 1, 17, 1000, 4095] {
            let b = p * 4
            XCTAssertEqual([decoded[b], decoded[b + 1], decoded[b + 2], decoded[b + 3]], [UInt8(p & 0xFF), UInt8((p >> 4) & 0xFF), 0xA5, 255])
        }
        // 2. Large 512x512 RGB24 chunked upload (C7 workload): every single feed slice must stay strictly bounded.
        let largeB64 = Data(repeating: 0x5C, count: 512 * 512 * 3).base64EncodedString()
        let bytes = Array(buildChunked(header: "a=T,f=24,s=512,v=512,x=64,y=64,w=384,h=384,i=500,p=1,c=12,r=6,q=2", b64: largeB64, chunkLen: 4096).utf8)
        var slice = bytes[...]; var maxSliceNs: UInt64 = 0
        while !slice.isEmpty {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let consumed = state.feed(slice)
            let dt = DispatchTime.now().uptimeNanoseconds - t0
            maxSliceNs = max(maxSliceNs, dt)
            XCTAssertGreaterThan(consumed, 0)
            slice = slice.dropFirst(consumed)
        }
        let maxSliceMs = Double(maxSliceNs) / 1_000_000.0
        print(String(format: "C7-STREAM-CHECK 512x512 RGB24 max_slice=%.4fms", maxSliceMs))
        #if !DEBUG
        XCTAssertLessThanOrEqual(maxSliceMs, 2.0, "512x512 RGB24 Kitty parse slice exceeded 2.0 ms contract limit")
        #endif
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertNotNil(frame.images.visiblePlacements.first { $0.kittyImageID == 500 })
    }
}
