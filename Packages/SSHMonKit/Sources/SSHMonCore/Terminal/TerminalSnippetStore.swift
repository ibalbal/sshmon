import Foundation
import Observation

/// Describes a parameterized placeholder (`{{variable}}` or `{{variable:default}}`) inside a `TerminalSnippet`.
public struct TerminalSnippetVariable: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String { name }
    public var name: String
    public var defaultValue: String

    public init(name: String, defaultValue: String = "") {
        self.name = name
        self.defaultValue = defaultValue
    }
}

/// A reusable shell command or parameterized runbook template shared across macOS and iOS terminals.
public struct TerminalSnippet: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var title: String
    public var commandTemplate: String
    public var category: String
    public var tags: [String]
    public var autoExecute: Bool
    /// Empty means available on all servers; non-empty restricts visibility to matching server IDs.
    public var serverScopeIDs: [UUID]
    public var isBuiltIn: Bool
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        title: String,
        commandTemplate: String,
        category: String = "常用运维",
        tags: [String] = [],
        autoExecute: Bool = true,
        serverScopeIDs: [UUID] = [],
        isBuiltIn: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.commandTemplate = commandTemplate
        self.category = category
        self.tags = tags
        self.autoExecute = autoExecute
        self.serverScopeIDs = serverScopeIDs
        self.isBuiltIn = isBuiltIn
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var variables: [TerminalSnippetVariable] {
        Self.extractVariables(from: commandTemplate)
    }

    public var requiresVariableInput: Bool {
        !variables.isEmpty
    }

    public func matchesServer(_ serverID: UUID?) -> Bool {
        guard !serverScopeIDs.isEmpty, let serverID else { return true }
        return serverScopeIDs.contains(serverID)
    }

    public func render(values: [String: String] = [:], shellQuoteValues: Bool = false) -> String {
        Self.renderTemplate(commandTemplate, values: values, shellQuoteValues: shellQuoteValues)
    }

    /// Extracts ordered, deduplicated `{{name}}` or `{{name:defaultValue}}` placeholders from a template.
    public static func extractVariables(from template: String) -> [TerminalSnippetVariable] {
        guard template.contains("{{") else { return [] }
        var seen = Set<String>()
        var ordered: [TerminalSnippetVariable] = []
        var cursor = template.startIndex

        while cursor < template.endIndex,
              let openRange = template.range(of: "{{", range: cursor..<template.endIndex),
              let closeRange = template.range(of: "}}", range: openRange.upperBound..<template.endIndex) {
            let rawToken = String(template[openRange.upperBound..<closeRange.lowerBound])
            cursor = closeRange.upperBound
            guard let parsed = parseVariableToken(rawToken) else { continue }
            if seen.insert(parsed.name).inserted {
                ordered.append(parsed)
            }
        }
        return ordered
    }

    /// Substitutes `{{name}}` / `{{name:default}}` placeholders with caller-supplied values (falling back to default).
    /// Strips control characters (`\r`, `\n`, `\0`, `ESC`, C1 `CSI`) from injected variable values to prevent command breakout.
    public static func renderTemplate(
        _ template: String,
        values: [String: String] = [:],
        shellQuoteValues: Bool = false
    ) -> String {
        guard template.contains("{{") else { return template }
        var output = ""
        output.reserveCapacity(template.count + 32)
        var cursor = template.startIndex

        while cursor < template.endIndex {
            guard let openRange = template.range(of: "{{", range: cursor..<template.endIndex),
                  let closeRange = template.range(of: "}}", range: openRange.upperBound..<template.endIndex) else {
                output.append(contentsOf: template[cursor...])
                break
            }
            output.append(contentsOf: template[cursor..<openRange.lowerBound])
            let rawToken = String(template[openRange.upperBound..<closeRange.lowerBound])
            if let parsed = parseVariableToken(rawToken) {
                let rawCandidate = values[parsed.name]
                let chosen: String
                if let rawCandidate, !rawCandidate.isEmpty {
                    chosen = sanitizeVariableValue(rawCandidate)
                } else {
                    chosen = sanitizeVariableValue(parsed.defaultValue)
                }
                output.append(shellQuoteValues ? shellSingleQuote(chosen) : chosen)
            } else {
                output.append(contentsOf: template[openRange.lowerBound..<closeRange.upperBound])
            }
            cursor = closeRange.upperBound
        }
        return output
    }

    public static func sanitizeVariableValue(_ raw: String) -> String {
        String(raw.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F && !(0x80...0x9F).contains(scalar.value)
        })
    }

    public static func shellSingleQuote(_ raw: String) -> String {
        let safe = sanitizeVariableValue(raw)
        return "'" + safe.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func parseVariableToken(_ rawToken: String) -> TerminalSnippetVariable? {
        let separatorIndex = rawToken.firstIndex(where: { $0 == ":" || $0 == "=" })
        let rawName: String
        let defaultVal: String
        if let separatorIndex {
            rawName = String(rawToken[..<separatorIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            let afterSeparator = rawToken.index(after: separatorIndex)
            defaultVal = String(rawToken[afterSeparator...]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            rawName = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
            defaultVal = ""
        }
        guard isValidVariableName(rawName) else { return nil }
        return TerminalSnippetVariable(name: rawName, defaultValue: defaultVal)
    }

    private static func isValidVariableName(_ candidate: String) -> Bool {
        guard !candidate.isEmpty, candidate.count <= 48 else { return false }
        return candidate.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-" || scalar == "."
        }
    }
}

/// Observable cross-platform vault for parameterized shell snippets and runbooks (macOS & iOS).
@MainActor
@Observable
public final class TerminalSnippetStore {
    public nonisolated static let defaultStorageKey = "terminal.snippets.v1"
    public nonisolated static let didChangeNotification = Notification.Name("TerminalSnippetStoreDidChange")
    public static let shared = TerminalSnippetStore()

    public private(set) var snippets: [TerminalSnippet] = []

    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let storageKey: String
    @ObservationIgnored private let seedDefaultsIfEmpty: Bool

    public init(
        defaults: UserDefaults? = .standard,
        storageKey: String = TerminalSnippetStore.defaultStorageKey,
        seedDefaultsIfEmpty: Bool = true
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        self.seedDefaultsIfEmpty = seedDefaultsIfEmpty
        reload()
    }

    public var categories: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in snippets {
            let trimmed = item.category.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    public func snippet(for id: UUID) -> TerminalSnippet? {
        snippets.first { $0.id == id }
    }

    public func snippets(
        for serverID: UUID? = nil,
        category: String? = nil,
        matching query: String = ""
    ) -> [TerminalSnippet] {
        let normalizedCategory = category?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)

        let scoped = snippets.filter { item in
            guard item.matchesServer(serverID) else { return false }
            if !normalizedCategory.isEmpty && item.category != normalizedCategory {
                return false
            }
            return true
        }
        guard !trimmedQuery.isEmpty else { return scoped }

        let scored: [(snippet: TerminalSnippet, score: Int)] = scoped.compactMap { item in
            let searchable = ([item.title, item.category, item.commandTemplate] + item.tags).joined(separator: " ")
            if let match = TerminalFuzzyMatcher.match(query: trimmedQuery, in: item.title) {
                return (item, match.score + 40)
            }
            if let match = TerminalFuzzyMatcher.match(query: trimmedQuery, in: searchable) {
                return (item, match.score)
            }
            return nil
        }
        return scored.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.snippet.title.localizedStandardCompare(rhs.snippet.title) == .orderedAscending
        }.map(\.snippet)
    }

    @discardableResult
    public func add(
        title: String,
        commandTemplate: String,
        category: String = "常用运维",
        tags: [String] = [],
        autoExecute: Bool = true,
        serverScopeIDs: [UUID] = []
    ) -> TerminalSnippet {
        let now = Date()
        let cleanedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedCmd = commandTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedCategory = category.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = TerminalSnippet(
            title: cleanedTitle.isEmpty ? String(cleanedCmd.prefix(32)) : cleanedTitle,
            commandTemplate: cleanedCmd,
            category: cleanedCategory.isEmpty ? "常用运维" : cleanedCategory,
            tags: tags,
            autoExecute: autoExecute,
            serverScopeIDs: serverScopeIDs,
            isBuiltIn: false,
            createdAt: now,
            updatedAt: now
        )
        snippets.insert(item, at: 0)
        persist()
        return item
    }

    public func upsert(_ snippet: TerminalSnippet) {
        var updated = snippet
        updated.updatedAt = Date()
        if let idx = snippets.firstIndex(where: { $0.id == updated.id }) {
            snippets[idx] = updated
        } else {
            snippets.insert(updated, at: 0)
        }
        persist()
    }

    public func delete(id: UUID) {
        let before = snippets.count
        snippets.removeAll { $0.id == id }
        if snippets.count != before {
            persist()
        }
    }

    public func move(fromOffsets: IndexSet, toOffset: Int) {
        guard !fromOffsets.isEmpty else { return }
        var copy = snippets
        let moving = fromOffsets.map { copy[$0] }
        for idx in fromOffsets.sorted(by: >) {
            copy.remove(at: idx)
        }
        let adjustedTarget = toOffset - fromOffsets.filter { $0 < toOffset }.count
        let clampedTarget = min(max(0, adjustedTarget), copy.count)
        copy.insert(contentsOf: moving, at: clampedTarget)
        snippets = copy
        persist()
    }

    public func reload() {
        if let data = defaults?.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([TerminalSnippet].self, from: data) {
            snippets = decoded
            return
        }
        if seedDefaultsIfEmpty {
            snippets = Self.builtInSnippets()
        } else {
            snippets = []
        }
    }

    public func resetToBuiltInDefaults() {
        snippets = Self.builtInSnippets()
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(snippets) {
            defaults?.set(data, forKey: storageKey)
        }
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    public nonisolated static func builtInSnippets() -> [TerminalSnippet] {
        let epoch = Date(timeIntervalSince1970: 1_760_000_000)
        return [
            TerminalSnippet(
                id: UUID(uuidString: "10000000-0000-0000-0000-000000000101") ?? UUID(),
                title: "实时跟踪容器日志 (Docker Logs)",
                commandTemplate: "docker logs -f --tail {{lines:200}} {{container}}",
                category: "容器与编排",
                tags: ["docker", "logs", "container"],
                autoExecute: true,
                isBuiltIn: true,
                createdAt: epoch,
                updatedAt: epoch
            ),
            TerminalSnippet(
                id: UUID(uuidString: "10000000-0000-0000-0000-000000000102") ?? UUID(),
                title: "检查端口监听进程 (Port Listener)",
                commandTemplate: "lsof -iTCP:{{port:8080}} -sTCP:LISTEN -P -n || ss -lptn 'sport = :{{port:8080}}'",
                category: "网络与端口",
                tags: ["port", "lsof", "ss", "listen"],
                autoExecute: true,
                isBuiltIn: true,
                createdAt: epoch,
                updatedAt: epoch
            ),
            TerminalSnippet(
                id: UUID(uuidString: "10000000-0000-0000-0000-000000000103") ?? UUID(),
                title: "查看 Systemd 服务状态与最近日志",
                commandTemplate: "systemctl status {{service:nginx}} --no-pager -l && journalctl -u {{service:nginx}} -n {{lines:50}} --no-pager",
                category: "常用运维",
                tags: ["systemd", "systemctl", "journalctl"],
                autoExecute: true,
                isBuiltIn: true,
                createdAt: epoch,
                updatedAt: epoch
            ),
            TerminalSnippet(
                id: UUID(uuidString: "10000000-0000-0000-0000-000000000104") ?? UUID(),
                title: "磁盘目录占用排行 Top 20",
                commandTemplate: "du -xhd 1 {{path:.}} 2>/dev/null | sort -hr | head -n 20",
                category: "常用运维",
                tags: ["disk", "du", "storage"],
                autoExecute: true,
                isBuiltIn: true,
                createdAt: epoch,
                updatedAt: epoch
            ),
            TerminalSnippet(
                id: UUID(uuidString: "10000000-0000-0000-0000-000000000105") ?? UUID(),
                title: "接入或新建持久化 Tmux 会话",
                commandTemplate: "tmux new-session -A -s {{session:main}}",
                category: "会话保持",
                tags: ["tmux", "attach", "session"],
                autoExecute: true,
                isBuiltIn: true,
                createdAt: epoch,
                updatedAt: epoch
            ),
            TerminalSnippet(
                id: UUID(uuidString: "10000000-0000-0000-0000-000000000106") ?? UUID(),
                title: "实时追踪日志文件尾部 (Tail -f)",
                commandTemplate: "tail -n {{lines:100}} -f {{file:/var/log/syslog}}",
                category: "常用运维",
                tags: ["tail", "log"],
                autoExecute: true,
                isBuiltIn: true,
                createdAt: epoch,
                updatedAt: epoch
            )
        ]
    }
}
