import Foundation
import Observation
import SwiftTerm

/// Wire-compatible iOS Snippets / Runbooks Vault sharing `"terminal.snippets.v1"` storage
/// and `{{var}}` / `{{var:default}}` template syntax with macOS `TerminalSnippetStore`.
public struct MobileSnippetVariable: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String { name }
    public var name: String
    public var defaultValue: String

    public init(name: String, defaultValue: String = "") {
        self.name = name
        self.defaultValue = defaultValue
    }
}

public struct MobileSnippetEntry: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var title: String
    public var commandTemplate: String
    public var category: String
    public var tags: [String]
    public var autoExecute: Bool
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

    public var variables: [MobileSnippetVariable] {
        Self.extractVariables(from: commandTemplate)
    }

    public var requiresVariableInput: Bool {
        !variables.isEmpty
    }

    public static func extractVariables(from template: String) -> [MobileSnippetVariable] {
        guard let regex = try? NSRegularExpression(pattern: #"\{\{\s*([A-Za-z0-9_.\-]+)(?:[:=]([^}]*))?\s*\}\}"#) else {
            return []
        }
        let ns = template as NSString
        var out: [MobileSnippetVariable] = []
        var seen = Set<String>()
        for match in regex.matches(in: template, range: NSRange(location: 0, length: ns.length)) {
            guard match.numberOfRanges >= 2 else { continue }
            let name = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name).inserted else { continue }
            let defVal: String
            if match.numberOfRanges >= 3, match.range(at: 2).location != NSNotFound {
                defVal = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                defVal = ""
            }
            out.append(MobileSnippetVariable(name: name, defaultValue: defVal))
        }
        return out
    }

    public static func sanitizeVariableValue(_ raw: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(raw.unicodeScalars.count)
        for scalar in raw.unicodeScalars {
            switch scalar.value {
            case 0x00, 0x0A, 0x0D, 0x1B, 0x9B:
                continue
            default:
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    public func render(values: [String: String] = [:]) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"\{\{\s*([A-Za-z0-9_.\-]+)(?:[:=]([^}]*))?\s*\}\}"#) else {
            return commandTemplate
        }
        var result = commandTemplate
        let ns = commandTemplate as NSString
        let matches = regex.matches(in: commandTemplate, range: NSRange(location: 0, length: ns.length)).reversed()
        for m in matches {
            let name = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback: String = (m.numberOfRanges >= 3 && m.range(at: 2).location != NSNotFound)
                ? ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            let cleanProvided = values[name].map(Self.sanitizeVariableValue)
            let chosen = (cleanProvided?.isEmpty == false) ? cleanProvided! : Self.sanitizeVariableValue(fallback)
            if let swiftRange = Range(m.range, in: result) {
                result.replaceSubrange(swiftRange, with: chosen)
            }
        }
        return result
    }

    public var asToolbarItem: MobileTerminalSnippetItem {
        MobileTerminalSnippetItem(id: id.uuidString, title: title, command: commandTemplate, category: category)
    }
}

@Observable
@MainActor
public final class MobileSnippetVault {
    public static let storageKey = "terminal.snippets.v1"
    public static let shared = MobileSnippetVault()

    public private(set) var snippets: [MobileSnippetEntry] = []
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        reload()
    }

    public func reload() {
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([MobileSnippetEntry].self, from: data),
           !decoded.isEmpty {
            snippets = decoded
            return
        }
        snippets = Self.builtInSnippets()
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(snippets) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    @discardableResult
    public func add(
        title: String,
        commandTemplate: String,
        category: String = "常用运维",
        autoExecute: Bool = true
    ) -> MobileSnippetEntry {
        let entry = MobileSnippetEntry(
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            commandTemplate: commandTemplate.trimmingCharacters(in: .whitespacesAndNewlines),
            category: category,
            autoExecute: autoExecute
        )
        snippets.insert(entry, at: 0)
        persist()
        return entry
    }

    public func delete(id: UUID) {
        snippets.removeAll { $0.id == id }
        persist()
    }

    public var toolbarItems: [MobileTerminalSnippetItem] {
        snippets.map(\.asToolbarItem)
    }

    public static func builtInSnippets() -> [MobileSnippetEntry] {
        [
            MobileSnippetEntry(
                title: "追踪容器日志 (Tail)",
                commandTemplate: "docker logs -f --tail {{lines:100}} {{container}}",
                category: "容器与服务",
                isBuiltIn: true
            ),
            MobileSnippetEntry(
                title: "检查 Systemd 服务状态",
                commandTemplate: "systemctl status {{service:nginx}} --no-pager",
                category: "容器与服务",
                isBuiltIn: true
            ),
            MobileSnippetEntry(
                title: "挂载 tmux 持久会话",
                commandTemplate: "tmux new-session -A -s {{session:main}}",
                category: "常用运维",
                isBuiltIn: true
            ),
            MobileSnippetEntry(
                title: "端口占用与连接诊断",
                commandTemplate: "ss -tulpn | grep :{{port:8080}}",
                category: "网络诊断",
                isBuiltIn: true
            ),
            MobileSnippetEntry(
                title: "大目录空间排查",
                commandTemplate: "du -sh {{path:/var/log}}/* 2>/dev/null | sort -hr | head -n 15",
                category: "常用运维",
                isBuiltIn: true
            ),
        ]
    }
}
