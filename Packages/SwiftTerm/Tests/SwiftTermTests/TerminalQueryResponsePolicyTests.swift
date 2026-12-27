import Foundation
import XCTest
@testable import SwiftTerm

final class TerminalQueryResponsePolicyTests: XCTestCase {
    private func feed(_ text: String, into guardState: TerminalStateGuard) {
        var slice = Array(text.utf8)[...]
        while !slice.isEmpty {
            let consumed = guardState.feed(slice)
            XCTAssertGreaterThan(consumed, 0)
            slice = slice.dropFirst(consumed)
        }
    }

    private func sendReplies(from guardState: TerminalStateGuard, sequence: String) -> [String] {
        _ = guardState.drainEvents()
        feed(sequence, into: guardState)
        return guardState.drainEvents().compactMap { event -> String? in
            if case .send(let data) = event {
                return String(decoding: data, as: UTF8.self)
            }
            return nil
        }
    }

    // MARK: - Default Fail-Closed Policy & Policy Classification Matrix

    func testTerminalOptionsDefaultsToFailClosedRemoteSafe() {
        XCTAssertEqual(TerminalOptions.default.queryResponsePolicy, .remoteSafe)
        let state = TerminalStateGuard()
        XCTAssertEqual(state.queryResponsePolicy, .remoteSafe)
        XCTAssertTrue(TerminalQueryResponsePolicy.remoteSafe.usesMinimalPrimaryDA)
        XCTAssertFalse(TerminalQueryResponsePolicy.localFull.usesMinimalPrimaryDA)
    }

    func testPolicyMatrixClassifiesEveryQueryKindExplicitly() {
        let remote = TerminalQueryResponsePolicy.remoteSafe
        let remoteWithKitty = TerminalQueryResponsePolicy.remoteSafe(allowKittyKeyboardQuery: true)
        let local = TerminalQueryResponsePolicy.localFull

        let remoteAllowed: Set<TerminalQueryKind> = [.deviceStatus, .primaryDeviceAttributes]
        let remoteSuppressed: Set<TerminalQueryKind> = [
            .modeStatus, .kittyKeyboard, .modifyOtherKeys, .secondaryDeviceAttributes, .terminalVersion,
            .colorPalette, .windowMetrics, .statusString, .rectangularChecksum,
            .extendedDeviceStatus, .kittyGraphics
        ]
        XCTAssertEqual(TerminalQueryKind.allCases.count, 13)
        XCTAssertEqual(remoteAllowed.union(remoteSuppressed), Set(TerminalQueryKind.allCases))
        XCTAssertFalse(remote.allows(.modeStatus), "Generic .modeStatus must be closed on .remoteSafe")
        XCTAssertFalse(remoteWithKitty.allows(.modeStatus))
        XCTAssertEqual(TerminalQueryResponsePolicy.remoteSafeAllowedDECModes, [1, 7, 25, 47, 1004, 2004])
        XCTAssertEqual(TerminalQueryResponsePolicy.remoteSafeAllowedANSIModes, [4, 20])

        for kind in TerminalQueryKind.allCases {
            XCTAssertTrue(local.allows(kind), "localFull must allow \(kind)")
            XCTAssertEqual(remote.allows(kind), remoteAllowed.contains(kind), "remoteSafe mismatch for \(kind)")
            let expectedKitty = remoteAllowed.contains(kind) || kind == .kittyKeyboard
            XCTAssertEqual(remoteWithKitty.allows(kind), expectedKitty, "remoteSafe(kitty) mismatch for \(kind)")
        }
    }

    // MARK: - Remote-Safe Suppression of Every Fingerprinting / Info-Leak Query

