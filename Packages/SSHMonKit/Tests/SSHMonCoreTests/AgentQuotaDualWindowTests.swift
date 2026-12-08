import Foundation
import XCTest
@testable import SSHMonCore

final class AgentQuotaDualWindowTests: XCTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!

    private func utcDate(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int = 0) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        return cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    func testQuotaWindowClampingValidationAndCountdownFormatting() throws {
        XCTAssertNil(AgentQuotaWindow(windowMinutes: 0, remainingFraction: 0.5))
        XCTAssertNil(AgentQuotaWindow(windowMinutes: -60, remainingFraction: 0.5))
        XCTAssertNil(AgentQuotaWindow(windowMinutes: 300, remainingFraction: .nan))
        XCTAssertNil(AgentQuotaWindow(windowMinutes: 300, remainingFraction: .infinity))
        XCTAssertNil(AgentQuotaWindow(windowMinutes: 300, remainingFraction: -.infinity))
        XCTAssertNil(AgentQuotaWindow.fromUsedPercent(.nan, windowMinutes: 300))
        XCTAssertNil(AgentQuotaWindow.fromUsedPercent(.infinity, windowMinutes: 300))
        XCTAssertNil(AgentQuotaWindow.fromRemainingPercent(-.infinity, windowMinutes: 300))

        let fiveH = try XCTUnwrap(AgentQuotaWindow.fromUsedPercent(38, windowMinutes: 300, resetAtUnixMs: -5))
        XCTAssertEqual(fiveH.remainingFraction, 0.62, accuracy: 0.0001)
        XCTAssertEqual(fiveH.remainingPercent, 62)
        XCTAssertEqual(fiveH.usedPercent, 38)
        XCTAssertFalse(fiveH.isExhausted)
        XCTAssertNil(fiveH.resetAtUnixMs)

        let overUsed = try XCTUnwrap(AgentQuotaWindow.fromUsedPercent(150, windowMinutes: 300))
        XCTAssertEqual(overUsed.remainingFraction, 0.0)
        XCTAssertEqual(overUsed.remainingPercent, 0)
        XCTAssertEqual(overUsed.usedPercent, 100)
        XCTAssertTrue(overUsed.isExhausted)

        let underUsed = try XCTUnwrap(AgentQuotaWindow.fromUsedPercent(-12, windowMinutes: 10_080))
        XCTAssertEqual(underUsed.remainingFraction, 1.0)
        XCTAssertEqual(underUsed.remainingPercent, 100)
        XCTAssertEqual(underUsed.usedPercent, 0)

        let nowMs: Int64 = 1_700_000_000_000
        XCTAssertEqual(
            AgentQuotaWindow(windowMinutes: 300, remainingFraction: 0.5, resetAtUnixMs: nowMs + (2 * 3600 + 14 * 60) * 1000)?
                .formattedResetCountdown(nowUnixMs: nowMs),
            "2h14m"
        )
        XCTAssertEqual(
            AgentQuotaWindow(windowMinutes: 300, remainingFraction: 0.5, resetAtUnixMs: nowMs + 42 * 60 * 1000)?
                .formattedResetCountdown(nowUnixMs: nowMs),
            "42m"
        )
        XCTAssertEqual(
            AgentQuotaWindow(windowMinutes: 10_080, remainingFraction: 0.5, resetAtUnixMs: nowMs + (3 * 86_400 + 4 * 3600) * 1000)?
                .formattedResetCountdown(nowUnixMs: nowMs),
            "3d4h"
        )
        XCTAssertEqual(
            AgentQuotaWindow(windowMinutes: 300, remainingFraction: 0.0, resetAtUnixMs: nowMs - 1000)?
                .formattedResetCountdown(nowUnixMs: nowMs),
            "now"
        )
        // Overflow-safe countdown with extreme negative nowUnixMs.
        XCTAssertNil(
            AgentQuotaWindow(windowMinutes: 300, remainingFraction: 0.5, resetAtUnixMs: Int64.max)?
                .formattedResetCountdown(nowUnixMs: Int64.min)
        )
    }

    func testSnapshotDualWindowHelpersWireParityAndBackwardCompatDecoding() throws {
        // Legacy JSON missing new optional keys decodes seamlessly.
        let legacyJSON = Data(#"{"agentKind":"claude","modelName":"sonnet","updatedAtUnixMs":5000}"#.utf8)
        let legacy = try JSONDecoder().decode(AgentQuotaSnapshot.self, from: legacyJSON)
        XCTAssertNil(legacy.fiveHour)
        XCTAssertNil(legacy.weekly)
        XCTAssertEqual(legacy.source, .unknown)
        XCTAssertNil(legacy.nodeID)
        XCTAssertFalse(legacy.hasRateLimitWindows)
        XCTAssertFalse(legacy.isAnyWindowExhausted)
        XCTAssertNil(legacy.exhaustedReason)
        XCTAssertNil(legacy.compactDualWindowBadgeText)

        // Unknown future AgentQuotaSource degrades cleanly to .unknown.
        let futureSource = Data(#"{"agentKind":"codex","source":"future_v9","nodeId":"gpu-1","updatedAtUnixMs":5000}"#.utf8)
        let decodedFuture = try JSONDecoder().decode(AgentQuotaSnapshot.self, from: futureSource)
        XCTAssertEqual(decodedFuture.source, .unknown)
        XCTAssertEqual(decodedFuture.nodeID, "gpu-1")

        // Out-of-range window fraction clamped on decode; windowMinutes <= 0 rejected.
        let badWindow = Data(#"{"agentKind":"codex","updatedAtUnixMs":1,"fiveHour":{"windowMinutes":0,"remainingFraction":0.5}}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(AgentQuotaSnapshot.self, from: badWindow))

        let fiveH = try XCTUnwrap(AgentQuotaWindow.fromUsedPercent(38, windowMinutes: 300, resetAtUnixMs: 10_000))
        let weekly = try XCTUnwrap(AgentQuotaWindow.fromUsedPercent(22, windowMinutes: 10_080, resetAtUnixMs: 50_000))
        let snap = AgentQuotaSnapshot(
            agentKind: .claude,
            modelName: "Claude Opus 4.6",
            updatedAtUnixMs: 1_000_000,
            fiveHour: fiveH,
            weekly: weekly,
            source: .officialHook,
            nodeID: "  local  "
        )
        XCTAssertTrue(snap.hasRateLimitWindows)
        XCTAssertFalse(snap.isAnyWindowExhausted)
        XCTAssertNil(snap.exhaustedReason)
        XCTAssertEqual(snap.lowestWindowRemainingPercent, 62)
        XCTAssertEqual(snap.compactDualWindowBadgeText, "5h 62% · 周 78%")
        XCTAssertEqual(snap.compactDualWindowBadgeText(weeklyLabel: "7d"), "5h 62% · 7d 78%")
        XCTAssertEqual(snap.nodeID, "local")
        XCTAssertFalse(snap.isStale(nowUnixMs: 1_000_000 + 29 * 60 * 1000))
        XCTAssertTrue(snap.isStale(nowUnixMs: 1_000_000 + 31 * 60 * 1000))

        // Verify JSON encodes nodeId (matching Go tag `json:"nodeId,omitempty"`).
        let encoded = try JSONEncoder().encode(snap)
        let jsonStr = String(decoding: encoded, as: UTF8.self)
        XCTAssertTrue(jsonStr.contains(#""nodeId":"local""#))
        XCTAssertTrue(jsonStr.contains(#""source":"official_hook""#))
        let roundTrip = try JSONDecoder().decode(AgentQuotaSnapshot.self, from: encoded)
        XCTAssertEqual(roundTrip, snap)
    }

    func testClaudeUsageMultiLineAndModelSublimitExclusion() throws {
        let now = utcDate(2026, 12, 8, 12, 0)
        let raw = "\u{1B}[1m│ Current session\u{1B}[0m\r\n"
            + "│ \u{1B}[32m████████░░░░░░\u{1B}[0m 38% used\r\n"
            + "│ Resets 4:00pm (UTC)\r\n\r\n"
            + "│ Current week (all models)\r\n"
            + "│ ████░░░░░░░░░░ 22% used\r\n"
            + "│ Resets Thu 9am (UTC)\r\n\r\n"
            + "│ Current week (Sonnet only)\r\n"
            + "│ ██████████████ 95% used\r\n"

        let snap = try XCTUnwrap(AgentQuotaTextParser.parse(agentKind: .claude, text: raw, now: now, timeZone: utc))
        XCTAssertEqual(snap.source, .terminalUsage)
        XCTAssertEqual(snap.fiveHour?.remainingPercent, 62)
        XCTAssertEqual(snap.fiveHour?.resetAtUnixMs, Int64(utcDate(2026, 12, 8, 16, 0).timeIntervalSince1970 * 1000))
        XCTAssertEqual(snap.weekly?.remainingPercent, 78)
        XCTAssertEqual(snap.weekly?.resetAtUnixMs, Int64(utcDate(2026, 12, 10, 9, 0).timeIntervalSince1970 * 1000))
        XCTAssertEqual(snap.compactDualWindowBadgeText, "5h 62% · 周 78%")
    }

    func testClaudeRateLimitBannersTimezonesAndNonDestructiveMerge() throws {
        let now = utcDate(2026, 12, 8, 12, 0)
        let prev = AgentQuotaSnapshot(
            agentKind: .claude,
            modelName: "Claude Sonnet 4.6",
            updatedAtUnixMs: Int64(now.timeIntervalSince1970 * 1000) - 60_000,
            fiveHour: AgentQuotaWindow.fromRemainingPercent(40, windowMinutes: 300),
            weekly: AgentQuotaWindow.fromRemainingPercent(78, windowMinutes: 10_080),
            source: .terminalUsage,
            nodeID: "local"
        )

        let shBanner = "5-hour limit reached ∙ resets 4pm (Asia/Shanghai)"
        let bannerSnap = try XCTUnwrap(AgentQuotaTextParser.parse(agentKind: .claude, text: shBanner, now: now, timeZone: utc))
        XCTAssertEqual(bannerSnap.source, .terminalRateLimit)
        XCTAssertEqual(bannerSnap.fiveHour?.remainingFraction, 0.0)
        XCTAssertNil(bannerSnap.weekly)
        XCTAssertEqual(bannerSnap.exhaustedReason, "five_hour_limit")
        if let shTZ = TimeZone(identifier: "Asia/Shanghai") {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = shTZ
            let want = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 16, minute: 0)))
            XCTAssertEqual(bannerSnap.fiveHour?.resetAtUnixMs, Int64(want.timeIntervalSince1970 * 1000))
        }

        let merged = bannerSnap.merging(into: prev)
        XCTAssertEqual(merged.modelName, "Claude Sonnet 4.6")
        XCTAssertEqual(merged.fiveHour?.remainingPercent, 0)
        XCTAssertEqual(merged.weekly?.remainingPercent, 78)
        XCTAssertTrue(merged.isAnyWindowExhausted)
        XCTAssertEqual(merged.earliestExhaustedResetAtUnixMs, bannerSnap.fiveHour?.resetAtUnixMs)
        XCTAssertEqual(merged.nodeID, "local")

        let hitLimit = try XCTUnwrap(AgentQuotaTextParser.parse(
            agentKind: .claude,
            text: "You've hit your limit · resets 2:30pm",
            now: now,
            timeZone: utc
        ))
        XCTAssertEqual(hitLimit.fiveHour?.isExhausted, true)
        XCTAssertEqual(hitLimit.fiveHour?.resetAtUnixMs, Int64(utcDate(2026, 12, 8, 14, 30).timeIntervalSince1970 * 1000))

        let weeklyHit = try XCTUnwrap(AgentQuotaTextParser.parse(
            agentKind: .claude,
            text: "Weekly limit reached · resets in 3d 4h",
            now: now,
            timeZone: utc
        ))
        XCTAssertNil(weeklyHit.fiveHour)
        XCTAssertEqual(weeklyHit.weekly?.isExhausted, true)
        XCTAssertEqual(weeklyHit.exhaustedReason, "weekly_limit")
        XCTAssertEqual(
            weeklyHit.weekly?.resetAtUnixMs,
            Int64(now.timeIntervalSince1970 * 1000) + (3 * 86_400 + 4 * 3600) * 1000
        )
    }

    func testCodexStatusInlineSectionsGemini429AndNoiseRejection() throws {
        let now = utcDate(2026, 12, 8, 12, 0)
        let codex = """
        5h limit: [████████████░░░░] 62% left (resets 14:20)
        Weekly limit: [██████████████░░] 78% left (resets Dec 12)
        """
        let snap = try XCTUnwrap(AgentQuotaTextParser.parse(agentKind: .codex, text: codex, now: now, timeZone: utc))
        XCTAssertEqual(snap.fiveHour?.remainingPercent, 62)
        XCTAssertEqual(snap.fiveHour?.resetAtUnixMs, Int64(utcDate(2026, 12, 8, 14, 20).timeIntervalSince1970 * 1000))
        XCTAssertEqual(snap.weekly?.remainingPercent, 78)
        XCTAssertEqual(snap.weekly?.resetAtUnixMs, Int64(utcDate(2026, 12, 12, 0, 0).timeIntervalSince1970 * 1000))

        let inline = try XCTUnwrap(AgentQuotaTextParser.parse(
            agentKind: .claude,
            text: "5h: 62% left · 7d: 78% left",
            now: now,
            timeZone: utc
        ))
        XCTAssertEqual(inline.fiveHour?.remainingPercent, 62)
        XCTAssertEqual(inline.weekly?.remainingPercent, 78)

        let codexRetry = try XCTUnwrap(AgentQuotaTextParser.parse(
            agentKind: .codex,
            text: "You've hit your usage limit. Try again in 42 minutes.",
            now: now,
            timeZone: utc
        ))
        XCTAssertEqual(codexRetry.fiveHour?.isExhausted, true)
        XCTAssertEqual(codexRetry.fiveHour?.resetAtUnixMs, Int64(now.timeIntervalSince1970 * 1000) + 42 * 60 * 1000)

        let gemini = try XCTUnwrap(AgentQuotaTextParser.parse(
            agentKind: .gemini,
            text: "HTTP 429: quota exceeded; retry after 90s",
            now: now,
            timeZone: utc
        ))
        XCTAssertEqual(gemini.source, .terminalRateLimit)
        XCTAssertNil(gemini.fiveHour)
        XCTAssertNil(gemini.weekly)
        XCTAssertNil(gemini.remainingFraction)
        XCTAssertEqual(gemini.exhaustedReason, "rate_limit")
        XCTAssertEqual(gemini.earliestExhaustedResetAtUnixMs, Int64(now.timeIntervalSince1970 * 1000) + 90_000)

        // Normal build text & invalid >100% never produce bogus snapshots.
        XCTAssertNil(AgentQuotaTextParser.parse(
            agentKind: .claude,
            text: "Build OK: 100% passed. Please try again in 5 minutes if flaky.",
            now: now,
            timeZone: utc
        ))
        XCTAssertNil(AgentQuotaTextParser.parse(
            agentKind: .claude,
            text: "Current session: 999% used",
            now: now,
            timeZone: utc
        ))
    }

    func testUnicodeSafetyAndLinearPerformanceOnHugeAdversarialInput() {
        let now = utcDate(2026, 12, 8, 12, 0)
        // Turkish dotted capital I (U+0130) expands byte length under Unicode lowercasing; must never crash.
        let unicodeText = "İstanbul \u{0130}\u{0130}\u{0130} 5-hour limit reached · resets in 2h 14m"
        let uSnap = AgentQuotaTextParser.parse(agentKind: .claude, text: unicodeText, now: now, timeZone: utc)
        XCTAssertEqual(uSnap?.fiveHour?.isExhausted, true)
        XCTAssertEqual(uSnap?.fiveHour?.resetAtUnixMs, Int64(now.timeIntervalSince1970 * 1000) + (2 * 3600 + 14 * 60) * 1000)

        // OSC & CSI stripping + >64 KiB adversarial payload with trailing valid line.
        let noise = String(repeating: "\u{1B}]0;title\u{07}\u{1B}[31mresets in ((((( 99999999999999999999d ", count: 2048)
        let input = noise + "\n5h limit: 62% left (resets in 1h 5m)\n"
        let clock = ContinuousClock()
        let start = clock.now
        let snap = AgentQuotaTextParser.parse(agentKind: .codex, text: input, now: now, timeZone: utc)
        let elapsed = start.duration(to: clock.now)
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        XCTAssertEqual(snap?.fiveHour?.remainingPercent, 62)
        XCTAssertLessThan(ms, 200.0, "Parser took \(ms)ms on >64 KiB adversarial input")
    }
}
