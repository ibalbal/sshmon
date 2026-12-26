import CoreGraphics
import Foundation

public enum MonitorDockEdge: String, CaseIterable, Codable, Sendable {
    case left
    case right
}

public struct MonitorDockPreferences: Codable, Equatable, Sendable {
    public var edge: MonitorDockEdge = .right
    public var expanded = true
    public var carouselEnabled = true
    public var carouselInterval: Double = 5
    public var hoverPreview = false
    public var selectedHostID: UUID?
    public var favorites: Set<UUID> = []
    public var rotationExcluded: Set<UUID> = []
    public var order: [UUID] = []
    public init() {}
    enum CodingKeys: CodingKey { case edge, expanded, carouselEnabled, carouselInterval, hoverPreview, selectedHostID, favorites, rotationExcluded, order }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        edge = (try? c.decode(MonitorDockEdge.self, forKey: .edge)) ?? .right
        expanded = try c.decodeIfPresent(Bool.self, forKey: .expanded) ?? true
        carouselEnabled = try c.decodeIfPresent(Bool.self, forKey: .carouselEnabled) ?? true
        let interval = try c.decodeIfPresent(Double.self, forKey: .carouselInterval) ?? 5
        carouselInterval = interval.isFinite ? min(60, max(2, interval)) : 5
        // A saved floating dock did not distinguish opening the drawer from previewing a row.
        hoverPreview = c.contains(.edge) ? (try c.decodeIfPresent(Bool.self, forKey: .hoverPreview) ?? false) : false
        selectedHostID = try c.decodeIfPresent(UUID.self, forKey: .selectedHostID)
        favorites = try c.decodeIfPresent(Set<UUID>.self, forKey: .favorites) ?? []
        rotationExcluded = try c.decodeIfPresent(Set<UUID>.self, forKey: .rotationExcluded) ?? []
        order = try c.decodeIfPresent([UUID].self, forKey: .order) ?? []
    }
    public mutating func sanitize() {
        carouselInterval = carouselInterval.isFinite ? min(60, max(2, carouselInterval)) : 5
        var seen = Set<UUID>(); order = order.filter { seen.insert($0).inserted }
    }
    public func orderedIDs(_ ids: [UUID]) -> [UUID] {
        let known = Set(ids)
        var seen = Set<UUID>()
        let base = (order + ids).filter { known.contains($0) && seen.insert($0).inserted }
        return base.filter { favorites.contains($0) } + base.filter { !favorites.contains($0) }
    }
}

/// Deterministic interaction policy. Times are monotonic uptime, not wall-clock.
public struct MonitorDockInteraction: Equatable, Sendable {
    public private(set) var currentID: UUID?
    public private(set) var previewID: UUID?
    public private(set) var held = false
    public private(set) var overDock = false
    public private(set) var overPreview = false
    public private(set) var menuOpen = false
    public private(set) var dragging = false
    public private(set) var terminalExpanded = false
    public private(set) var sftpExpanded = false
    public private(set) var terminalInputFocused = false
    public private(set) var lastAdvance: TimeInterval = 0
    private var pendingHover: UUID?
    private var hoverDue: TimeInterval?
    private var closeDue: TimeInterval?
    public var workspaceExpanded: Bool { terminalExpanded || sftpExpanded }
    public init() {}

