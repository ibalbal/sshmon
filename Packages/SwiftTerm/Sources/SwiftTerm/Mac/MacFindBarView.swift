//
//  MacFindBarView.swift
//  SwiftTerm
//
//  Native macOS find bar and scrollbar match tick overlay driven exclusively by
//  immutable `TerminalSearchQuery` and `TerminalSearchSummary` (P2-00 §13.3).
//

#if os(macOS)
import AppKit
import QuartzCore

@MainActor
public final class TerminalFindBarView: NSVisualEffectView, NSSearchFieldDelegate {
    public var onQueryChanged: ((TerminalSearchQuery?) -> Void)?
    public var onFindNext: (() -> Void)?
    public var onFindPrevious: (() -> Void)?
    public var onClose: (() -> Void)?

    private let searchField = NSSearchField()
    private let matchCountLabel = NSTextField(labelWithString: "")
    private let previousButton = NSButton()
    private let nextButton = NSButton()
    private let closeButton = NSButton()
    private let caseSensitiveButton = NSButton(checkboxWithTitle: "Aa", target: nil, action: nil)
    private let wholeWordButton = NSButton(checkboxWithTitle: "全词", target: nil, action: nil)
    private let regexButton = NSButton(checkboxWithTitle: ".*", target: nil, action: nil)
    private var accessibilityPreferences: TerminalAccessibilityPreferences = .default

    public private(set) var currentSummary = TerminalSearchSummary(
        generation: 0,
        matchCount: 0,
        currentIndex: nil,
        truncated: false,
        status: .cleared
    )

    public var searchText: String {
        get { searchField.stringValue }
        set { searchField.stringValue = newValue }
    }

    public var isWholeWordEnabled: Bool {
        wholeWordButton.state == .on
    }

    public var currentQuery: TerminalSearchQuery? {
        let text = searchField.stringValue
        guard !text.isEmpty else { return nil }
        return TerminalSearchQuery(
            text: text,
            caseSensitive: caseSensitiveButton.state == .on,
            isRegex: regexButton.state == .on,
            wholeWord: wholeWordButton.state == .on
        )
    }

    /// Exposed for accessibility and unit verification (e.g. `"1 / 12"`, `"1 / 10,000+"`, `"0 / 0"`, `"无效正则"`).
    public var matchCountText: String {
        matchCountLabel.stringValue
    }

    public var isNavigationEnabled: Bool {
        previousButton.isEnabled && nextButton.isEnabled
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    public func focus() {
        window?.makeFirstResponder(searchField)
    }

    public func setQuery(_ query: TerminalSearchQuery?, emit: Bool = false) {
        if let query {
            searchField.stringValue = query.text
            caseSensitiveButton.state = query.caseSensitive ? .on : .off
            wholeWordButton.state = query.wholeWord ? .on : .off
            regexButton.state = query.isRegex ? .on : .off
        } else {
            searchField.stringValue = ""
            caseSensitiveButton.state = .off
            wholeWordButton.state = .off
            regexButton.state = .off
        }
        if emit {
            onQueryChanged?(currentQuery)
        }
    }

    public func updateSearchSummary(_ summary: TerminalSearchSummary) {
        if summary.status == .superseded {
            return
        }
        currentSummary = summary
        let highContrast = accessibilityPreferences.increasedContrast
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let normalCountColor: NSColor = highContrast ? .labelColor : .secondaryLabelColor

        switch summary.status {
        case .cleared:
            matchCountLabel.stringValue = ""
            matchCountLabel.isHidden = true
            previousButton.isEnabled = false
            nextButton.isEnabled = false
            searchField.setAccessibilityHelp("输入要查找的终端文本")

        case .superseded:
            break

        case .stale:
            matchCountLabel.isHidden = false
            matchCountLabel.stringValue = "结果已过期"
            matchCountLabel.textColor = normalCountColor
            previousButton.isEnabled = false
            nextButton.isEnabled = false
            searchField.setAccessibilityHelp("缓冲区已变更，请重新查找")

        case .invalidRegex:
            matchCountLabel.isHidden = false
            matchCountLabel.stringValue = "无效正则"
            matchCountLabel.textColor = .systemRed
            previousButton.isEnabled = false
            nextButton.isEnabled = false
            searchField.setAccessibilityHelp("正则表达式语法无效")

        case .noMatches:
            matchCountLabel.isHidden = false
            matchCountLabel.stringValue = "0 / 0"
            matchCountLabel.textColor = .systemRed
            previousButton.isEnabled = false
            nextButton.isEnabled = false
            searchField.setAccessibilityHelp("未找到匹配项")

        case .ready:
            matchCountLabel.isHidden = false
            if summary.matchCount <= 0 {
                matchCountLabel.stringValue = "0 / 0"
                matchCountLabel.textColor = .systemRed
                previousButton.isEnabled = false
                nextButton.isEnabled = false
                searchField.setAccessibilityHelp("未找到匹配项")
            } else {
                let current = (summary.currentIndex ?? 0) + 1
                let totalFormatted = Self.formatMatchCount(summary.matchCount)
                let suffix = summary.truncated ? "+" : ""
                matchCountLabel.stringValue = "\(Self.formatMatchCount(current)) / \(totalFormatted)\(suffix)"
                matchCountLabel.textColor = normalCountColor
                previousButton.isEnabled = true
                nextButton.isEnabled = true
                searchField.setAccessibilityHelp("共找到 \(totalFormatted)\(suffix) 处匹配")
            }
        }
    }

    public func applyAccessibility(_ preferences: TerminalAccessibilityPreferences) {
        accessibilityPreferences = preferences
        let reduceTransparency = preferences.reduceTransparency
            || NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let increaseContrast = preferences.increasedContrast
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if reduceTransparency {
            state = .inactive
            layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        } else {
            state = .active
            layer?.backgroundColor = nil
        }
        layer?.borderWidth = (reduceTransparency || increaseContrast) ? 1.0 : 0.5
        layer?.borderColor = (increaseContrast ? NSColor.labelColor.withAlphaComponent(0.35) : NSColor.separatorColor).cgColor
        CATransaction.commit()

        updateSearchSummary(currentSummary)
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAccessibility(accessibilityPreferences)
    }

    private static func formatMatchCount(_ count: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "en_US")
        formatter.usesGroupingSeparator = true
        return formatter.string(from: NSNumber(value: count)) ?? "\(count)"
    }

