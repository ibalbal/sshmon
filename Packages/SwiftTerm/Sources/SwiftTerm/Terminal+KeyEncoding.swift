//
//  Terminal+KeyEncoding.swift
//  SwiftTerm
//
//  Platform-independent key encoding entry point on Terminal.
//

import Foundation

extension Terminal {
    /// Encodes a logical key event according to the terminal's current keyboard modes.
    public func encode(_ key: TerminalKeyEvent) -> [UInt8] {
        let encoder = KittyKeyboardEncoder(
            flags: keyboardEnhancementFlags,
            applicationCursor: applicationCursor,
            backspaceSendsControlH: key.backspaceSendsControlH,
            applicationKeypad: applicationKeypad,
            modifyOtherKeys: modifyOtherKeys
        )
        return encoder.encode(key) ?? []
    }
}