    func testRemoteSafeSuppressesAllFingerprintingAndInfoLeakQueries() {
        let state = TerminalStateGuard(options: .init(cols: 80, rows: 24, queryResponsePolicy: .remoteSafe))
        state.setCellMetrics(TerminalCellMetrics(widthPoints: 9, heightPoints: 18, scale: 2, baselinePoints: 4))

        let suppressedQueries: [(name: String, seq: String)] = [
            ("XTVERSION CSI > q", "\u{1b}[>q"),
            ("XTVERSION CSI > 0 q", "\u{1b}[>0q"),
            ("DA2 CSI > c", "\u{1b}[>c"),
            ("DA2 CSI > 0 c", "\u{1b}[>0c"),
            ("DA3 CSI = c", "\u{1b}[=c"),
            ("DA3 CSI = 0 c", "\u{1b}[=0c"),
            ("OSC 4 palette query", "\u{1b}]4;1;?\u{07}"),
            ("OSC 4 multi-index query", "\u{1b}]4;0;?;1;?;15;?\u{1b}\\"),
            ("OSC 10 foreground query", "\u{1b}]10;?\u{07}"),
            ("OSC 11 background query", "\u{1b}]11;?\u{07}"),
            ("OSC 12 cursor color query", "\u{1b}]12;?\u{07}"),
            ("OSC 10 compound fg/bg/cursor query", "\u{1b}]10;?;?;?\u{1b}\\"),
            ("XTWINOPS 11t window state", "\u{1b}[11t"),
            ("XTWINOPS 13t window position", "\u{1b}[13t"),
            ("XTWINOPS 14t text area pixels", "\u{1b}[14t"),
            ("XTWINOPS 14;2t window pixels", "\u{1b}[14;2t"),
            ("XTWINOPS 15t screen pixels", "\u{1b}[15t"),
            ("XTWINOPS 16t cell pixels", "\u{1b}[16t"),
            ("XTWINOPS 18t text area chars", "\u{1b}[18t"),
            ("XTWINOPS 19t screen chars", "\u{1b}[19t"),
            ("XTWINOPS 20t icon label", "\u{1b}[20t"),
            ("XTWINOPS 21t window title", "\u{1b}[21t"),
            ("DECRQSS SGR", "\u{1b}P$qm\u{1b}\\"),
            ("DECRQSS DECSCL", "\u{1b}P$q\"p\u{1b}\\"),
            ("DECRQSS DECSCUSR", "\u{1b}P$q q\u{1b}\\"),
            ("DECRQSS DECSTBM", "\u{1b}P$qr\u{1b}\\"),
            ("DECRQCRA rectangular checksum", "\u{1b}[1;0;1;1;2;2*y"),
            ("DEC private DSR ?15n printer", "\u{1b}[?15n"),
            ("DEC private DSR ?25n UDK", "\u{1b}[?25n"),
            ("DEC private DSR ?26n keyboard", "\u{1b}[?26n"),
            ("DEC private DSR ?55n locator", "\u{1b}[?55n"),
            ("DEC private DSR ?56n locator type", "\u{1b}[?56n"),
            ("DEC private DSR ?62n macro space", "\u{1b}[?62n"),
            ("DEC private DSR ?63n macro checksum", "\u{1b}[?63;1n"),
            ("DEC private DSR ?75n data integrity", "\u{1b}[?75n"),
            ("DEC private DSR ?85n multisession", "\u{1b}[?85n"),
            ("XTQMODKEYS CSI ? 4 m", "\u{1b}[?4m"),
            ("Kitty keyboard query CSI ? u", "\u{1b}[?u"),
            ("Kitty graphics probe a=q", "\u{1b}_Ga=q,i=31,s=1,v=1,f=24;AAAA\u{1b}\\"),
            ("Kitty graphics bad action", "\u{1b}_Ga=z,i=32;\u{1b}\\"),
            ("DECRQM geometry ?3$p", "\u{1b}[?3$p"),
            ("DECRQM mouse ?1000$p", "\u{1b}[?1000$p"),
            ("DECRQM mouse ?1002$p", "\u{1b}[?1002$p"),
            ("DECRQM mouse ?1003$p", "\u{1b}[?1003$p"),
            ("DECRQM mouse ?1006$p", "\u{1b}[?1006$p"),
            ("DECRQM extension ?1016$p", "\u{1b}[?1016$p"),
            ("DECRQM extension ?2026$p", "\u{1b}[?2026$p"),
            ("DECRQM extension ?2027$p", "\u{1b}[?2027$p"),
            ("DECRQM unknown DEC ?9999$p", "\u{1b}[?9999$p"),
            ("DECRQM unknown ANSI 9999$p", "\u{1b}[9999$p"),
            ("DECRQM missing mode CSI ?$p", "\u{1b}[?$p"),
            ("DECRQM missing mode CSI $p", "\u{1b}[$p"),
            ("ENQ answerback 0x05", "\u{05}"),
            ("OSC 17 highlight bg query", "\u{1b}]17;?\u{07}"),
            ("OSC 19 highlight fg query", "\u{1b}]19;?\u{07}"),
            ("OSC 104 reset palette query", "\u{1b}]104;?\u{07}"),
            ("OSC 110 reset fg query", "\u{1b}]110;?\u{07}"),
            ("OSC 111 reset bg query", "\u{1b}]111;?\u{07}"),
            ("XTSMGRAPHICS CSI ? 1;1;0 S", "\u{1b}[?1;1;0S"),
            ("OSC 52 clipboard read c;?", "\u{1b}]52;c;?\u{07}"),
            ("OSC 52 clipboard read empty target", "\u{1b}]52;;?\u{1b}\\"),
            ("OSC 52 clipboard read primary p;?", "\u{1b}]52;p;?\u{07}"),
            ("OSC 52 clipboard read whitespace-padded ?", "\u{1b}]52;c; ? \u{07}")
        ]

        XCTAssertEqual(suppressedQueries.count, 63)
        for entry in suppressedQueries {
            _ = state.drainEvents()
            feed(entry.seq, into: state)
            let events = state.drainEvents()
            let sends = events.compactMap { event -> String? in
                if case .send(let d) = event { return String(decoding: d, as: UTF8.self) }
                return nil
            }
            let copies = events.filter {
                if case .clipboardCopy = $0 { return true }
                return false
            }
            XCTAssertTrue(sends.isEmpty, "\(entry.name) must emit 0 response bytes under remoteSafe, got \(sends)")
            XCTAssertTrue(copies.isEmpty, "\(entry.name) must emit 0 clipboardCopy events")
        }
    }

