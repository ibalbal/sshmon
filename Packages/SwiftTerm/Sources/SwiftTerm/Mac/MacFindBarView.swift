//
//  MacFindBarView.swift
//  SwiftTerm
//
//  Native macOS find bar with live "3 / 42" match counter and right-edge scrollbar match tick marks.
//

#if os(macOS)
import AppKit

final class TerminalFindBarView: NSVisualEffectView, NSSearchFieldDelegate {
    var onSearchChanged: ((String) -> Void)?
    var onFindNext: (() -> Void)?
    var onFindPrevious: (() -> Void)?
    var onClose: (() -> Void)?
    var onOptionsChanged: ((SearchOptions) -> Void)?

    private let searchField = NSSearchField()
    private let matchCountLabel = NSTextField(labelWithString: "")
    private let previousButton = NSButton()
    private let nextButton = NSButton()
    private let closeButton = NSButton()
    private let caseSensitiveButton = NSButton(checkboxWithTitle: "Aa", target: nil, action: nil)
    private let regexButton = NSButton(checkboxWithTitle: ".*", target: nil, action: nil)
    private let wholeWordButton = NSButton(checkboxWithTitle: "全词", target: nil, action: nil)

    var searchText: String {
        get { searchField.stringValue }
        set { searchField.stringValue = newValue }
    }

    /// Exposed for UI inspection & unit verification (e.g. `"3 / 42"` or `"0 / 0"`).
    var matchCountText: String {
        matchCountLabel.stringValue
    }

