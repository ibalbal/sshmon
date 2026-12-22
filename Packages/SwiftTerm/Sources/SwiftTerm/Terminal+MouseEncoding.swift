//
//  Terminal+MouseEncoding.swift
//  SwiftTerm
//
//  Platform-independent mouse reporting encoder on Terminal.
//

import Foundation

extension Terminal {
    /// Encodes a logical mouse event according to the terminal's live mouse tracking mode
    /// (`mouseMode`) and protocol encoding (`mouseProtocol`).
    /// Returns an empty array when the active mouse mode does not accept the event.
    public func encode(_ mouse: TerminalMouseEvent) -> [UInt8] {
        guard mouseMode != .off else { return [] }

        let col = max(0, mouse.col)
        let row = max(0, mouse.row)
        let px = max(0, mouse.pixelX ?? col)
        let py = max(0, mouse.pixelY ?? row)
        let shift = mouse.modifiers.contains(.shift)
        let meta = !mouse.modifiers.isDisjoint(with: [.alt, .meta])
        let ctrl = mouse.modifiers.contains(.ctrl)

        let buttonFlags: Int
        let isRelease: Bool
        switch mouse.action {
        case .press:
            guard let button = Self.mouseButtonNumber(mouse.button) else { return [] }
            buttonFlags = encodeButton(button: button, release: false, shift: shift, meta: meta, control: ctrl)
            isRelease = false
        case .release:
            guard mouseMode != .x10, let button = Self.mouseButtonNumber(mouse.button) else { return [] }
            buttonFlags = encodeButton(button: button, release: false, shift: shift, meta: meta, control: ctrl)
            isRelease = true
        case .drag:
            guard mouseMode.sendButtonTracking(), let button = Self.mouseButtonNumber(mouse.button) else { return [] }
            buttonFlags = encodeButton(button: button, release: false, shift: shift, meta: meta, control: ctrl) + 32
            isRelease = false
        case .move:
            guard mouseMode.sendMotionEvent() else { return [] }
            buttonFlags = encodeButton(button: 0, release: true, shift: shift, meta: meta, control: ctrl) + 32
            isRelease = false
        case .wheelUp:
            buttonFlags = encodeButton(button: 4, release: false, shift: shift, meta: meta, control: ctrl)
            isRelease = false
        case .wheelDown:
            buttonFlags = encodeButton(button: 5, release: false, shift: shift, meta: meta, control: ctrl)
            isRelease = false
        }

        return encodeMouseEvent(
            buttonFlags: buttonFlags,
            isRelease: isRelease,
            x: col,
            y: row,
            pixelX: px,
            pixelY: py
        )
    }

    private static func mouseButtonNumber(_ button: TerminalMouseButton) -> Int? {
        switch button {
        case .left: return 0
        case .middle: return 1
        case .right: return 2
        case .none: return nil
        }
    }
}