    // MARK: - Essential Interactive Queries Continue Working Under Remote-Safe

    func testRemoteSafeAllowsEssentialInteractiveQueriesAndMinimalPrimaryDA() {
        let state = TerminalStateGuard(options: .init(cols: 80, rows: 24, enableSixelReported: true, queryResponsePolicy: .remoteSafe))

        // DSR operating status (CSI 5 n)
        XCTAssertEqual(sendReplies(from: state, sequence: "\u{1b}[5n"), ["\u{1b}[0n"])

        // CPR cursor position (CSI 6 n) & DECXCPR (CSI ? 6 n)
        XCTAssertEqual(sendReplies(from: state, sequence: "ABC\u{1b}[6n"), ["\u{1b}[1;4R"])
        XCTAssertEqual(sendReplies(from: state, sequence: "\u{1b}[?6n"), ["\u{1b}[?1;4;1R"])

        // Primary DA1 emits minimal VT220+ANSI-color reply (no Sixel/SwiftTerm vector)
        XCTAssertEqual(sendReplies(from: state, sequence: "\u{1b}[c"), ["\u{1b}[?62;22c"])
        XCTAssertEqual(sendReplies(from: state, sequence: "\u{1b}[0c"), ["\u{1b}[?62;22c"])

        // Allowlisted essential DECRQM mode status (e.g. DEC 2004 bracketed paste, ANSI 4 IRM, ANSI 20 LNM)
        feed("\u{1b}[?2004h", into: state)
        XCTAssertEqual(sendReplies(from: state, sequence: "\u{1b}[?2004$p"), ["\u{1b}[?2004;1$y"])
        XCTAssertEqual(sendReplies(from: state, sequence: "\u{1b}[?25$p"), ["\u{1b}[?25;1$y"])
        XCTAssertEqual(sendReplies(from: state, sequence: "\u{1b}[?1$p"), ["\u{1b}[?1;2$y"])
        XCTAssertEqual(sendReplies(from: state, sequence: "\u{1b}[4$p"), ["\u{1b}[4;2$y"])
        XCTAssertEqual(sendReplies(from: state, sequence: "\u{1b}[20$p"), ["\u{1b}[20;2$y"])
    }

