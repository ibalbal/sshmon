import Foundation
import SSHMonCore

/// The words one sidebar session row shows, derived from the Directory row plus
/// what this Mac's open display knows. Capabilities never come from here: the
/// actions a row offers are `TerminalSessionRow.actions`, mapped by `AppModel.commands`.
struct WorkbenchSessionRowContent: Equatable {
    enum Status: Equatable {
        /// Attached on this Mac, or running in-process.
        case running(since: Date?)
        /// The host runs it and this Mac shows no display for it.
        case background(since: Date?)
        /// A display is open but not attached to the live host process.
        case disconnected
        case offline
        case ended(exitCode: Int32?, at: Date?)
        case removalFailed(hostExitConfirmed: Bool)
    }

    /// What the open display on this Mac knows. Nil when no display is open.
    struct Display: Equatable {
        var title: String? = nil
        /// Already shortened by its owner (`~/…` for this Mac, the shell's own label for remote).
        var directory: String? = nil
        /// This Mac's role while attached; nil when not attached here.
        var role: AirTTYPTYControlState.Role? = nil
        var activity: String? = nil
    }

    let title: String
    let directory: String?
    let status: Status
    /// Exceptional facts only: somebody else controls, others watch, a share visitor, agent activity.
    let notes: [String]
    let problem: String?

    init(row: TerminalSessionRow, display: Display?) {
        title = Self.title(for: row, displayTitle: display?.title)
        directory = display?.directory.flatMap(Self.nonEmpty)
        status = Self.status(of: row)
        notes = Self.notes(for: row, role: display?.role, activity: display?.activity)
        problem = row.lastDenial?.reason
    }

    /// A name the user gave wins. Otherwise the shell or foreground command shown
    /// by the display, then the archived title. The host's default name is its
    /// device name, which the location header already shows.
    static func title(for row: TerminalSessionRow, displayTitle: String?) -> String {
        if let info = row.hostInfo, !info.nameIsDefault, let name = nonEmpty(info.name) { return name }
        if let shown = displayTitle.flatMap(nonEmpty) { return shown }
        if let archived = row.checkpoint.flatMap({ nonEmpty($0.title) }) { return archived }
        return row.removalFailure == nil ? "终端" : "本地历史"
    }

    var isLive: Bool {
        switch status {
        case .running, .background: true
        default: false
        }
    }

    /// One line: where it runs, then how it is. Duration needs a clock, so the view passes one.
    func subtitle(now: Date) -> String {
        switch status {
        case .running(let since):
            let parts = [directory, since.map { Self.duration(from: $0, to: now) }].compactMap { $0 }
            return parts.isEmpty ? "运行中" : parts.joined(separator: " · ")
        case .background(let since):
            return (["后台运行", since.map { Self.duration(from: $0, to: now) }] + [directory])
                .compactMap { $0 }.joined(separator: " · ")
        case .disconnected:
            return (["已断开", directory].compactMap { $0 }).joined(separator: " · ")
        case .offline:
            return "离线 · 状态未知"
        case .ended(let code, let at):
            var parts = ["已结束"]
            if let code, code != 0 { parts.append("退出码 \(code)") }
            if let at { parts.append(Self.moment(at, now: now)) }
            return parts.joined(separator: " · ")
        case .removalFailed(let confirmed):
            return confirmed ? "已结束 · 本地历史删除失败" : "本地历史删除失败"
        }
    }

    private static func status(of row: TerminalSessionRow) -> Status {
        if let failure = row.removalFailure { return .removalFailed(hostExitConfirmed: failure.hostExitConfirmed) }
        switch row.liveness {
        case .unknownOffline:
            return .offline
        case .ended(let code):
            return .ended(exitCode: code, at: row.hostInfo?.lastActivityAt ?? row.checkpoint?.savedAt)
        case .live:
            let since = row.hostInfo?.createdAt
            if row.openTab == nil { return .background(since: since) }
            // Directory offers attach on an open display only while it is not attached.
            return row.actions.contains(.attach) ? .disconnected : .running(since: since)
        }
    }

    private static func notes(for row: TerminalSessionRow, role: AirTTYPTYControlState.Role?, activity: String?) -> [String] {
        var notes: [String] = []
        if let info = row.hostInfo, row.liveness == .live {
            if info.opener.kind == .share {
                notes.append(info.opener.shareExpiresAt.map {
                    "共享访客 · \($0.formatted(date: .omitted, time: .shortened)) 到期"
                } ?? "共享访客")
            }
            let controllers = info.attachments.filter(\.isController)
            // This Mac is one of the attachments when it holds a role.
            let others = controllers.count - (role == .controller ? 1 : 0)
            if role == .controller, others > 0 {
                notes.append("另有 \(others) 台设备控制")
            } else if role != .controller, let other = controllers.first {
                notes.append(controllers.count > 1 ? "\(controllers.count) 台设备正在控制" : "\(other.deviceName) 正在控制")
            }
            let watchers = info.attachments.count - controllers.count - (role == .observer ? 1 : 0)
            if role == .observer { notes.append("本机旁观") }
            if watchers > 0 { notes.append("\(watchers) 台设备旁观") }
        }
        if let activity = activity.flatMap(nonEmpty) { notes.append(activity) }
        return notes
    }

    static func duration(from start: Date, to now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(start))
        guard seconds >= 60 else { return "不到 1 分钟" }
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 86_400 ? [.day, .hour] : [.hour, .minute]
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 2
        return formatter.string(from: seconds) ?? ""
    }

    /// Today shows the time, this year the day, older the full date.
    static func moment(_ date: Date, now: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) { return date.formatted(date: .omitted, time: .shortened) }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) { return date.formatted(.dateTime.month().day()) }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    private static func nonEmpty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
