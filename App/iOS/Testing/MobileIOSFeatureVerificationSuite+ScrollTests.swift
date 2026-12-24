#if DEBUG
import Foundation
import SSHMonCore
import SwiftTerm
import UIKit

extension MobileIOSFeatureVerificationSuite {
    static func runScrollChecks(checkAsync: (String, @MainActor () async throws -> Void) async -> Void) async {
        await checkAsync("P2-07 full scrollback, subrow, counter and jump") {
            let appearance = TerminalAppearanceStore.makeIsolated()
            appearance.scrollbackLines = 1000
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(directory) }
            let registry = MobileTerminalWindowRenderRegistry()
            let (session, view, transport, _) = makeSuiteController(
                registry: registry, appearance: appearance, checkpoints: .init(directory: directory)
            )
            view.layoutSubviews()
            try await connectLive(session, transport: transport)
            var offset: UInt64 = 0
            func output(_ text: String) async throws {
                let bytes = Data(text.utf8)
                let start = offset
                offset += UInt64(bytes.count)
                await transport.inject(.output(.init(
                    bytes: bytes, kind: .live, offsets: start..<offset, shellGeneration: 1
                )))
                try await MobileTerminalSessionControllerTests.waitUntil(description: "scroll output parsed") { [offset] in
                    session.core.metrics.totalParsedBytes >= offset
                }
            }
            func firstRow() -> String {
                var frame = TerminalRenderFrame()
                _ = session.core.renderSource.copyFrame(into: &frame)
                return String((frame.lines.first?.cells.prefix(9) ?? []).map { $0.getCharacter() })
            }
            try await output((1...1100).map { "line-\($0)\r\n" }.joined())
            guard view.scrollByPixelDelta(119.5), session.state.scroll.isUserScrolling,
                  view.subRowPixelOffset > 0 else { throw TestFailure("failed to enter history") }
            let anchor = firstRow()
            let start = session.state.scroll
            let fraction = view.subRowPixelOffset
            try await output("next\r\nmore\r\n")
            guard anchor.hasPrefix("line-"), firstRow() == anchor, view.subRowPixelOffset == fraction,
                  session.state.scroll.topLine == start.topLine - 2,
                  session.state.scroll.bottomLine == start.bottomLine,
                  session.state.scroll.unseenLinesBelow == 2 else { throw TestFailure("history drifted") }
            session.scrollToBottom()
            guard view.subRowPixelOffset == 0, !session.state.scroll.isUserScrolling,
                  session.state.scroll.unseenLinesBelow == 0 else { throw TestFailure("jump failed") }
            await session.detach()
        }
    }
}
#endif