    func testDECRQMRemoteSafeSuppressesGeometryAndExtensionEnumerationAcrossColumnWidths() {
        let remote80 = TerminalStateGuard(options: .init(cols: 80, rows: 24, queryResponsePolicy: .remoteSafe))
        let remote132 = TerminalStateGuard(options: .init(cols: 132, rows: 24, queryResponsePolicy: .remoteSafe))
        let local80 = TerminalStateGuard(options: .init(cols: 80, rows: 24, queryResponsePolicy: .localFull))
        let local132 = TerminalStateGuard(options: .init(cols: 132, rows: 24, queryResponsePolicy: .localFull))

        // Geometry probe (?3 DECCOLM), mouse-protocol modes (?1000/?1002/?1003/?1006),
        // capability extensions (?1016, ?2026, ?2027, ?80, ?1005, ?1015), and unknown/empty modes
        // must all emit 0 bytes identically on 80-col and 132-col remote terminals.
        let blockedProbes = "\u{1b}[?3$p\u{1b}[?1000$p\u{1b}[?1002$p\u{1b}[?1003$p\u{1b}[?1006$p\u{1b}[?1016$p\u{1b}[?2026$p\u{1b}[?2027$p\u{1b}[?80$p\u{1b}[?1005$p\u{1b}[?1015$p\u{1b}[?9999$p\u{1b}[9999$p\u{1b}[?$p\u{1b}[$p"
        XCTAssertEqual(sendReplies(from: remote80, sequence: blockedProbes), [])
        XCTAssertEqual(sendReplies(from: remote132, sequence: blockedProbes), [])

        // Indirect mouse-protocol capability probe (1006 -> 1016/1005/1015 -> ?1006$p) must emit 0 bytes under .remoteSafe.
        feed("\u{1b}[?1006h\u{1b}[?1016h", into: remote80)
        XCTAssertEqual(sendReplies(from: remote80, sequence: "\u{1b}[?1006$p"), [])
        feed("\u{1b}[?1006h\u{1b}[?1005h", into: remote80)
        XCTAssertEqual(sendReplies(from: remote80, sequence: "\u{1b}[?1006$p"), [])
        feed("\u{1b}[?1006h\u{1b}[?1015h", into: remote80)
        XCTAssertEqual(sendReplies(from: remote80, sequence: "\u{1b}[?1006$p"), [])

        // Local-full continues to report exact geometry, extensions, and unknown status 0.
        XCTAssertEqual(sendReplies(from: local80, sequence: "\u{1b}[?3$p"), ["\u{1b}[?3;2$y"])
        XCTAssertEqual(sendReplies(from: local132, sequence: "\u{1b}[?3$p"), ["\u{1b}[?3;1$y"])
        XCTAssertEqual(sendReplies(from: local80, sequence: "\u{1b}[?2026$p\u{1b}[?2027$p\u{1b}[?9999$p"), [
            "\u{1b}[?2026;2$y",
            "\u{1b}[?2027;2$y",
            "\u{1b}[?9999;0$y"
        ])
    }

    func testNoReplyQueriesAndXTSMGraphicsDoNotScrollOrAlterScreenBuffer() {
        let state = TerminalStateGuard(options: .init(cols: 20, rows: 4, queryResponsePolicy: .remoteSafe))
        feed("ROW1\r\nROW2\r\nROW3\r\nROW4", into: state)
        let beforeLines = state.readContent { t in (0..<t.rows).map { t.getActiveLine(row: $0)?.translateToString(trimRight: true) ?? "" } }
        let beforeCursor = state.readContent { ($0.buffer.x, $0.buffer.y) }

        let probes = "\u{05}\u{1b}]17;?\u{07}\u{1b}]19;?\u{07}\u{1b}]104;?\u{07}\u{1b}]110;?\u{07}\u{1b}]111;?\u{07}\u{1b}[?1;1;0S\u{1b}[?2;1;0S"
        XCTAssertEqual(sendReplies(from: state, sequence: probes), [])

        let afterLines = state.readContent { t in (0..<t.rows).map { t.getActiveLine(row: $0)?.translateToString(trimRight: true) ?? "" } }
        let afterCursor = state.readContent { ($0.buffer.x, $0.buffer.y) }
        XCTAssertEqual(afterLines, beforeLines, "XTSMGRAPHICS and no-reply probes must not scroll or alter buffer lines")
        XCTAssertEqual(afterCursor.0, beforeCursor.0)
        XCTAssertEqual(afterCursor.1, beforeCursor.1)

        // Plain CSI 1 S (SU) without '?' intermediate continues scrolling normally.
        feed("\u{1b}[1S", into: state)
        let scrolledLines = state.readContent { t in (0..<t.rows).map { t.getActiveLine(row: $0)?.translateToString(trimRight: true) ?? "" } }
        XCTAssertEqual(scrolledLines, ["ROW2", "ROW3", "ROW4", ""])
    }