    private func setup() {
        wantsLayer = true
        material = .popover
        blendingMode = .withinWindow
        state = .active
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        CATransaction.commit()

        searchField.placeholderString = "查找输出…"
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
        // Text edits already emit a query via controlTextDidChange. Only Return navigates.
        searchField.setAccessibilityLabel("查找终端输出")
        searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        matchCountLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        matchCountLabel.textColor = .secondaryLabelColor
        matchCountLabel.alignment = .right
        matchCountLabel.lineBreakMode = .byClipping
        matchCountLabel.isHidden = true
        matchCountLabel.setAccessibilityRole(.staticText)
        matchCountLabel.setContentHuggingPriority(.required, for: .horizontal)
        matchCountLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        configureButton(previousButton, symbol: "chevron.up", label: "上一个匹配", tooltip: "上一个匹配 (⇧⌘G)")
        previousButton.target = self
        previousButton.action = #selector(previousTapped)
        previousButton.isEnabled = false

        configureButton(nextButton, symbol: "chevron.down", label: "下一个匹配", tooltip: "下一个匹配 (⌘G)")
        nextButton.target = self
        nextButton.action = #selector(nextTapped)
        nextButton.isEnabled = false

        configureButton(closeButton, symbol: "xmark", label: "关闭查找", tooltip: "关闭查找 (Esc)")
        closeButton.target = self
        closeButton.action = #selector(closeTapped)

        configureOptionButton(caseSensitiveButton, label: "区分大小写", tooltip: "区分大小写")
        configureOptionButton(wholeWordButton, label: "全词匹配", tooltip: "全词匹配")
        configureOptionButton(regexButton, label: "正则表达式", tooltip: "正则表达式")

        let stack = NSStackView(views: [
            searchField,
            matchCountLabel,
            previousButton,
            nextButton,
            caseSensitiveButton,
            wholeWordButton,
            regexButton,
            closeButton
        ])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(stack)
        let preferredWidth = searchField.widthAnchor.constraint(equalToConstant: 180)
        preferredWidth.priority = .defaultHigh
        preferredWidth.isActive = true

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),

            previousButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 24),
            previousButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 24),
            nextButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 24),
            nextButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 24),
            closeButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 24),
            closeButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 24)
        ])
        applyAccessibility(accessibilityPreferences)
    }

    private func configureButton(_ button: NSButton, symbol: String, label: String, tooltip: String) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.bezelStyle = .texturedRounded
        button.setButtonType(.momentaryPushIn)
        button.controlSize = .regular
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        button.setAccessibilityLabel(label)
        button.toolTip = tooltip
    }

    private func configureOptionButton(_ button: NSButton, label: String, tooltip: String) {
        button.setButtonType(.switch)
        button.controlSize = .small
        button.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        button.setAccessibilityLabel(label)
        button.toolTip = tooltip
        button.target = self
        button.action = #selector(optionChanged)
    }

    private func searchFieldAction() {
        if let event = NSApp.currentEvent, event.modifierFlags.contains(.shift) {
            onFindPrevious?()
        } else {
            onFindNext?()
        }
    }

    @objc private func previousTapped() {
        onFindPrevious?()
    }

    @objc private func nextTapped() {
        onFindNext?()
    }

    @objc private func closeTapped() {
        onClose?()
    }

    @objc private func optionChanged() {
        onQueryChanged?(currentQuery)
    }

    public func controlTextDidChange(_ obj: Notification) {
        _ = obj
        onQueryChanged?(currentQuery)
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        _ = (control, textView)
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            onClose?()
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            searchFieldAction()
            return true
        }
        return false
    }
}

