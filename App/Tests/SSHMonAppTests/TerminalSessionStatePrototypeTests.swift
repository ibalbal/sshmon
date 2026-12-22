import Foundation
import XCTest
@testable import SSHMonApp

@MainActor
final class TerminalSessionStatePrototypeTests: XCTestCase {
    private let zhLocale = Locale(identifier: "zh-Hans")

    func testNoNeedsYouInTabSubtitlesAndArchiveFailureCopy() {
        for tab in TerminalSessionStateFixture.macTabs {
            XCTAssertFalse(
                tab.subtitle.contains("需要你"),
                "Tab subtitle must not use '需要你' (reserved for external requests): \(tab.subtitle)"
            )
            XCTAssertFalse(
                tab.subtitle.contains("Needs You"),
                "Tab subtitle must not use 'Needs You': \(tab.subtitle)"
            )
        }

        let copy = TerminalSessionStateCopy(locale: zhLocale)
        XCTAssertEqual(copy.notSavedWithTime("14:32"), "最新画面未保存 · 上次 14:32")
        XCTAssertEqual(copy.controlDenied("Mac Studio 仍持有"), "未获得控制权 · Mac Studio 仍持有")
        XCTAssertEqual(copy.retry, "重试")
    }

    func testTerminalFixturesContainOnlyTerminalOutput() {
        let fixtures: [TerminalSessionStateFixture] = [
            .primaryTerminal,
            .ipadPrimaryPane,
            .ipadSecondaryPane,
            .macBackgroundRestoring,
        ]
        let forbiddenFragments = [
            "只读旁观",
            "read-only",
            "Restored local archive",
            "[进程已退出",
        ]
        for fixture in fixtures {
            for line in fixture.terminalLines {
                for forbidden in forbiddenFragments {
                    XCTAssertFalse(
                        line.localizedCaseInsensitiveContains(forbidden),
                        "Terminal output for \(fixture.id) must not contain non-output placeholder '\(forbidden)': \(line)"
                    )
                }
            }
        }

        let copy = TerminalSessionStateCopy(locale: zhLocale)
        XCTAssertEqual(copy.readOnlyInputHint, "旁观中，申请控制后可输入")
        XCTAssertEqual(copy.observerReadOnly, "旁观 · 只读")
    }

    func testForgetActionCopyMatchesSpecification() {
        let copy = TerminalSessionStateCopy(locale: zhLocale)
        let choices = TerminalSessionStateForgetChoice.allCases
        XCTAssertEqual(choices, [.deleteHistoryOnly, .endProcessAndDelete])
        XCTAssertFalse(choices[0].terminatesProcess)
        XCTAssertTrue(choices[1].terminatesProcess)
        XCTAssertEqual(copy.title(for: .deleteHistoryOnly), "删除历史")
        XCTAssertEqual(copy.title(for: .endProcessAndDelete), "结束进程并删除")
        XCTAssertEqual(
            copy.title(for: .endProcessAndDelete, leadsToSecondaryConfirmation: true),
            "结束进程并删除…"
        )
        XCTAssertFalse(copy.forgetActiveMessage.contains("勾选"))
    }

    func testCloseSemanticsActiveRequiresConfirmationAndEndedDoesNot() {
        let active = TerminalSessionStateFixture.primaryTerminal
        XCTAssertTrue(active.requiresCloseConfirmation)
        XCTAssertTrue(active.canDetach)

        let ended = TerminalSessionStateFixture.ipadSecondaryPane
        XCTAssertFalse(ended.requiresCloseConfirmation)
        XCTAssertFalse(ended.canDetach)

        let copy = TerminalSessionStateCopy(locale: zhLocale)
        XCTAssertEqual(copy.closeTabActiveMenu, "关闭标签（结束进程）…")
        XCTAssertEqual(copy.closeTabEndedMenu, "关闭标签")
        XCTAssertEqual(copy.detachSession, "分离（保留后台运行）")
    }
}
