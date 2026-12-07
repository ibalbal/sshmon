import SwiftUI
import SSHMonCore

/// Fast cached conversion of `DiffSyntaxTokenizer` UTF-16 spans into SwiftUI `AttributedString`.
/// Results are keyed by virtual row id + language + appearance inside a bounded LRU so scrolling
/// never re-tokenizes lines that were already rendered.
@MainActor
final class DiffSyntaxAttributedBuilder {
    static let shared = DiffSyntaxAttributedBuilder()
    static let defaultCapacity = 6_000

    private struct Key: Hashable {
        let rowID: String
        let text: String
        let language: DiffLanguage
        let isDark: Bool
    }

    private struct Entry {
        let value: AttributedString
        var tick: UInt64
    }

    let capacity: Int
    private var entries: [Key: Entry] = [:]
    private var tick: UInt64 = 0
    private(set) var tokenizeCount = 0

    init(capacity: Int = DiffSyntaxAttributedBuilder.defaultCapacity) {
        self.capacity = max(16, capacity)
    }

    var cachedCount: Int { entries.count }

    func attributed(rowID: String, text: String, language: DiffLanguage, isDark: Bool) -> AttributedString {
        let key = Key(rowID: rowID, text: text, language: language, isDark: isDark)
        tick &+= 1
        if var hit = entries[key] {
            hit.tick = tick
            entries[key] = hit
            return hit.value
        }
        let built = Self.build(text: text, language: language, isDark: isDark)
        tokenizeCount &+= 1
        entries[key] = Entry(value: built, tick: tick)
        if entries.count > capacity { evictOldest() }
        return built
    }

    func removeAll() {
        entries.removeAll(keepingCapacity: true)
    }

    /// Amortized eviction: drops the least-recently-used quarter in one pass.
    private func evictOldest() {
        let dropCount = max(1, entries.count - (capacity * 3 / 4))
        let victims = entries.sorted { $0.value.tick < $1.value.tick }.prefix(dropCount).map(\.key)
        for key in victims { entries[key] = nil }
    }

    static func build(text: String, language: DiffLanguage, isDark: Bool) -> AttributedString {
        var result = AttributedString(text)
        guard !text.isEmpty else { return result }
        let spans = DiffSyntaxTokenizer.tokenize(text, language: language)
        guard spans.contains(where: { $0.kind != .plain }) else { return result }
        for span in spans where span.kind != .plain {
            guard let range = span.stringRange(in: text),
                  let attrRange = Range(range, in: result),
                  !attrRange.isEmpty else { continue }
            result[attrRange].foregroundColor = color(for: span.kind, isDark: isDark)
            if span.kind == .comment { result[attrRange].font = .system(size: 11, design: .monospaced).italic() }
        }
        return result
    }

    static func color(for kind: DiffTokenKind, isDark: Bool) -> Color {
        switch kind {
        case .plain: return MonitorColor.text
        case .keyword: return isDark ? Color(red: 0.99, green: 0.47, blue: 0.66) : Color(red: 0.66, green: 0.05, blue: 0.57)
        case .type: return isDark ? Color(red: 0.36, green: 0.85, blue: 0.93) : Color(red: 0.11, green: 0.42, blue: 0.56)
        case .string: return isDark ? Color(red: 0.99, green: 0.42, blue: 0.36) : Color(red: 0.77, green: 0.10, blue: 0.09)
        case .comment: return isDark ? Color(red: 0.50, green: 0.55, blue: 0.60) : Color(red: 0.36, green: 0.42, blue: 0.47)
        case .number: return isDark ? Color(red: 0.82, green: 0.75, blue: 0.41) : Color(red: 0.11, green: 0.0, blue: 0.81)
        case .attribute: return isDark ? Color(red: 0.99, green: 0.63, blue: 0.27) : Color(red: 0.51, green: 0.27, blue: 0.0)
        case .punctuation: return MonitorColor.secondary
        case .property: return isDark ? Color(red: 0.62, green: 0.78, blue: 0.99) : Color(red: 0.20, green: 0.33, blue: 0.62)
        }
    }
}
