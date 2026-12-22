//
//  TerminalMouseEvent.swift
//  SwiftTerm
//
//  Platform-independent logical mouse event model for terminal mouse reporting.
//

import Foundation

public typealias TerminalMouseModifiers = TerminalKeyModifiers

/// Logical mouse action reported to the remote terminal when mouse tracking is active.
public enum TerminalMouseAction: Sendable, Equatable, Hashable {
    case press
    case release
    case drag
    case move
    case wheelUp
    case wheelDown
}

/// Logical mouse button associated with a `TerminalMouseEvent`.
public enum TerminalMouseButton: Sendable, Equatable, Hashable {
    case left
    case middle
    case right
    case none
}

/// Platform-independent mouse event encoded by `Terminal.encode(_:)`.
/// `col` and `row` are 0-based viewport cell coordinates; optional `pixelX` and `pixelY`
/// carry pixel coordinates for SGR-Pixel (DECSET 1016) reporting.
public struct TerminalMouseEvent: Sendable, Equatable, Hashable {
    public var action: TerminalMouseAction
    public var button: TerminalMouseButton
    public var col: Int
    public var row: Int
    public var modifiers: TerminalMouseModifiers
    public var pixelX: Int?
    public var pixelY: Int?

    public init(
        action: TerminalMouseAction,
        button: TerminalMouseButton = .left,
        col: Int,
        row: Int,
        modifiers: TerminalMouseModifiers = [],
        pixelX: Int? = nil,
        pixelY: Int? = nil
    ) {
        self.action = action
        self.button = button
        self.col = col
        self.row = row
        self.modifiers = modifiers
        self.pixelX = pixelX
        self.pixelY = pixelY
    }
}