    var options: SearchOptions {
        SearchOptions(
            caseSensitive: caseSensitiveButton.state == .on,
            regex: regexButton.state == .on,
            wholeWord: wholeWordButton.state == .on
        )
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    func focus() {
        window?.makeFirstResponder(searchField)
    }

    func updateMatchStatus(snapshot: SearchMatchSnapshot) {
        guard !snapshot.term.isEmpty else {
            matchCountLabel.stringValue = ""
            matchCountLabel.isHidden = true
            previousButton.isEnabled = false
            nextButton.isEnabled = false
            return
        }
        matchCountLabel.isHidden = false
        if snapshot.totalCount == 0 {
            matchCountLabel.stringValue = "0 / 0"
            matchCountLabel.textColor = NSColor.systemRed.withAlphaComponent(0.85)
            previousButton.isEnabled = false
            nextButton.isEnabled = false
        } else {
            let current = snapshot.activeOneBasedIndex ?? 1
            matchCountLabel.stringValue = "\(current) / \(snapshot.totalCount)"
            matchCountLabel.textColor = .secondaryLabelColor
            previousButton.isEnabled = true
            nextButton.isEnabled = true
        }
    }

    private func setup() {
        wantsLayer = true
        material = .popover
        blendingMode = .withinWindow
        state = .active
        layer?.cornerRadius = 8
        layer?.masksToBounds = true

        searchField.placeholderString = "查找输出…"
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.sendsSearchStringImmediately = true
        searchField.target = self
        searchField.action = #selector(searchFieldAction)
        searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        matchCountLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        matchCountLabel.textColor = .secondaryLabelColor
        matchCountLabel.alignment = .right
        matchCountLabel.lineBreakMode = .byClipping
        matchCountLabel.isHidden = true
        matchCountLabel.setContentHuggingPriority(.required, for: .horizontal)
        matchCountLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        configureButton(previousButton, symbol: "chevron.up", tooltip: "上一个匹配 (⇧⌘G)")
        previousButton.target = self
        previousButton.action = #selector(previousTapped)
        previousButton.isEnabled = false

        configureButton(nextButton, symbol: "chevron.down", tooltip: "下一个匹配 (⌘G)")
        nextButton.target = self
        nextButton.action = #selector(nextTapped)
        nextButton.isEnabled = false

        configureButton(closeButton, symbol: "xmark", tooltip: "关闭查找 (Esc)")
        closeButton.target = self
        closeButton.action = #selector(closeTapped)

        configureOptionButton(caseSensitiveButton, tooltip: "区分大小写")
        configureOptionButton(regexButton, tooltip: "正则表达式")
        configureOptionButton(wholeWordButton, tooltip: "全词匹配")

        let stack = NSStackView(views: [
            searchField,
            matchCountLabel,
            previousButton,
            nextButton,
            caseSensitiveButton,
            regexButton,
            wholeWordButton,
            closeButton
        ])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 180)
        ])
    }

    private func configureButton(_ button: NSButton, symbol: String, tooltip: String) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.bezelStyle = .texturedRounded
        button.setButtonType(.momentaryPushIn)
        button.controlSize = .small
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.toolTip = tooltip
    }

    private func configureOptionButton(_ button: NSButton, tooltip: String) {
        button.setButtonType(.switch)
        button.controlSize = .small
        button.font = NSFont.systemFont(ofSize: 11)
        button.toolTip = tooltip
        button.target = self
        button.action = #selector(optionChanged)
    }

    @objc private func searchFieldAction() {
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
        onOptionsChanged?(options)
    }

    func controlTextDidChange(_ obj: Notification) {
        onSearchChanged?(searchField.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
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

/// Hit-test-transparent overlay along the right scroller edge rendering proportional tick marks
/// for every match in the scrollback + active screen (shared identically across Metal and CoreGraphics).
final class TerminalSearchTickBarView: NSView {
    private(set) var tickRows: [Int] = []
    private(set) var activeRow: Int?
    private(set) var totalBufferLines: Int = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        isHidden = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        isHidden = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func update(snapshot: SearchMatchSnapshot, totalLines: Int) {
        guard !snapshot.matches.isEmpty, totalLines > 0 else {
            if !isHidden || !tickRows.isEmpty {
                tickRows = []
                activeRow = nil
                totalBufferLines = 0
                isHidden = true
            }
            return
        }

        // Deduplicate rows while preserving ascending order so 4,000 matches draw in <= ~200 crisp ticks.
        var deduped: [Int] = []
        deduped.reserveCapacity(min(snapshot.matches.count, 256))
        var lastRow = -1
        for m in snapshot.matches where m.row != lastRow {
            deduped.append(m.row)
            lastRow = m.row
        }
        let nextActiveRow = snapshot.activeMatchIndex.flatMap { idx in
            (idx >= 0 && idx < snapshot.matches.count) ? snapshot.matches[idx].row : nil
        }

        if tickRows != deduped || activeRow != nextActiveRow || totalBufferLines != totalLines || isHidden {
            tickRows = deduped
            activeRow = nextActiveRow
            totalBufferLines = totalLines
            isHidden = false
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !tickRows.isEmpty, totalBufferLines > 0, bounds.height > 4,
              let ctx = NSGraphicsContext.current?.cgContext else {
            return
        }
        let h = bounds.height
        let w = bounds.width
        let denom = CGFloat(max(1, totalBufferLines))
        let verticalPad: CGFloat = 2.0
        let trackH = max(1, h - verticalPad * 2)

        ctx.saveGState()
        ctx.setFillColor(NSColor(srgbRed: 0.96, green: 0.75, blue: 0.18, alpha: 0.78).cgColor)
        var lastQuantizedY: Int = Int.min
        for row in tickRows where row != activeRow {
            let norm = min(1.0, max(0.0, (CGFloat(row) + 0.5) / denom))
            let y = verticalPad + trackH * (1.0 - norm)
            let qy = Int((y * 0.5).rounded())
            if qy == lastQuantizedY { continue }
            lastQuantizedY = qy
            let tickRect = CGRect(x: max(0, w - 5), y: round(y) - 1, width: min(5, w), height: 2)
            ctx.fill(tickRect)
        }

        if let activeRow {
            let norm = min(1.0, max(0.0, (CGFloat(activeRow) + 0.5) / denom))
            let y = verticalPad + trackH * (1.0 - norm)
            ctx.setFillColor(NSColor(srgbRed: 1.00, green: 0.55, blue: 0.08, alpha: 0.98).cgColor)
            let activeRect = CGRect(x: 0, y: round(y) - 1.5, width: w, height: 3)
            ctx.fill(activeRect)
        }
        ctx.restoreGState()
    }
}
#endif
