import Foundation
import Darwin
import XCTest
import os
#if canImport(Metal)
import Metal
#endif
@testable import SwiftTerm

struct BenchmarkLatencyStats: Sendable {
    let label: String
    let issued: Int
    let count: Int
    let timedOut: Int
    let dropped: Int
    let p50Ms: Double
    let p95Ms: Double
    let p99Ms: Double
    let maxMs: Double
    let budgetMs: Double
    let overBudgetCount: Int

    init(
        label: String,
        samplesNs: [UInt64],
        budgetMs: Double,
        issued: Int? = nil,
        timedOut: Int = 0,
        dropped: Int = 0
    ) {
        self.label = label
        self.count = samplesNs.count
        self.issued = issued ?? (samplesNs.count + timedOut)
        self.timedOut = timedOut
        self.dropped = dropped
        self.budgetMs = budgetMs
        if samplesNs.isEmpty {
            self.p50Ms = 0; self.p95Ms = 0; self.p99Ms = 0; self.maxMs = 0; self.overBudgetCount = 0
        } else {
            let sorted = samplesNs.sorted()
            func pct(_ p: Double) -> Double {
                let idx = min(sorted.count - 1, max(0, Int(ceil(p * Double(sorted.count))) - 1))
                return Double(sorted[idx]) / 1_000_000.0
            }
            self.p50Ms = pct(0.50)
            self.p95Ms = pct(0.95)
            self.p99Ms = pct(0.99)
            self.maxMs = Double(sorted.last ?? 0) / 1_000_000.0
            let budgetNs = UInt64((budgetMs * 1_000_000.0).rounded())
            self.overBudgetCount = sorted.filter { $0 > budgetNs }.count
        }
    }

    func formattedLine(category: String = "normal") -> String {
        String(
            format: "P2-04-BENCH [%@][%@] issued=%d ok=%d timeout=%d dropped=%d p50=%.4fms p95=%.4fms p99=%.4fms max=%.4fms budget=%.2fms over=%d",
            category, label, issued, count, timedOut, dropped, p50Ms, p95Ms, p99Ms, maxMs, budgetMs, overBudgetCount
        )
    }
}

final class TerminalRenderIntegrationLockBenchmarks: XCTestCase {
    func requireBenchmarkOptIn() throws {
        let env = ProcessInfo.processInfo.environment
        let enabled = env["AIRTTY_P203_BENCH"] == "1" || env["AIRTTY_P204_BENCH"] == "1"
        try XCTSkipUnless(enabled, "Opt-in release benchmark (set AIRTTY_P203_BENCH=1 or AIRTTY_P204_BENCH=1)")
    }