/// Non-interactive right-edge scrollbar overlay rendering match row tick marks derived
/// exclusively from `TerminalSearchSummary.matchRows` and `TerminalSearchSummary.totalRows`.
@MainActor
public final class TerminalSearchTickBarView: NSView {
    /// Sorted unique matching absolute row indices currently displayed as ticks.
    public private(set) var tickRows: [Int] = []
    /// Absolute row index of the currently active match, if any.
    public private(set) var activeRow: Int?
    /// Total buffer line count used to normalize tick vertical positions.
    public private(set) var totalRows: Int = 1
    private var increasedContrast: Bool = false

    public override var isFlipped: Bool { true }
    public override var isOpaque: Bool { false }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        wantsLayer = true
        isHidden = true
        setAccessibilityElement(false)
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        _ = point
        return nil
    }

    public func applyAccessibility(_ preferences: TerminalAccessibilityPreferences) {
        increasedContrast = preferences.increasedContrast
        needsDisplay = true
    }

    public func update(summary: TerminalSearchSummary, fallbackTotalRows: Int = 0) {
        guard summary.status == .ready, !summary.matchRows.isEmpty else {
            let changed = !tickRows.isEmpty || activeRow != nil || !isHidden
            tickRows = []
            activeRow = nil
            totalRows = max(1, fallbackTotalRows)
            isHidden = true
            if changed {
                needsDisplay = true
            }
            return
        }

        // `matchRows` is ordered in non-decreasing document order; deduplicate in one O(N) pass.
        var uniqueRows: [Int] = []
        uniqueRows.reserveCapacity(min(summary.matchRows.count, 512))
        var previousRow: Int?
        for row in summary.matchRows {
            if row != previousRow {
                uniqueRows.append(row)
                previousRow = row
            }
        }

        let resolvedActiveRow: Int? = summary.currentIndex.flatMap { idx in
            summary.matchRows.indices.contains(idx) ? summary.matchRows[idx] : nil
        }
        let maxMatchedRow = (uniqueRows.last ?? 0) + 1
        let resolvedTotalRows = max(summary.totalRows, maxMatchedRow, fallbackTotalRows, 1)

        let changed = tickRows != uniqueRows
            || activeRow != resolvedActiveRow
            || totalRows != resolvedTotalRows
            || isHidden
        tickRows = uniqueRows
        activeRow = resolvedActiveRow
        totalRows = resolvedTotalRows
        isHidden = uniqueRows.isEmpty
        if changed {
            needsDisplay = true
        }
    }

    public override func draw(_ dirtyRect: NSRect) {
        _ = dirtyRect
        guard !tickRows.isEmpty, bounds.height > 2, bounds.width > 0 else { return }

        let denom = CGFloat(max(1, totalRows))
        let highContrast = increasedContrast
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast

        let inactiveColor = NSColor.systemYellow.withAlphaComponent(highContrast ? 0.90 : 0.65)
        let activeColor = NSColor.systemOrange.withAlphaComponent(highContrast ? 1.0 : 0.95)

        let tickX: CGFloat = 1.0
        let tickWidth = max(2.0, bounds.width - 2.0)
        let minY: CGFloat = 2.0
        let maxY = max(minY, bounds.height - 4.0)
        let trackHeight = max(1.0, maxY - minY)

        inactiveColor.setFill()
        var lastDrawnY: CGFloat = -.greatestFiniteMagnitude
        for row in tickRows {
            if row == activeRow { continue }
            let fraction = min(1.0, max(0.0, (CGFloat(row) + 0.5) / denom))
            let y = (minY + fraction * trackHeight).rounded()
            if y - lastDrawnY < 1.5 { continue }
            lastDrawnY = y
            let rect = NSRect(x: tickX, y: y, width: tickWidth, height: 2.0)
            NSBezierPath(roundedRect: rect, xRadius: 1.0, yRadius: 1.0).fill()
        }

        if let active = activeRow {
            activeColor.setFill()
            let fraction = min(1.0, max(0.0, (CGFloat(active) + 0.5) / denom))
            let y = min(maxY - 1.0, max(minY, (minY + fraction * trackHeight).rounded() - 0.5))
            let rect = NSRect(x: 0.5, y: y, width: max(3.0, bounds.width - 1.0), height: 3.0)
            NSBezierPath(roundedRect: rect, xRadius: 1.5, yRadius: 1.5).fill()
        }
    }
}
#endif
