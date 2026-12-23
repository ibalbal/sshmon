#if os(macOS)
import AppKit
import Foundation

extension MacTerminalSurfaceView {
    // MARK: - Search Summary, Find Bar & Scrollbar Tick Bar Hosting (Zero Animation)

    public func updateSearchSummary(_ summary: TerminalSearchSummary) {
        if summary.status == .superseded {
            return
        }
        currentSearchSummary = summary
        findBarView?.updateSearchSummary(summary)
        let fallbackTotalRows = latestPresentedSnapshot.map { $0.viewportStartLine + $0.layout.rows }
            ?? presentationState.layout.layout.rows
        if summary.status == .ready && !summary.matchRows.isEmpty {
            let tickBar = ensureSearchTickBar()
            tickBar.update(summary: summary, fallbackTotalRows: fallbackTotalRows)
        } else {
            searchTickBarView?.update(summary: summary, fallbackTotalRows: fallbackTotalRows)
        }
    }

    public func showFindBar(focusField: Bool = true) {
        let tickBar = ensureSearchTickBar()
        let bar: TerminalFindBarView
        if let existing = findBarView {
            bar = existing
        } else {
            let created = TerminalFindBarView(frame: .zero)
            created.translatesAutoresizingMaskIntoConstraints = false
            created.applyAccessibility(presentationState.accessibility)
            created.onQueryChanged = { [weak self] query in
                guard let self else { return }
                self.eventDelegate?.terminalView(self, didRequestSearch: query)
            }
            created.onFindNext = { [weak self] in
                self?.findNextMatch()
            }
            created.onFindPrevious = { [weak self] in
                self?.findPreviousMatch()
            }
            created.onClose = { [weak self] in
                self?.hideFindBar()
            }
            addSubview(created, positioned: .above, relativeTo: tickBar)
            let constraints = [
                created.topAnchor.constraint(equalTo: topAnchor, constant: 8),
                created.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
                created.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 10)
            ]
            NSLayoutConstraint.activate(constraints)
            findBarConstraints = constraints
            findBarView = created
            bar = created
        }
        bar.isHidden = false
        bar.updateSearchSummary(currentSearchSummary)
        needsLayout = true
        layoutSubtreeIfNeeded()
        let fallbackTotalRows = latestPresentedSnapshot.map { $0.viewportStartLine + $0.layout.rows }
            ?? presentationState.layout.layout.rows
        tickBar.update(summary: currentSearchSummary, fallbackTotalRows: fallbackTotalRows)
        if let query = bar.currentQuery {
            eventDelegate?.terminalView(self, didRequestSearch: query)
        }
        if focusField {
            bar.focus()
        }
    }

    public func hideFindBar() {
        guard let bar = findBarView else { return }
        bar.isHidden = true
        needsLayout = true
        layoutSubtreeIfNeeded()
        updateSearchSummary(
            TerminalSearchSummary(
                generation: 0,
                matchCount: 0,
                currentIndex: nil,
                truncated: false,
                status: .cleared
            )
        )
        eventDelegate?.terminalView(self, didRequestSearch: nil)
        // The embedding terminal owns keyboard input. The surface only draws its grid.
        window?.makeFirstResponder(eventDelegate as? NSResponder ?? self)
    }

    public func findNextMatch() {
        eventDelegate?.terminalView(self, didRequestMoveSearch: .next, generation: currentSearchSummary.generation)
    }

    public func findPreviousMatch() {
        eventDelegate?.terminalView(self, didRequestMoveSearch: .previous, generation: currentSearchSummary.generation)
    }

    @discardableResult
    func ensureSearchTickBar() -> TerminalSearchTickBarView {
        if let existing = searchTickBarView {
            return existing
        }
        let created = TerminalSearchTickBarView(frame: .zero)
        created.translatesAutoresizingMaskIntoConstraints = false
        created.applyAccessibility(presentationState.accessibility)
        if let findBar = findBarView {
            addSubview(created, positioned: .below, relativeTo: findBar)
        } else if let metalBacking = metalBackingView {
            addSubview(created, positioned: .above, relativeTo: metalBacking)
        } else {
            addSubview(created)
        }
        let constraints = [
            created.topAnchor.constraint(equalTo: topAnchor),
            created.bottomAnchor.constraint(equalTo: bottomAnchor),
            created.trailingAnchor.constraint(equalTo: trailingAnchor),
            created.widthAnchor.constraint(equalToConstant: 8)
        ]
        NSLayoutConstraint.activate(constraints)
        searchTickBarConstraints = constraints
        searchTickBarView = created
        return created
    }
}
#endif
