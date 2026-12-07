import SSHMonCore
import SwiftUI

/// Bounded-cache `AttributedString` renderer for diff lines, reusing `SSHMonCore.DiffSyntaxTokenizer`
/// (2048-char line cap, UTF-16 spans) and the SFTP preview palette so both viewers share one color system.
@MainActor
final class MobileDiffSyntaxRenderer {
    static let defaultCapacity = 1_536

    private struct Key: Hashable {
        let text: String
        let language: DiffLanguage
        let isDark: Bool
    }

    private let capacity: Int
    private var cache: [Key: AttributedString] = [:]
    private var order: [Key] = []
    private var orderHead = 0
    private(set) var hits = 0
    private(set) var misses = 0

    init(capacity: Int = MobileDiffSyntaxRenderer.defaultCapacity) {
        self.capacity = max(16, capacity)
        cache.reserveCapacity(self.capacity)
    }

    var count: Int { cache.count }

    func render(_ text: String, language: DiffLanguage, isDark: Bool) -> AttributedString {
        let key = Key(text: text, language: language, isDark: isDark)
        if let cached = cache[key] {
            hits += 1
            return cached
        }
        misses += 1
        let rendered = Self.highlight(text, language: language, isDark: isDark)
        insert(rendered, for: key)
        return rendered
    }

    func removeAll() {
        cache.removeAll(keepingCapacity: true)
        order.removeAll(keepingCapacity: true)
        orderHead = 0
    }

    /// FIFO eviction keeps memory bounded on 10k-line diffs while scrolling stays cache-hot.
    private func insert(_ value: AttributedString, for key: Key) {
        if cache.count >= capacity, orderHead < order.count {
            cache.removeValue(forKey: order[orderHead])
            orderHead += 1
            if orderHead > capacity {
                order.removeFirst(orderHead)
                orderHead = 0
            }
        }
        cache[key] = value
        order.append(key)
    }

    static func highlight(_ text: String, language: DiffLanguage, isDark: Bool) -> AttributedString {
        let palette = MobileSFTPSyntaxHighlighter.Palette.resolve(isDark: isDark)
        var attributed = AttributedString(text)
        attributed.foregroundColor = palette.plain
        guard language != .plain, !text.isEmpty, text.utf16.count <= DiffSyntaxTokenizer.maxLineLength else {
            return attributed
        }
        for span in DiffSyntaxTokenizer.tokenize(text, language: language) where span.kind != .plain {
            guard let stringRange = span.stringRange(in: text),
                  let lower = AttributedString.Index(stringRange.lowerBound, within: attributed),
                  let upper = AttributedString.Index(stringRange.upperBound, within: attributed),
                  lower < upper else { continue }
            attributed[lower..<upper].foregroundColor = color(for: span.kind, palette: palette)
        }
        return attributed
    }

    private static func color(for kind: DiffTokenKind, palette: MobileSFTPSyntaxHighlighter.Palette) -> Color {
        switch kind {
        case .plain, .punctuation: return palette.plain
        case .keyword: return palette.keyword
        case .type: return palette.type
        case .string: return palette.string
        case .comment: return palette.comment
        case .number: return palette.number
        case .attribute: return palette.attribute
        case .property: return palette.key
        }
    }
}