    static func measureCopy(
        source: TerminalRenderSource,
        frame: inout TerminalRenderFrame
    ) -> (changed: Bool, waitNs: UInt64, holdNs: UInt64, offLockNs: UInt64, totalNs: UInt64) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        var tLock = t0
        var tUnlock = t0
        let changed = source.copyFrame(
            into: &frame,
            onLock: { tLock = DispatchTime.now().uptimeNanoseconds },
            onUnlock: { tUnlock = DispatchTime.now().uptimeNanoseconds }
        )
        let tEnd = DispatchTime.now().uptimeNanoseconds
        return (
            changed,
            tLock >= t0 ? tLock - t0 : 0,
            tUnlock >= tLock ? tUnlock - tLock : 0,
            tEnd >= tUnlock ? tEnd - tUnlock : 0,
            tEnd >= t0 ? tEnd - t0 : 0
        )
    }

    static func currentMallocStats() -> (blocksInUse: UInt32, sizeInUse: Int) {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return (stats.blocks_in_use, stats.size_in_use)
    }

    func makeKittyRGBPayload(id: UInt32, width: Int, height: Int, rgb: (UInt8, UInt8, UInt8)) -> String {
        var raw = Data(capacity: width * height * 3)
        for _ in 0..<(width * height) { raw.append(contentsOf: [rgb.0, rgb.1, rgb.2]) }
        let b64 = raw.base64EncodedString()
        return "\u{1b}_Ga=T,f=24,s=\(width),v=\(height),i=\(id),p=1,c=2,r=1,q=2;\(b64)\u{1b}\\"
    }

    /// Asserts contract hard lock budget: absolute max <= 0.5 ms AND over-budget count == 0 (never P95 alone).
    func assertHardLockBudget(_ stats: BenchmarkLatencyStats, context: String) {
        XCTAssertEqual(stats.overBudgetCount, 0, "\(context): over-budget count must be 0 (max=\(stats.maxMs)ms)")
        XCTAssertLessThanOrEqual(stats.maxMs, 0.5, "\(context): absolute max lock hold must be <= 0.5 ms")
    }

    @MainActor
    func testLockAndFrameCorporaAllSeven() async throws {
        try requireBenchmarkOptIn()
        #if canImport(Metal)
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try TerminalMetalRenderer(device: device)
        let backend = ObservingMetalGPUBackend(renderer: renderer)
        #endif

        // (1) C1: Large viewport 160x50 full cold copy + shape + pure CPU prepare/encode (EXCLUDING GPU wait/readback!)
        do {
            let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 160, rows: 50, scrollback: 2_000))
            defer { driver.close() }
            var body = ""
            for row in 0..<50 {
                body += "\u{1b}[38;5;\((row % 200) + 16)m" + String(format: "Row %02d ", row)
                body += String(repeating: "AbCdEf0123", count: 15) + "\r\n"
            }
            await driver.feedAsync(body)
            let rowModel = TerminalRowModel()
            let pres = TerminalRenderFixtureBuilder.makePresentation(cols: 160, rows: 50, scale: 2.0)

            // Prime one-time Metal pipeline/allocator pages outside measurement.
            var warmupFrame = TerminalRenderFrame()
            _ = Self.measureCopy(source: driver.source, frame: &warmupFrame)

            var waits: [UInt64] = [], holds: [UInt64] = [], offLocks: [UInt64] = []
            var shapes: [UInt64] = [], prepares: [UInt64] = [], cpuEncodes: [UInt64] = []

            for i in 0..<50 {
                var coldFrame = TerminalRenderFrame()
                let m = Self.measureCopy(source: driver.source, frame: &coldFrame)
                waits.append(m.waitNs); holds.append(m.holdNs); offLocks.append(m.offLockNs)

                rowModel.invalidateAll()
                let s0 = DispatchTime.now().uptimeNanoseconds
                let scene = rowModel.buildScene(
                    frame: coldFrame, presentation: pres, sessionID: driver.source.sourceID,
                    bindingGeneration: 1, sceneRevision: UInt64(i + 1)
                )
                shapes.append(DispatchTime.now().uptimeNanoseconds - s0)

                #if canImport(Metal)
                let p0 = DispatchTime.now().uptimeNanoseconds
                let prepResult = backend.prepareResources(for: scene)
                prepares.append(DispatchTime.now().uptimeNanoseconds - p0)
                if case .ready = prepResult {
                    let completedBefore = backend.completedEvents.count
                    let token = TerminalSubmissionToken(
                        sessionID: driver.source.sourceID, surfaceGeneration: 1,
                        deviceGeneration: backend.deviceGeneration, bindingGeneration: 1,
                        sceneRevision: UInt64(i + 1), submissionID: UInt64(i + 1)
                    )
                    let target = TerminalGPURenderTarget.headless(drawableID: UInt64(i + 1), size: pres.transform.drawableSize)
                    let e0 = DispatchTime.now().uptimeNanoseconds
                    let outcome = backend.submit(
                        surfaceID: 1, scene: scene, cursorBlinkOn: true, token: token,
                        correlation: TerminalPresentationCorrelation(submissionID: token.submissionID, sourceID: token.sessionID, sceneRevision: token.sceneRevision, isEffectiveContentChange: true),
                        target: target, onComplete: { _ in }, onPresented: { _ in }, onNonScreenComplete: { _ in }
                    )
                    let cpuEncodeNs = DispatchTime.now().uptimeNanoseconds - e0
                    if case .submitted = outcome {
                        cpuEncodes.append(cpuEncodeNs)
                        // Await async GPU completion OUTSIDE CPU encode timing so in-flight slots drain cleanly.
                        _ = await backend.asyncSignal.wait(timeout: 5.0) { backend.completedEvents.count > completedBefore }
                    }
                }
                #endif
            }
            let holdStats = BenchmarkLatencyStats(label: "c1_160x50_cold_copy_hold", samplesNs: holds, budgetMs: 0.5)
            print(BenchmarkLatencyStats(label: "c1_160x50_cold_copy_wait", samplesNs: waits, budgetMs: 0.5).formattedLine())
            print(holdStats.formattedLine())
            print(BenchmarkLatencyStats(label: "c1_160x50_cold_offlock", samplesNs: offLocks, budgetMs: 2.0).formattedLine())
            print(BenchmarkLatencyStats(label: "c1_160x50_cold_shape", samplesNs: shapes, budgetMs: 4.0).formattedLine())
            print(BenchmarkLatencyStats(label: "c1_160x50_cold_prepare", samplesNs: prepares, budgetMs: 4.0).formattedLine())
            print(BenchmarkLatencyStats(label: "c1_160x50_cold_cpu_encode", samplesNs: cpuEncodes, budgetMs: 4.0).formattedLine())
            assertHardLockBudget(holdStats, context: "C1 160x50 full cold copy")
        }

        // (2a) C2: 120x40 repeated combining graphemes + OSC 8 hyperlinks
        do {
            let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 120, rows: 40, scrollback: 2_000))
            defer { driver.close() }
            var body = ""
            for row in 0..<40 {
                let link = "\u{1b}]8;;https://airtty.local/row/\(row)\u{07}e\u{0301}👩🏽‍💻👨‍👩‍👧‍👦中文\u{1b}]8;;\u{07}"
                body += String(repeating: link + " ", count: 6) + "\r\n"
            }
            await driver.feedAsync(body)
            let rowModel = TerminalRowModel()
            let pres = TerminalRenderFixtureBuilder.makePresentation(cols: 120, rows: 40, scale: 2.0)

            var waits: [UInt64] = [], holds: [UInt64] = [], offLocks: [UInt64] = [], shapes: [UInt64] = []
            for i in 0..<50 {
                var coldFrame = TerminalRenderFrame()
                let m = Self.measureCopy(source: driver.source, frame: &coldFrame)
                waits.append(m.waitNs); holds.append(m.holdNs); offLocks.append(m.offLockNs)
                rowModel.invalidateAll()
                let s0 = DispatchTime.now().uptimeNanoseconds
                _ = rowModel.buildScene(
                    frame: coldFrame, presentation: pres, sessionID: driver.source.sourceID,
                    bindingGeneration: 1, sceneRevision: UInt64(i + 1)
                )
                shapes.append(DispatchTime.now().uptimeNanoseconds - s0)
            }
            let holdStats = BenchmarkLatencyStats(label: "c2_combining_osc8_hold", samplesNs: holds, budgetMs: 0.5)
            print(BenchmarkLatencyStats(label: "c2_combining_osc8_wait", samplesNs: waits, budgetMs: 0.5).formattedLine())
            print(holdStats.formattedLine())
            print(BenchmarkLatencyStats(label: "c2_combining_osc8_offlock", samplesNs: offLocks, budgetMs: 2.0).formattedLine())
            print(BenchmarkLatencyStats(label: "c2_combining_osc8_shape", samplesNs: shapes, budgetMs: 8.0).formattedLine())
            assertHardLockBudget(holdStats, context: "C2 combining + OSC 8")
        }

        // (2b) S8: High-cardinality REVERSE corpus (unique combining cluster per cell + unique OSC 8 URL per cell)
        do {
            let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 120, rows: 40, scrollback: 2_000))
            defer { driver.close() }
            let bases = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
            let marks: [UInt32] = Array(0x0300...0x036F)
            var body = ""
            for row in 0..<40 {
                for seg in 0..<24 {
                    let idx = row * 24 + seg
                    let base = bases[idx % bases.count]
                    let m1 = UnicodeScalar(marks[idx % marks.count])!
                    let m2 = UnicodeScalar(marks[(idx / marks.count + row + 7) % marks.count])!
                    let cluster = "\(base)\(m1)\(m2)"
                    let url = "https://hc.airtty.local/r\(row)/s\(seg)/u\(idx)"
                    body += "\u{1b}]8;;\(url)\u{07}\(cluster)x\(seg % 10)\u{1b}]8;;\u{07} "
                }
                body += "\r\n"
            }
            await driver.feedAsync(body)
            let rowModel = TerminalRowModel()
            let pres = TerminalRenderFixtureBuilder.makePresentation(cols: 120, rows: 40, scale: 2.0)

            // Prime one-time allocator pages outside measurement (matching C1).
            var warmupFrame = TerminalRenderFrame()
            _ = Self.measureCopy(source: driver.source, frame: &warmupFrame)

            var waits: [UInt64] = [], holds: [UInt64] = [], offLocks: [UInt64] = [], totals: [UInt64] = []
            var shapes: [UInt64] = []

            // Pass 1: Pure lock & shape timing (ZERO malloc_zone_statistics / task_vm_info inside t0..tEnd!).
            for i in 0..<40 {
                var coldFrame = TerminalRenderFrame()
                let t0 = DispatchTime.now().uptimeNanoseconds
                var tLock = t0, tUnlock = t0
                _ = driver.source.copyFrame(
                    into: &coldFrame,
                    onLock: { tLock = DispatchTime.now().uptimeNanoseconds },
                    onUnlock: { tUnlock = DispatchTime.now().uptimeNanoseconds }
                )
                let tEnd = DispatchTime.now().uptimeNanoseconds

                waits.append(tLock >= t0 ? tLock - t0 : 0)
                holds.append(tUnlock >= tLock ? tUnlock - tLock : 0)
                offLocks.append(tEnd >= tUnlock ? tEnd - tUnlock : 0)
                totals.append(tEnd >= t0 ? tEnd - t0 : 0)

                rowModel.invalidateAll()
                let s0 = DispatchTime.now().uptimeNanoseconds
                _ = rowModel.buildScene(
                    frame: coldFrame, presentation: pres, sessionID: driver.source.sourceID,
                    bindingGeneration: 1, sceneRevision: UInt64(i + 1)
                )
                shapes.append(DispatchTime.now().uptimeNanoseconds - s0)
            }

            // Pass 2: Separate allocation & peak temporary memory audit (does not taint lock timing!).
            var maxInLockAllocBytes: Int = 0
            var maxInLockAllocBlocks: Int = 0
            var peakTempMemoryBytes: Int = 0
            for _ in 0..<10 {
                var auditFrame = TerminalRenderFrame()
                var mLockBefore = Self.currentMallocStats()
                var mLockAfter = mLockBefore
                let fpBefore = RealTerminalParserDriver.currentPhysicalFootprintBytes()
                _ = driver.source.copyFrame(
                    into: &auditFrame,
                    onLock: { mLockBefore = Self.currentMallocStats() },
                    onUnlock: { mLockAfter = Self.currentMallocStats() }
                )
                let mEnd = Self.currentMallocStats()
                let fpAfter = RealTerminalParserDriver.currentPhysicalFootprintBytes()

                let inLockBytes = max(0, mLockAfter.sizeInUse - mLockBefore.sizeInUse)
                let inLockBlocks = max(0, Int(mLockAfter.blocksInUse) - Int(mLockBefore.blocksInUse))
                let heapDelta = max(0, mEnd.sizeInUse - mLockBefore.sizeInUse)
                let fpDelta = fpAfter > fpBefore ? Int(fpAfter - fpBefore) : 0
                maxInLockAllocBytes = max(maxInLockAllocBytes, inLockBytes)
                maxInLockAllocBlocks = max(maxInLockAllocBlocks, inLockBlocks)
                peakTempMemoryBytes = max(peakTempMemoryBytes, max(heapDelta, fpDelta))
            }
            let holdStats = BenchmarkLatencyStats(label: "s8_high_card_reverse_hold", samplesNs: holds, budgetMs: 0.5)
            print(BenchmarkLatencyStats(label: "s8_high_card_reverse_wait", samplesNs: waits, budgetMs: 0.5).formattedLine())
            print(holdStats.formattedLine())
            print(BenchmarkLatencyStats(label: "s8_high_card_reverse_offlock", samplesNs: offLocks, budgetMs: 4.0).formattedLine())
            print(BenchmarkLatencyStats(label: "s8_high_card_reverse_total", samplesNs: totals, budgetMs: 4.5).formattedLine())
            print(BenchmarkLatencyStats(label: "s8_high_card_reverse_shape", samplesNs: shapes, budgetMs: 12.0).formattedLine())
            print("P2-04-S8-MEM max_in_lock_alloc_bytes=\(maxInLockAllocBytes) max_in_lock_alloc_blocks=\(maxInLockAllocBlocks) peak_temp_mem_bytes=\(peakTempMemoryBytes)")
            assertHardLockBudget(holdStats, context: "S8 high-cardinality reverse corpus")
        }

        // (3) C3: 120x40 per-frame OSC palette-only churn
        do {
            let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 120, rows: 40, scrollback: 500))
            defer { driver.close() }
            await driver.feedAsync(String(repeating: "\u{1b}[31mPalette Churn Line 0123456789\r\n", count: 40))
            var frame = TerminalRenderFrame()
            _ = Self.measureCopy(source: driver.source, frame: &frame)

            var waits: [UInt64] = [], holds: [UInt64] = [], offLocks: [UInt64] = []
            for i in 0..<80 {
                let hex = String(format: "%02x", (i * 3) & 0xFF)
                await driver.feedAsync("\u{1b}]4;1;rgb:\(hex)/22/88\u{07}\u{1b}]11;rgb:08/\(hex)/12\u{07}")
                let m = Self.measureCopy(source: driver.source, frame: &frame)
                XCTAssertTrue(m.changed)
                waits.append(m.waitNs); holds.append(m.holdNs); offLocks.append(m.offLockNs)
            }
            let holdStats = BenchmarkLatencyStats(label: "c3_palette_churn_hold", samplesNs: holds, budgetMs: 0.5)
            print(BenchmarkLatencyStats(label: "c3_palette_churn_wait", samplesNs: waits, budgetMs: 0.5).formattedLine())
            print(holdStats.formattedLine())
            print(BenchmarkLatencyStats(label: "c3_palette_churn_offlock", samplesNs: offLocks, budgetMs: 0.5).formattedLine())
            assertHardLockBudget(holdStats, context: "C3 palette-only churn")
        }

        // (4) C4: 600 invisible + 200 virtual Kitty + 1 visible image
        do {
            let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 100, rows: 30, scrollback: 5_000))
            defer { driver.close() }
            await driver.setCellMetricsAsync(TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 2.0, baselinePoints: 12))
            let b64 = Data(repeating: 0xAA, count: 2 * 2 * 3).base64EncodedString()
            var setup = ""
            for id in 1...600 { setup += "\u{1b}_Ga=T,f=24,s=2,v=2,i=\(id),p=1,c=1,r=1,q=2;\(b64)\u{1b}\\\r\n" }
            for id in 601...800 { setup += "\u{1b}_Ga=T,U=1,f=24,s=2,v=2,i=\(id),p=1,c=1,r=1,q=2;\(b64)\u{1b}\\" }
            setup += String(repeating: "scroll offscreen\r\n", count: 40)
            setup += "\u{1b}_Ga=T,f=24,s=2,v=2,i=999,p=1,c=2,r=2,q=2;\(b64)\u{1b}\\\r\nVisible anchor\r\n"
            await driver.feedAsync(setup)

            var frame = TerminalRenderFrame()
            var waits: [UInt64] = [], holds: [UInt64] = [], offLocks: [UInt64] = []
            for i in 0..<50 {
                await driver.feedAsync("\u{1b}[1;1HTick \(i)")
                let m = Self.measureCopy(source: driver.source, frame: &frame)
                waits.append(m.waitNs); holds.append(m.holdNs); offLocks.append(m.offLockNs)
            }
            let holdStats = BenchmarkLatencyStats(label: "c4_600invis_200virt_1vis_hold", samplesNs: holds, budgetMs: 0.5)
            print(BenchmarkLatencyStats(label: "c4_600invis_200virt_1vis_wait", samplesNs: waits, budgetMs: 0.5).formattedLine())
            print(holdStats.formattedLine())
            print(BenchmarkLatencyStats(label: "c4_600invis_200virt_1vis_offlock", samplesNs: offLocks, budgetMs: 0.5).formattedLine())
            XCTAssertLessThanOrEqual(frame.images.visiblePlacements.count, 4)
            assertHardLockBudget(holdStats, context: "C4 many invisible images")
        }

        // (5) C5: Repeated same-ID Kitty image replace & delete (100 samples, hard max <= 0.5 ms & over == 0!)
        do {
            let driver = RealTerminalParserDriver(options: TerminalOptions(cols: 80, rows: 24, scrollback: 500))
            defer { driver.close() }
            await driver.setCellMetricsAsync(TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 2.0, baselinePoints: 12))
            let rowModel = TerminalRowModel()
            let pres = TerminalRenderFixtureBuilder.makePresentation(cols: 80, rows: 24, scale: 2.0)

            var frame = TerminalRenderFrame()
            var waits: [UInt64] = [], holds: [UInt64] = [], offLocks: [UInt64] = [], prepares: [UInt64] = []
            for i in 0..<50 {
                let c = UInt8((i * 5) & 0xFF)
                await driver.feedAsync("\u{1b}[1;1H" + makeKittyRGBPayload(id: 77, width: 16, height: 16, rgb: (c, 255 &- c, 64)))
                let m1 = Self.measureCopy(source: driver.source, frame: &frame)
                waits.append(m1.waitNs); holds.append(m1.holdNs); offLocks.append(m1.offLockNs)
                let scene = rowModel.buildScene(
                    frame: frame, presentation: pres, sessionID: driver.source.sourceID,
                    bindingGeneration: 1, sceneRevision: UInt64(i * 2 + 1)
                )
                #if canImport(Metal)
                let p0 = DispatchTime.now().uptimeNanoseconds
                _ = backend.prepareResources(for: scene)
                prepares.append(DispatchTime.now().uptimeNanoseconds - p0)
                #endif
                await driver.feedAsync("\u{1b}_Ga=d,d=i,i=77,q=2;\u{1b}\\")
                let m2 = Self.measureCopy(source: driver.source, frame: &frame)
                waits.append(m2.waitNs); holds.append(m2.holdNs); offLocks.append(m2.offLockNs)
            }
            let holdStats = BenchmarkLatencyStats(label: "c5_same_id_replace_delete_hold", samplesNs: holds, budgetMs: 0.5)
            print(BenchmarkLatencyStats(label: "c5_same_id_replace_delete_wait", samplesNs: waits, budgetMs: 0.5).formattedLine())
            print(holdStats.formattedLine())
            print(BenchmarkLatencyStats(label: "c5_same_id_replace_delete_offlock", samplesNs: offLocks, budgetMs: 1.0).formattedLine())
            print(BenchmarkLatencyStats(label: "c5_same_id_gpu_prepare", samplesNs: prepares, budgetMs: 2.0).formattedLine())
            assertHardLockBudget(holdStats, context: "C5 same-ID replace/delete")
        }

        // (6) C6 & (7) C7: Real 3-pane concurrent submit+present & real large image crop+decode+relayout (zero polling!)
        #if canImport(Metal)
        try await runLockCorpusC6ThreePaneConcurrentSubmitAndPresent(device: device)
        try await runLockCorpusC7LargeImageCropDecodeRelayout(device: device, backend: backend)
        #endif
    }
}