    public mutating func synchronize(ids: [UUID], preferred: UUID?, now: TimeInterval) {
        if currentID.map({ !ids.contains($0) }) ?? true {
            currentID = preferred.flatMap { ids.contains($0) ? $0 : nil } ?? ids.first
            lastAdvance = now
        }
        if let id = previewID, !ids.contains(id) { dismiss(now: now) }
        if let id = pendingHover, !ids.contains(id) { pendingHover = nil; hoverDue = nil }
    }
    public mutating func choose(_ id: UUID, hold: Bool, now: TimeInterval) {
        currentID = id; lastAdvance = now
        if hold { previewID = id; held = true; terminalInputFocused = false; pendingHover = nil; hoverDue = nil; closeDue = nil }
    }
    public mutating func step(_ delta: Int, ids: [UUID], now: TimeInterval) {
        guard !ids.isEmpty else { return }
        let index = currentID.flatMap { ids.firstIndex(of: $0) } ?? (delta > 0 ? -1 : 0)
        currentID = ids[((index + delta) % ids.count + ids.count) % ids.count]
        if previewID != nil { previewID = currentID }
        terminalInputFocused = false
        pendingHover = nil; hoverDue = nil; closeDue = nil; lastAdvance = now
    }
    public mutating func hover(_ id: UUID, entered: Bool, now: TimeInterval, delay: TimeInterval = 0.25) {
        guard (!held || workspaceExpanded), !terminalInputFocused, !dragging else { return }
        if entered {
            if previewID == id { closeDue = nil; return }
            pendingHover = id; hoverDue = now + delay; closeDue = nil
        } else if pendingHover == id { pendingHover = nil; hoverDue = nil }
    }
    public mutating func pointer(dock: Bool? = nil, preview: Bool? = nil, now: TimeInterval) {
        if let dock { overDock = dock; if !dock { pendingHover = nil; hoverDue = nil } }
        if let preview { overPreview = preview }
        lastAdvance = now
        if overDock || overPreview || workspaceExpanded { closeDue = nil }
        else if !held && !menuOpen && previewID != nil { closeDue = now + 0.35 }
    }
    public mutating func setMenuOpen(_ value: Bool, now: TimeInterval) {
        menuOpen = value; lastAdvance = now
        if value || workspaceExpanded { closeDue = nil }
        else if !overDock && !overPreview && !held && previewID != nil { closeDue = now + 0.35 }
    }
    public mutating func setDragging(_ value: Bool, now: TimeInterval, dismissPreview: Bool = true) {
        dragging = value; lastAdvance = now
        if value {
            pendingHover = nil; hoverDue = nil; closeDue = nil
            if dismissPreview { dismiss(now: now) }
        }
    }
    public mutating func dismiss(now: TimeInterval) {
        previewID = nil; held = false; overPreview = false
        terminalExpanded = false; sftpExpanded = false; terminalInputFocused = false
        pendingHover = nil; hoverDue = nil; closeDue = nil; lastAdvance = now
    }
    public mutating func resetClock(now: TimeInterval) { lastAdvance = now }
    public mutating func setTerminalExpanded(_ value: Bool, now: TimeInterval) {
        guard previewID != nil, terminalExpanded != value else { return }
        terminalExpanded = value; terminalInputFocused = false
        if value { held = true }
        pendingHover = nil; hoverDue = nil; closeDue = nil; lastAdvance = now
    }
    public mutating func setSFTPExpanded(_ value: Bool, now: TimeInterval) {
        guard previewID != nil, sftpExpanded != value else { return }
        sftpExpanded = value
        if value { held = true }
        pendingHover = nil; hoverDue = nil; closeDue = nil; lastAdvance = now
    }
    public mutating func setTerminalInputFocused(_ value: Bool, now: TimeInterval) {
        let focused = terminalExpanded && value
        guard terminalInputFocused != focused else { return }
        terminalInputFocused = focused; lastAdvance = now
        if focused { pendingHover = nil; hoverDue = nil }
    }
    private var canFireHover: Bool {
        pendingHover != nil && (!held || workspaceExpanded) && !terminalInputFocused && !dragging && !menuOpen
    }
    private var canFireClose: Bool {
        !overDock && !overPreview && !held && !workspaceExpanded && !menuOpen
    }
    public var paused: Bool { overDock || overPreview || held || menuOpen || dragging }
    public var hasPendingTransition: Bool { nextTransitionTime != nil }
    public var nextTransitionTime: TimeInterval? {
        let activeHover = canFireHover ? hoverDue : nil
        let activeClose = canFireClose ? closeDue : nil
        switch (activeHover, activeClose) {
        case let (hover?, close?): return min(hover, close)
        case let (hover?, nil): return hover
        case let (nil, close?): return close
        case (nil, nil): return nil
        }
    }
    public mutating func tick(ids: [UUID], preferences: MonitorDockPreferences, now: TimeInterval) {
        if !preferences.hoverPreview { pendingHover = nil; hoverDue = nil; if !held { previewID = nil } }
        if canFireHover, let due = hoverDue, now >= due, let id = pendingHover {
            if ids.contains(id) { previewID = id }
            pendingHover = nil; hoverDue = nil
        }
        if canFireClose, let due = closeDue, now >= due {
            dismiss(now: now)
        }
        let rotation = ids.filter { !preferences.rotationExcluded.contains($0) }
        guard !preferences.expanded, preferences.carouselEnabled, !paused, rotation.count > 1,
              now - lastAdvance >= preferences.carouselInterval else { return }
        step(1, ids: rotation, now: now)
    }
}

