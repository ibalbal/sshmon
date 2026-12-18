//
//  TerminalKeyEvent.swift
//  SwiftTerm
//
//  Platform-independent logical key event model for terminal key encoding.
//

import Foundation

public typealias TerminalKeyModifiers = KittyKeyboardModifiers
public typealias TerminalKeyEventType = KittyKeyboardEventType

/// Text-input lifecycle classification for a logical key event.
public enum TerminalKeyTextKind: Sendable, Equatable, Hashable {
    case normal
    case composing
    case imeCommitted
}

/// Platform-independent functional keys supported by VT/xterm and Kitty keyboard encoding.
public enum TerminalFunctionalKey: Sendable, Equatable, Hashable {
    case escape
    case enter
    case tab
    case backspace
    case insert
    case delete
    case up
    case down
    case left
    case right
    case home
    case end
    case pageUp
    case pageDown
    case f1
    case f2
    case f3
    case f4
    case f5
    case f6
    case f7
    case f8
    case f9
    case f10
    case f11
    case f12
    case f13
    case f14
    case f15
    case f16
    case f17
    case f18
    case f19
    case f20
    case f21
    case f22
    case f23
    case f24
    case f25
    case f26
    case f27
    case f28
    case f29
    case f30
    case f31
    case f32
    case f33
    case f34
    case f35
    case menu
    case capsLock
    case scrollLock
    case numLock
    case printScreen
    case pause
    case keypad0
    case keypad1
    case keypad2
    case keypad3
    case keypad4
    case keypad5
    case keypad6
    case keypad7
    case keypad8
    case keypad9
    case keypadDecimal
    case keypadDivide
    case keypadMultiply
    case keypadSubtract
    case keypadAdd
    case keypadEnter
    case keypadEqual
    case keypadSeparator
    case keypadLeft
    case keypadRight
    case keypadUp
    case keypadDown
    case keypadPageUp
    case keypadPageDown
    case keypadHome
    case keypadEnd
    case keypadInsert
    case keypadDelete
    case keypadBegin
    case mediaPlay
    case mediaPause
    case mediaPlayPause
    case mediaReverse
    case mediaStop
    case mediaFastForward
    case mediaRewind
    case mediaTrackNext
    case mediaTrackPrevious
    case mediaRecord
    case volumeDown
    case volumeUp
    case volumeMute
    case leftShift
    case leftControl
    case leftAlt
    case leftSuper
    case leftHyper
    case leftMeta
    case rightShift
    case rightControl
    case rightAlt
    case rightSuper
    case rightHyper
    case rightMeta
    case isoLevel3Shift
    case isoLevel5Shift
}

/// Logical key identity carried by a `TerminalKeyEvent`.
public enum TerminalKey: Sendable, Equatable, Hashable {
    case unicode(UInt32)
    case functional(TerminalFunctionalKey)
    case none
}

/// Platform-independent key event encoded by `Terminal.encode(_:)`.
public struct TerminalKeyEvent: Sendable, Equatable, Hashable {
    public var key: TerminalKey
    public var modifiers: TerminalKeyModifiers
    public var eventType: TerminalKeyEventType
    public var text: String?
    public var shiftedKey: UnicodeScalar?
    public var baseLayoutKey: UnicodeScalar?
    public var textKind: TerminalKeyTextKind
    public var backspaceSendsControlH: Bool

    public var isComposing: Bool {
        textKind == .composing
    }

    public init(
        key: TerminalKey,
        modifiers: TerminalKeyModifiers = [],
        eventType: TerminalKeyEventType = .press,
        text: String? = nil,
        shiftedKey: UnicodeScalar? = nil,
        baseLayoutKey: UnicodeScalar? = nil,
        textKind: TerminalKeyTextKind = .normal,
        backspaceSendsControlH: Bool = false
    ) {
        self.key = key
        self.modifiers = modifiers
        self.eventType = eventType
        self.text = text
        self.shiftedKey = shiftedKey
        self.baseLayoutKey = baseLayoutKey
        self.textKind = textKind
        self.backspaceSendsControlH = backspaceSendsControlH
    }
}
