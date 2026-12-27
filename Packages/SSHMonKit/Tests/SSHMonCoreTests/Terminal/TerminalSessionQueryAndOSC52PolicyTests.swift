#if DEBUG
import Foundation
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalSessionQueryAndOSC52PolicyTests: XCTestCase {
    private static let controllerControl = AirTTYPTYControlState(
        role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac"
    )

    private func makePalette() -> TerminalEnginePalette {
        var ansi16: [TerminalFrameColor] = []
        ansi16.reserveCapacity(16)
        for idx in 0..<16 {
            ansi16.append(
                TerminalFrameColor(
                    red8: UInt8(idx * 15),
                    green8: UInt8(idx * 11),
                    blue8: UInt8(idx * 7)
                )
            )
        }
        return TerminalEnginePalette(
            ansi16: ansi16,
            foreground: .init(red8: 0xe8, green8: 0xe9, blue8: 0xea),
            background: .init(red8: 0x10, green8: 0x12, blue8: 0x14),
            cursor: .init(red8: 0x00, green8: 0xaa, blue8: 0xff)
        )
    }

    private func makeConfig(
        revision: UInt64,
        osc52Policy: TerminalOSC52Policy = .confirmToast,
        queryResponsePolicy: TerminalQueryResponsePolicy? = nil
    ) -> TerminalEngineConfiguration {
        let metrics = TerminalCellMetrics.default
        let layout = TerminalLayoutSnapshot(
            revision: revision,
            drawableSize: TerminalPixelSize(width: 80 * metrics.cellWidthPx, height: 24 * metrics.cellHeightPx),
            scale: 2.0,
            cellMetrics: metrics,
            columns: 80,
            rows: 24,
            contentInsets: .zero,
            subrowOffset: 0
        )
        return TerminalEngineConfiguration(
            revision: revision,
            layout: layout,
            palette: makePalette(),
            scrollbackLines: 10_000,
            cursorStyle: .blinkBar,
            osc52Policy: osc52Policy,
            queryResponsePolicy: queryResponsePolicy
        )
    }

    private func makeSession(
        provenance: TerminalSessionProvenance? = nil,
        queryResponsePolicy: TerminalQueryResponsePolicy? = nil,
        appearance: TerminalAppearanceStore? = nil,
        callbacks: RecordedPlatformCallbacks = RecordedPlatformCallbacks(),
        onDemand: (@Sendable () -> Void)? = nil
    ) -> (core: TerminalSessionCore, fake: FakeTerminalPTYTransport, callbacks: RecordedPlatformCallbacks) {
        let fake = FakeTerminalPTYTransport(
            script: [
                .attached(makeTestAttachedInfo(sessionID: "sess-hard-p1-1")),
                .controlChanged(Self.controllerControl)
            ],
            onDemand: onDemand
        )
        let store = appearance ?? makeIsolatedAppearance()
        let core: TerminalSessionCore
        if let provenance {
            core = TerminalSessionCore(
                transport: fake,
                appearance: store,
                checkpoints: makeIsolatedCheckpointStore().store,
                checkpointing: nil,
                hostingResolver: TestHostingResolver(provenance == .local ? .localDaemon : .inProcess),
                initialSize: TerminalSize(cols: 80, rows: 24),
                provenance: provenance,
                queryResponsePolicy: queryResponsePolicy,
                platformCallbacks: callbacks.callbacks,
                scheduler: ManualTerminalSessionScheduler(),
                framePublishInterval: .zero
            )
        } else {
            core = TerminalSessionCore(
                transport: fake,
                appearance: store,
                checkpoints: makeIsolatedCheckpointStore().store,
                checkpointing: nil,
                hostingResolver: TestHostingResolver(.inProcess),
                initialSize: TerminalSize(cols: 80, rows: 24),
                platformCallbacks: callbacks.callbacks,
                scheduler: ManualTerminalSessionScheduler(),
                framePublishInterval: .zero
            )
        }
        return (core, fake, callbacks)
    }

    private func immediateReplies(from fake: FakeTerminalPTYTransport) async -> [String] {
        await fake.calls.compactMap { call in
            guard case .writeImmediately(let data, _, _) = call else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
    }

    // MARK: - Default Remote Provenance, Query Gating & Essential Interactive Queries

    func testRemoteSessionDefaultsToRemoteSafeAndSuppressesAllFingerprintingQueries() async {
        let demand = DemandLatch()
        let (core, fake, callbacks) = makeSession(onDemand: { demand.signal() })
        XCTAssertEqual(core.provenance, .remote)
        XCTAssertEqual(core.queryResponsePolicy, .remoteSafe)

        core.start()
        await demand.wait(count: 3)
        await core.waitUntilParserIdle()

        // Inject EVERY fingerprinting/info-leak query + OSC 52 read + non-essential DECRQM + XTSMGRAPHICS,
        // followed by essential interactive queries (DA1, DSR 5n, CPR 6n, DECRQM ?2004$p) as deterministic ordering proof.
        let payload = ""
            + "\u{1b}[>0q"                                        // XTVERSION
            + "\u{1b}[>c"                                         // DA2
            + "\u{1b}[=c"                                         // DA3
            + "\u{1b}]4;1;?\u{07}"                                // OSC 4
            + "\u{1b}]10;?\u{07}\u{1b}]11;?\u{07}\u{1b}]12;?\u{07}" // OSC 10/11/12
            + "\u{1b}[11t\u{1b}[13t\u{1b}[14t\u{1b}[15t\u{1b}[16t\u{1b}[18t\u{1b}[19t\u{1b}[20t\u{1b}[21t" // XTWINOPS
            + "\u{1b}P$qm\u{1b}\\"                                // DECRQSS
            + "\u{1b}[1;0;1;1;2;2*y"                              // DECRQCRA
            + "\u{1b}[?26n\u{1b}[?55n\u{1b}[?62n"                 // Legacy DEC private DSRs
            + "\u{1b}[?4m"                                        // XTQMODKEYS
            + "\u{1b}[?u"                                         // Kitty keyboard query (disabled by default)
            + "\u{1b}_Ga=q,i=31,s=1,v=1,f=24;AAAA\u{1b}\\"        // Kitty graphics probe
            + "\u{1b}[?3$p\u{1b}[?1006h\u{1b}[?1016h\u{1b}[?1006$p\u{1b}[?1016$p\u{1b}[?2026$p\u{1b}[?2027$p\u{1b}[?9999$p" // Non-essential / indirect DECRQM
            + "\u{05}\u{1b}[?1;1;0S"                              // ENQ & XTSMGRAPHICS
            + "\u{1b}]52;c;?\u{07}\u{1b}]52;; ? \u{1b}\\"         // OSC 52 clipboard read queries
            + "\u{1b}[c"                                          // Essential DA1 -> minimal ?62;22c
            + "\u{1b}[5n"                                         // Essential DSR -> 0n
            + "XY\u{1b}[6n"                                       // Essential CPR -> 1;3R
            + "\u{1b}[?2004$p"                                    // Essential allowlisted DECRQM -> ?2004;2$y

        await fake.inject(.output(makeOutputSegment(payload, kind: .live, at: 0)))
        await demand.wait(count: 4)
        await core.waitUntilParserIdle()

        let replies = await immediateReplies(from: fake)
        XCTAssertEqual(replies, [
            "\u{1b}[?62;22c",
            "\u{1b}[0n",
            "\u{1b}[1;3R",
            "\u{1b}[?2004;2$y"
        ])
        XCTAssertTrue(callbacks.clipboardRequests.isEmpty)
        await core.detach()
    }

    // MARK: - Local Provenance & AirTTYLocalPTYSessionController Wiring

    func testLocalSessionDefaultsToLocalFullAndPreservesPolicyAcrossAppearanceUpdates() async {
        let demand = DemandLatch()
        let (core, fake, callbacks) = makeSession(provenance: .local, onDemand: { demand.signal() })
        XCTAssertEqual(core.provenance, .local)
        XCTAssertEqual(core.queryResponsePolicy, .localFull)

        core.start()
        await demand.wait(count: 3)
        await core.waitUntilParserIdle()

        // Appearance-only configuration update (queryResponsePolicy == nil) MUST keep local `.localFull`.
        let cfgRes = await core.applyConfiguration(makeConfig(revision: 1, osc52Policy: .confirmToast, queryResponsePolicy: nil))
        XCTAssertEqual(cfgRes, .applied)
        XCTAssertEqual(core.queryResponsePolicy, .localFull)

        let payload = "\u{1b}[>0q\u{1b}[>c\u{1b}]10;?\u{07}\u{1b}[16t\u{1b}P$qm\u{1b}\\\u{1b}[?u\u{1b}]52;c;?\u{07}"
        await fake.inject(.output(makeOutputSegment(payload, kind: .live, at: 0)))
        await demand.wait(count: 4)
        await core.waitUntilParserIdle()

        let replies = await immediateReplies(from: fake)
        XCTAssertEqual(replies.count, 6)
        XCTAssertEqual(replies[0], "\u{1b}P>|SwiftTerm(1.0)\u{1b}\\")
        XCTAssertEqual(replies[1], "\u{1b}[>65;20;1c")
        XCTAssertTrue(replies[2].contains("10;rgb:"))
        XCTAssertTrue(replies[3].hasPrefix("\u{1b}[6;") && replies[3].hasSuffix("t"))
        XCTAssertEqual(replies[4], "\u{1b}P1$r0m\u{1b}\\")
        XCTAssertEqual(replies[5], "\u{1b}[?0u")
        XCTAssertTrue(callbacks.clipboardRequests.isEmpty, "OSC 52 read query must remain blocked even on local PTY")
        await core.detach()
    }

    func testLocalPTYSessionControllerConstructsCoreWithLocalProvenance() async {
        let controller = AirTTYLocalPTYSessionController(
            displayName: "zsh",
            appearanceStore: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            connectionService: nil,
            launcher: nil
        )
        let fake = FakeTerminalPTYTransport(script: [.attached(makeTestAttachedInfo()), .controlChanged(Self.controllerControl)])
        controller.startCustomTransport(fake)
        XCTAssertEqual(controller.core?.provenance, .local)
        XCTAssertEqual(controller.core?.queryResponsePolicy, .localFull)
        await controller.detach()
    }

    // MARK: - Runtime Policy Switching via TerminalEngineConfiguration

    func testApplyConfigurationSwitchesQueryResponsePolicyExplicitlyWithoutBreakingRemoteDefault() async {
        let demand = DemandLatch()
        let (core, fake, _) = makeSession(provenance: .remote, onDemand: { demand.signal() })
        core.start()
        await demand.wait(count: 3)
        await core.waitUntilParserIdle()

        // Appearance update with nil queryResponsePolicy keeps .remoteSafe.
        let r1 = await core.applyConfiguration(makeConfig(revision: 1, queryResponsePolicy: nil))
        XCTAssertEqual(r1, .applied)
        XCTAssertEqual(core.queryResponsePolicy, .remoteSafe)

        // Opting into Kitty keyboard query only.
        let r2 = await core.applyConfiguration(makeConfig(revision: 2, queryResponsePolicy: .remoteSafe(allowKittyKeyboardQuery: true)))
        XCTAssertEqual(r2, .applied)
        XCTAssertEqual(core.queryResponsePolicy, .remoteSafe(allowKittyKeyboardQuery: true))

        // Identical policy + settings returns .unchanged.
        let r3 = await core.applyConfiguration(makeConfig(revision: 3, queryResponsePolicy: .remoteSafe(allowKittyKeyboardQuery: true)))
        XCTAssertEqual(r3, .unchanged)

        let seg1 = makeOutputSegment("\u{1b}[>0q\u{1b}[?u", kind: .live, at: 0)
        await fake.inject(.output(seg1))
        await demand.wait(count: 4)
        await core.waitUntilParserIdle()
        var replies = await immediateReplies(from: fake)
        XCTAssertEqual(replies, ["\u{1b}[?0u"], "XTVERSION stays suppressed while opted-in CSI ? u replies")

        // Locking back to strict .remoteSafe suppresses CSI ? u again.
        let r4 = await core.applyConfiguration(makeConfig(revision: 4, queryResponsePolicy: .remoteSafe))
        XCTAssertEqual(r4, .applied)
        let seg2 = makeOutputSegment("\u{1b}[?u\u{1b}[5n", kind: .live, at: seg1.offsets.upperBound)
        await fake.inject(.output(seg2))
        await demand.wait(count: 5)
        await core.waitUntilParserIdle()
        replies = await immediateReplies(from: fake)
        XCTAssertEqual(replies, ["\u{1b}[?0u", "\u{1b}[0n"])
        await core.detach()
    }

    // MARK: - Default Remote OSC 52 Requires Confirmation (Never Silent Allow)

    func testDefaultRemoteOSC52RequiresConfirmationAndRespectsBlockAndExplicitAllow() async {
        let demand = DemandLatch()
        let appearance = makeIsolatedAppearance()
        XCTAssertEqual(appearance.osc52Policy, .confirmToast, "Default OSC 52 policy must be .confirmToast")

        let (core, fake, callbacks) = makeSession(provenance: .remote, appearance: appearance, onDemand: { demand.signal() })
        core.start()
        await demand.wait(count: 3)
        await core.waitUntilParserIdle()

        let osc52Write = "\u{1b}]52;c;c2VjcmV0\u{07}" // base64("secret")
        var offset: UInt64 = 0

        // 1. Default policy (.confirmToast) MUST mark requiresConfirmation == true (never silent allow).
        let s1 = makeOutputSegment(osc52Write, kind: .live, at: offset); offset = s1.offsets.upperBound
        await fake.inject(.output(s1))
        await demand.wait(count: 4)
        await core.waitUntilParserIdle()
        XCTAssertEqual(callbacks.clipboardRequests, [.init(data: Data("secret".utf8), requiresConfirmation: true)])

        // 2. .block drops completely.
        let rBlock = await core.applyConfiguration(makeConfig(revision: 1, osc52Policy: .block))
        XCTAssertEqual(rBlock, .applied)
        let s2 = makeOutputSegment(osc52Write, kind: .live, at: offset); offset = s2.offsets.upperBound
        await fake.inject(.output(s2))
        await demand.wait(count: 5)
        await core.waitUntilParserIdle()
        XCTAssertEqual(callbacks.clipboardRequests.count, 1)

        // 3. Explicit user .allow delivers requiresConfirmation == false.
        let rAllow = await core.applyConfiguration(makeConfig(revision: 2, osc52Policy: .allow))
        XCTAssertEqual(rAllow, .applied)
        let s3 = makeOutputSegment(osc52Write, kind: .live, at: offset); offset = s3.offsets.upperBound
        await fake.inject(.output(s3))
        await demand.wait(count: 6)
        await core.waitUntilParserIdle()
        XCTAssertEqual(callbacks.clipboardRequests, [
            .init(data: Data("secret".utf8), requiresConfirmation: true),
            .init(data: Data("secret".utf8), requiresConfirmation: false)
        ])
        await core.detach()
    }
}
#endif