    func testRemoteSafeIsolatesImagePlacementCPRFromHostCellPixelMetrics() {
        let metricsList = [
            TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 1.0, baselinePoints: 3),   // 8x16 px
            TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 2.0, baselinePoints: 4),   // 16x32 px
            TerminalCellMetrics(widthPoints: 12, heightPoints: 24, scale: 2.0, baselinePoints: 5)   // 24x48 px
        ]
        let rgba64 = Data(repeating: 0xAA, count: 64 * 64 * 4).base64EncodedString()
        let kittyTop = "\u{1b}[1;1H\u{1b}_Ga=T,f=32,s=64,v=64,i=1,p=1;\(rgba64)\u{1b}\\\u{1b}[6n\u{1b}[?6n"
        let kittyBottom = "\u{1b}[12;1H\u{1b}_Ga=T,f=32,s=64,v=64,i=2,p=1;\(rgba64)\u{1b}\\\u{1b}[6n"
        let sixel = "\u{1b}[1;1H\u{1b}Pq#0;2;100;0;0#0!64~-#0!64~-#0!64~-#0!64~-#0!64~-#0!64~-#0!64~-#0!64~-\u{1b}\\\u{1b}[6n"
        let pngHeader64 = Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x40,
            0x08, 0x06, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        ]).base64EncodedString()
        let iterm = "\u{1b}[1;1H\u{1b}]1337;File=inline=1;width=auto;height=auto:\(pngHeader64)\u{07}\u{1b}[6n"

        var remoteTopReplies: [[String]] = []
        var remoteBottomReplies: [[String]] = []
        var remoteSixelReplies: [[String]] = []
        var remoteITermReplies: [[String]] = []

        for metrics in metricsList {
            let s1 = TerminalStateGuard(options: .init(cols: 40, rows: 12, queryResponsePolicy: .remoteSafe))
            s1.setCellMetrics(metrics)
            remoteTopReplies.append(sendReplies(from: s1, sequence: kittyTop))

            let s2 = TerminalStateGuard(options: .init(cols: 40, rows: 12, queryResponsePolicy: .remoteSafe))
            s2.setCellMetrics(metrics)
            remoteBottomReplies.append(sendReplies(from: s2, sequence: kittyBottom))

            let s3 = TerminalStateGuard(options: .init(cols: 40, rows: 12, queryResponsePolicy: .remoteSafe))
            s3.setCellMetrics(metrics)
            remoteSixelReplies.append(sendReplies(from: s3, sequence: sixel))

            let s4 = TerminalStateGuard(options: .init(cols: 40, rows: 12, queryResponsePolicy: .remoteSafe))
            s4.setCellMetrics(metrics)
            remoteITermReplies.append(sendReplies(from: s4, sequence: iterm))
        }

        // Identical CPR across all host cell pixel sizes (canonical 16x32 virtual cell: 64x64 -> 4 cols x 2 rows -> row 3, col 5).
        XCTAssertEqual(remoteTopReplies[0], ["\u{1b}[3;5R", "\u{1b}[?3;5;1R"])
        XCTAssertEqual(remoteTopReplies[1], remoteTopReplies[0])
        XCTAssertEqual(remoteTopReplies[2], remoteTopReplies[0])
        XCTAssertEqual(remoteBottomReplies[1], remoteBottomReplies[0])
        XCTAssertEqual(remoteBottomReplies[2], remoteBottomReplies[0])
        XCTAssertEqual(remoteSixelReplies[1], remoteSixelReplies[0])
        XCTAssertEqual(remoteSixelReplies[2], remoteSixelReplies[0])
        XCTAssertEqual(remoteITermReplies[0], ["\u{1b}[3;1R"])
        XCTAssertEqual(remoteITermReplies[1], remoteITermReplies[0])
        XCTAssertEqual(remoteITermReplies[2], remoteITermReplies[0])

        // Local-full retains real host pixel cell sizing (8x16 px -> 8x4 cells -> row 5, col 9 vs 16x32 px -> row 3, col 5).
        let localSmall = TerminalStateGuard(options: .init(cols: 40, rows: 12, queryResponsePolicy: .localFull))
        localSmall.setCellMetrics(metricsList[0])
        XCTAssertEqual(sendReplies(from: localSmall, sequence: "\u{1b}[1;1H\u{1b}_Ga=T,f=32,s=64,v=64,i=1,p=1,q=2;\(rgba64)\u{1b}\\\u{1b}[6n"), ["\u{1b}[5;9R"])

        let localRetina = TerminalStateGuard(options: .init(cols: 40, rows: 12, queryResponsePolicy: .localFull))
        localRetina.setCellMetrics(metricsList[1])
        XCTAssertEqual(sendReplies(from: localRetina, sequence: "\u{1b}[1;1H\u{1b}_Ga=T,f=32,s=64,v=64,i=1,p=1,q=2;\(rgba64)\u{1b}\\\u{1b}[6n"), ["\u{1b}[3;5R"])
    }

    func testRemoteSafeIsolatesImageRelayoutAndDeletionFromHostCellPixelMetrics() {
        let small = TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 1.0, baselinePoints: 3)  // 8x16 px
        let large = TerminalCellMetrics(widthPoints: 12, heightPoints: 24, scale: 2.0, baselinePoints: 5) // 24x48 px
        let rgba64 = Data(repeating: 0xAA, count: 64 * 64 * 4).base64EncodedString()
        let placeSeq = "\u{1b}[1;1H\u{1b}_Ga=T,f=32,s=64,v=64,i=1,p=1;\(rgba64)\u{1b}\\"
        // Delete column 6 freeing unreferenced image data (d=X,x=6), home cursor, replay i=1, query CPR.
        let probeAfterRelayout = "\u{1b}_Ga=d,d=X,x=6\u{1b}\\\u{1b}[1;1H\u{1b}_Ga=p,i=1\u{1b}\\\u{1b}[6n"

        // Entry point 1: setCellMetrics relayout after placement must NEVER mutate protocol cols/placementsByKey under .remoteSafe.
        let remoteSetSmall = TerminalStateGuard(options: .init(cols: 40, rows: 12, queryResponsePolicy: .remoteSafe))
        feed(placeSeq, into: remoteSetSmall)
        remoteSetSmall.setCellMetrics(small)
        let replySetSmall = sendReplies(from: remoteSetSmall, sequence: probeAfterRelayout)

        let remoteSetLarge = TerminalStateGuard(options: .init(cols: 40, rows: 12, queryResponsePolicy: .remoteSafe))
        feed(placeSeq, into: remoteSetLarge)
        remoteSetLarge.setCellMetrics(large)
        let replySetLarge = sendReplies(from: remoteSetLarge, sequence: probeAfterRelayout)

        XCTAssertEqual(replySetSmall, ["\u{1b}[3;5R"], "Column-6 delete must not hit 4-col virtual placement under 8x16 host metrics")
        XCTAssertEqual(replySetLarge, replySetSmall)

        // Entry point 2: applyConfiguration relayout (metrics-only AND resize+metrics) preserves identical protocol geometry.
        let remoteCfgSmall = TerminalStateGuard(options: .init(cols: 40, rows: 12, queryResponsePolicy: .remoteSafe))
        feed(placeSeq, into: remoteCfgSmall)
        _ = remoteCfgSmall.applyConfiguration(.init(cols: 40, rows: 12, cellMetrics: small))
        let replyCfgSmall = sendReplies(from: remoteCfgSmall, sequence: probeAfterRelayout)

        let remoteCfgLarge = TerminalStateGuard(options: .init(cols: 40, rows: 12, queryResponsePolicy: .remoteSafe))
        feed(placeSeq, into: remoteCfgLarge)
        _ = remoteCfgLarge.applyConfiguration(.init(cols: 40, rows: 12, cellMetrics: large))
        let replyCfgLarge = sendReplies(from: remoteCfgLarge, sequence: probeAfterRelayout)

        XCTAssertEqual(replyCfgSmall, ["\u{1b}[3;5R"])
        XCTAssertEqual(replyCfgLarge, replyCfgSmall)

        let remoteResizeSmall = TerminalStateGuard(options: .init(cols: 40, rows: 12, queryResponsePolicy: .remoteSafe))
        feed(placeSeq, into: remoteResizeSmall)
        _ = remoteResizeSmall.applyConfiguration(.init(cols: 44, rows: 14, cellMetrics: small))
        let replyResizeSmall = sendReplies(from: remoteResizeSmall, sequence: probeAfterRelayout)

        let remoteResizeLarge = TerminalStateGuard(options: .init(cols: 40, rows: 12, queryResponsePolicy: .remoteSafe))
        feed(placeSeq, into: remoteResizeLarge)
        _ = remoteResizeLarge.applyConfiguration(.init(cols: 44, rows: 14, cellMetrics: large))
        let replyResizeLarge = sendReplies(from: remoteResizeLarge, sequence: probeAfterRelayout)

        XCTAssertEqual(replyResizeSmall, ["\u{1b}[3;5R"])
        XCTAssertEqual(replyResizeLarge, replyResizeSmall)

        // Local-full continues relayouting placements to real host cell metrics (8x16 -> 8 cols -> d=X,x=6 deletes & frees i=1).
        let localSmall = TerminalStateGuard(options: .init(cols: 40, rows: 12, queryResponsePolicy: .localFull))
        feed(placeSeq, into: localSmall)
        localSmall.setCellMetrics(small)
        let localReplies = sendReplies(from: localSmall, sequence: "\u{1b}_Ga=d,d=X,x=6,q=2\u{1b}\\\u{1b}[1;1H\u{1b}_Ga=p,i=1,q=2\u{1b}\\\u{1b}[6n")
        XCTAssertEqual(localReplies, ["\u{1b}[1;1R"])
    }

    func testRemoteSafeExplicitKittyKeyboardOptInGatesOnlyKittyKeyboardQuery() {
        let state = TerminalStateGuard(
            options: .init(cols: 80, rows: 24, queryResponsePolicy: .remoteSafe(allowKittyKeyboardQuery: true))
        )
        feed("\u{1b}[>3u", into: state)
        XCTAssertEqual(sendReplies(from: state, sequence: "\u{1b}[?u"), ["\u{1b}[?3u"])
        // Fingerprinting queries remain suppressed even when Kitty keyboard query is opted in.
        XCTAssertTrue(sendReplies(from: state, sequence: "\u{1b}[>0q\u{1b}[>c\u{1b}]10;?\u{07}\u{1b}[16t").isEmpty)
    }

    // MARK: - Local-Full Policy Replies to Standard Queries While Still Blocking OSC 52 Read

    func testLocalFullRepliesToAllStandardQueriesAndStillBlocksOSC52Read() {
        let state = TerminalStateGuard(options: .init(cols: 80, rows: 24, enableSixelReported: true, queryResponsePolicy: .localFull))
        state.setCellMetrics(TerminalCellMetrics(widthPoints: 9, heightPoints: 18, scale: 2, baselinePoints: 4))

        XCTAssertEqual(sendReplies(from: state, sequence: "\u{1b}[>0q"), ["\u{1b}P>|SwiftTerm(1.0)\u{1b}\\"])
        XCTAssertEqual(sendReplies(from: state, sequence: "\u{1b}[>c"), ["\u{1b}[>65;20;1c"])
        XCTAssertEqual(sendReplies(from: state, sequence: "\u{1b}[c"), ["\u{1b}[?65;4;1;2;6;21;22;17;28c"])
        XCTAssertEqual(sendReplies(from: state, sequence: "\u{1b}[=c"), [], "DA3 remains silent")

        let colorReplies = sendReplies(from: state, sequence: "\u{1b}]4;1;?\u{07}\u{1b}]10;?\u{07}\u{1b}]11;?\u{07}\u{1b}]12;?\u{07}")
        XCTAssertEqual(colorReplies.count, 4)
        XCTAssertTrue(colorReplies[0].contains("4;1;rgb:"))
        XCTAssertTrue(colorReplies[1].contains("10;rgb:"))
        XCTAssertTrue(colorReplies[2].contains("11;rgb:"))
        XCTAssertTrue(colorReplies[3].contains("12;rgb:"))

        let winReplies = sendReplies(from: state, sequence: "\u{1b}[14t\u{1b}[16t\u{1b}[18t\u{1b}[20t\u{1b}[21t")
        XCTAssertEqual(winReplies.count, 5)
        XCTAssertEqual(winReplies[1], "\u{1b}[6;36;18t")
        XCTAssertEqual(winReplies[2], "\u{1b}[8;24;80t")
        XCTAssertEqual(winReplies[3], "\u{1b}]L\u{1b}\\")
        XCTAssertEqual(winReplies[4], "\u{1b}]l\u{1b}\\")

        XCTAssertEqual(sendReplies(from: state, sequence: "\u{1b}P$qm\u{1b}\\"), ["\u{1b}P1$r0m\u{1b}\\"])
        XCTAssertEqual(sendReplies(from: state, sequence: "\u{1b}[1;0;1;1;2;2*y"), ["\u{1b}P1!~0080\u{1b}\\"])
        XCTAssertEqual(sendReplies(from: state, sequence: "\u{1b}[?26n"), ["\u{1b}[?27;1;0;0n"])
        XCTAssertEqual(sendReplies(from: state, sequence: "\u{1b}[?4m"), ["\u{1b}[>4;0m"])
        XCTAssertEqual(sendReplies(from: state, sequence: "\u{1b}[?u"), ["\u{1b}[?0u"])
        let kittyReply = sendReplies(from: state, sequence: "\u{1b}_Ga=q,i=31,s=1,v=1,f=24;AAAA\u{1b}\\")
        XCTAssertEqual(kittyReply, ["\u{1b}_Gi=31;OK\u{1b}\\"])

        // OSC 52 clipboard read queries MUST remain blocked even under `.localFull`!
        _ = state.drainEvents()
        feed("\u{1b}]52;c;?\u{07}\u{1b}]52;;?\u{1b}\\\u{1b}]52;c; ? \u{07}", into: state)
        XCTAssertTrue(state.drainEvents().isEmpty, "OSC 52 read queries must be unconditionally blocked")
    }

    // MARK: - Compound Set+Query Behavior, Runtime Config Update & Checkpoint Isolation

    func testRemoteSafeStillAppliesColorSetsWhileSuppressingInlineQueries() {
        let state = TerminalStateGuard(options: .init(cols: 20, rows: 4, queryResponsePolicy: .remoteSafe))
        let source = TerminalRenderSource(state: state)
        let replies = sendReplies(from: state, sequence: "\u{1b}]4;1;?;2;#112233\u{07}\u{1b}]10;?;#0a0b0c\u{07}")
        XCTAssertTrue(replies.isEmpty)

        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.palette.ansiColor(at: 2), TerminalFrameColor(red8: 0x11, green8: 0x22, blue8: 0x33))
        XCTAssertEqual(frame.palette.background, TerminalFrameColor(red8: 0x0a, green8: 0x0b, blue8: 0x0c))
    }

    func testApplyConfigurationUpdatesQueryResponsePolicyAndNilPreservesExisting() throws {
        let state = TerminalStateGuard(options: .init(cols: 40, rows: 10, queryResponsePolicy: .remoteSafe))
        XCTAssertTrue(sendReplies(from: state, sequence: "\u{1b}[>0q").isEmpty)

        // Updating non-policy fields with queryResponsePolicy == nil preserves `.remoteSafe`.
        let unchangedPolicy = state.applyConfiguration(.init(cols: 40, rows: 10, scrollbackLines: 2_000, queryResponsePolicy: nil))
        XCTAssertTrue(unchangedPolicy.anythingChanged)
        XCTAssertEqual(state.queryResponsePolicy, .remoteSafe)
        XCTAssertTrue(sendReplies(from: state, sequence: "\u{1b}[>0q").isEmpty)

        // Switching explicitly to `.localFull` enables XTVERSION; identical reapply returns anythingChanged == false.
        let toLocal = state.applyConfiguration(.init(cols: 40, rows: 10, queryResponsePolicy: .localFull))
        XCTAssertTrue(toLocal.anythingChanged)
        XCTAssertEqual(state.queryResponsePolicy, .localFull)
        XCTAssertEqual(sendReplies(from: state, sequence: "\u{1b}[>0q"), ["\u{1b}P>|SwiftTerm(1.0)\u{1b}\\"])

        let noop = state.applyConfiguration(.init(cols: 40, rows: 10, queryResponsePolicy: .localFull))
        XCTAssertFalse(noop.anythingChanged)

        // Restoring a checkpoint captured from a `.localFull` terminal into a `.remoteSafe` terminal NEVER weakens policy.
        let archive = try state.serializeState()
        let remoteRestored = TerminalStateGuard(options: .init(cols: 40, rows: 10, queryResponsePolicy: .remoteSafe))
        try remoteRestored.restoreState(archive)
        XCTAssertEqual(remoteRestored.queryResponsePolicy, .remoteSafe)
        XCTAssertTrue(sendReplies(from: remoteRestored, sequence: "\u{1b}[>0q\u{1b}]10;?\u{07}").isEmpty)
    }
}