public enum MonitorDockLayout {
    public static func size(expanded: Bool, hostCount: Int, screen: CGSize) -> CGSize {
        let width = expanded ? 284.0 : 252.0
        let height = expanded ? min(600, max(240, 162 + Double(hostCount) * 59)) : 40
        return CGSize(width: min(width, max(1, screen.width)), height: min(height, max(1, screen.height - 32)))
    }
    public static func previewFrame(anchor: CGRect, size: CGSize, screens: [CGRect]) -> CGRect {
        guard let first = screens.first else { return CGRect(origin: anchor.origin, size: size) }
        let screen = screens.max { area(anchor, $0) < area(anchor, $1) } ?? first
        let width = min(size.width, screen.width), height = min(size.height, screen.height)
        let gap: CGFloat = 8
        let spaceAbove = screen.maxY - anchor.maxY - gap
        let spaceBelow = anchor.minY - screen.minY - gap
        let spaceRight = screen.maxX - anchor.maxX - gap
        let spaceLeft = anchor.minX - screen.minX - gap

        // Prefer above or below the dock first; fall back to left or right when vertical space is tight.
        let alignedX = anchor.midX >= screen.midX ? anchor.maxX - width : anchor.minX
        let frame: CGRect
        if spaceAbove >= height || spaceBelow >= height {
            let placeAbove = spaceAbove >= height && (spaceBelow < height || spaceAbove >= spaceBelow)
            let y = placeAbove ? anchor.maxY + gap : anchor.minY - height - gap
            frame = CGRect(x: alignedX, y: y, width: width, height: height)
        } else if spaceRight >= width || spaceLeft >= width {
            let placeRight = spaceRight >= width && (spaceLeft < width || spaceRight >= spaceLeft)
            let x = placeRight ? anchor.maxX + gap : anchor.minX - width - gap
            frame = CGRect(x: x, y: anchor.maxY - height, width: width, height: height)
        } else {
            let bestVertical = max(spaceAbove, spaceBelow)
            let bestHorizontal = max(spaceLeft, spaceRight)
            if bestVertical >= bestHorizontal {
                let y = spaceAbove >= spaceBelow ? anchor.maxY + gap : anchor.minY - height - gap
                frame = CGRect(x: alignedX, y: y, width: width, height: height)
            } else {
                let x = spaceRight >= spaceLeft ? anchor.maxX + gap : anchor.minX - width - gap
                frame = CGRect(x: x, y: anchor.maxY - height, width: width, height: height)
            }
        }
        return PanelLayout.clampedFrame(frame, visibleFrames: [screen], minimumSize: CGSize(width: 1, height: 1))
    }
    private static func area(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let overlap = lhs.intersection(rhs); return overlap.isNull ? 0 : overlap.width * overlap.height
    }
}
