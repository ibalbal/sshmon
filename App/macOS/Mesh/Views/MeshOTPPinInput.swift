import AppKit
import SwiftUI

/// Native 6-digit OTP pin entry with crisp monospaced boxes, `Cmd+V` paste support
/// in accessory AppKit windows, digit-only filtering, auto-focus, and auto-submit on 6th digit.
@MainActor
struct MeshOTPPinInput: View {
    nonisolated static let length = 6

    @Binding var code: String
    var invalid: Bool = false
    var isDisabled: Bool = false
    var autofocus: Bool = true
    var onComplete: ((String) -> Void)?
    var onSubmit: (() -> Void)?

    @State private var isFocused = false

    nonisolated static func sanitizeDigits(_ raw: String, maxLength: Int = 6) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(min(raw.unicodeScalars.count, maxLength))
        for scalar in raw.unicodeScalars where scalar.value >= 0x30 && scalar.value <= 0x39 {
            scalars.append(scalar)
            if scalars.count >= maxLength { break }
        }
        return String(scalars)
    }

    private var characters: [Character?] {
        let clean = Self.sanitizeDigits(code)
        let chars = Array(clean)
        return (0..<Self.length).map { idx in idx < chars.count ? chars[idx] : nil }
    }

    var body: some View {
        HStack(spacing: 7) {
            ForEach(0..<Self.length, id: \.self) { index in
                digitCell(at: index)
                if index == 2 {
                    Text("—")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .padding(.horizontal, 1)
                        .accessibilityHidden(true)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .overlay {
            OTPCaptureRepresentable(
                code: $code,
                isDisabled: isDisabled,
                autofocus: autofocus,
                onFocusChange: { isFocused = $0 },
                onComplete: onComplete,
                onSubmit: onSubmit
            )
        }
    }

    private func digitCell(at index: Int) -> some View {
        let char = characters[index]
        let cleanCount = Self.sanitizeDigits(code).count
        let activeIndex = min(cleanCount, Self.length - 1)
        let isActiveCell = isFocused && !isDisabled && index == activeIndex

        let borderColor: Color = {
            if invalid { return MonitorColor.copper }
            if isActiveCell { return MonitorColor.mint }
            if char != nil { return MonitorColor.secondary.opacity(0.42) }
            return SettingsPalette.fieldBorder
        }()

        return ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(SettingsPalette.field.opacity(isDisabled ? 0.55 : 1))

            if let char {
                Text(String(char))
                    .font(.system(size: 17, weight: .semibold, design: .monospaced))
                    .foregroundStyle(MonitorColor.text)
            } else if isActiveCell {
                RoundedRectangle(cornerRadius: 1)
                    .fill(MonitorColor.mint)
                    .frame(width: 1.5, height: 17)
            }
        }
        .frame(width: 40, height: 44)
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(borderColor, lineWidth: (isActiveCell || invalid) ? 1.5 : 1)
        }
        .accessibilityHidden(true)
    }

    @MainActor
    struct OTPCaptureRepresentable: NSViewRepresentable {
        @Binding var code: String
        let isDisabled: Bool
        let autofocus: Bool
        let onFocusChange: (Bool) -> Void
        let onComplete: ((String) -> Void)?
        let onSubmit: (() -> Void)?

        func makeCoordinator() -> Coordinator { Coordinator(self) }

        func makeNSView(context: Context) -> OTPCaptureField {
            let field = OTPCaptureField()
            field.delegate = context.coordinator
            field.isEditable = !isDisabled
            field.isSelectable = !isDisabled
            field.isEnabled = !isDisabled
            field.isBezeled = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.textColor = .clear
            field.alphaValue = 0.015
            field.usesSingleLineMode = true
            field.cell?.wraps = false
            field.cell?.isScrollable = true
            field.contentType = .oneTimeCode
            field.setAccessibilityLabel("6 位动态验证码输入框")
            if autofocus && !isDisabled {
                DispatchQueue.main.async { [weak field] in
                    guard let field, let window = field.window else { return }
                    window.makeFirstResponder(field)
                    field.moveCaretToEnd()
                }
            }
            return field
        }

        func updateNSView(_ field: OTPCaptureField, context: Context) {
            context.coordinator.owner = self
            field.isEnabled = !isDisabled
            field.isEditable = !isDisabled
            field.isSelectable = !isDisabled
            let clean = MeshOTPPinInput.sanitizeDigits(code)
            if field.stringValue != clean {
                field.stringValue = clean
                field.currentEditor()?.string = clean
                field.moveCaretToEnd()
            }
            if clean.count < MeshOTPPinInput.length {
                context.coordinator.lastCompletedCode = nil
            }
        }

        @MainActor
        final class Coordinator: NSObject, NSTextFieldDelegate {
            var owner: OTPCaptureRepresentable
            var lastCompletedCode: String?
            init(_ owner: OTPCaptureRepresentable) { self.owner = owner }

            func applyRawInput(_ raw: String, in field: OTPCaptureField) {
                let clean = MeshOTPPinInput.sanitizeDigits(raw)
                if field.stringValue != clean { field.stringValue = clean }
                if let editor = field.currentEditor(), editor.string != clean { editor.string = clean }
                field.moveCaretToEnd()
                let previousCount = MeshOTPPinInput.sanitizeDigits(owner.code).count
                if owner.code != clean { owner.code = clean }
                if clean.count < MeshOTPPinInput.length {
                    lastCompletedCode = nil
                } else if clean.count == MeshOTPPinInput.length,
                          !owner.isDisabled,
                          (previousCount < MeshOTPPinInput.length || lastCompletedCode != clean) {
                    lastCompletedCode = clean
                    owner.onComplete?(clean)
                }
            }

            func controlTextDidChange(_ notification: Notification) {
                guard let field = notification.object as? OTPCaptureField else { return }
                applyRawInput(field.currentEditor()?.string ?? field.stringValue, in: field)
            }

            func controlTextDidBeginEditing(_ notification: Notification) {
                (notification.object as? OTPCaptureField)?.moveCaretToEnd()
                owner.onFocusChange(true)
            }

            func controlTextDidEndEditing(_ notification: Notification) {
                if let field = notification.object as? OTPCaptureField {
                    applyRawInput(field.stringValue, in: field)
                }
                owner.onFocusChange(false)
            }

            func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
                if selector == #selector(NSTextView.insertNewline(_:)) {
                    owner.onSubmit?()
                    return true
                }
                return false
            }
        }
    }

    final class OTPCaptureField: NSTextField {
        var pasteboard: NSPasteboard = .general
        var pasteboardStringProvider: (() -> String?)?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            let actions = NSMenu()
            let paste = NSMenuItem(title: "粘贴验证码", action: #selector(pasteCode(_:)), keyEquivalent: "")
            paste.target = self; actions.addItem(paste)
            menu = actions
        }

        required init?(coder: NSCoder) { super.init(coder: coder) }

        func moveCaretToEnd() {
            guard let editor = currentEditor() else { return }
            let end = (editor.string as NSString).length
            editor.selectedRange = NSRange(location: end, length: 0)
        }

        override func mouseDown(with event: NSEvent) {
            guard isEnabled else { return }
            window?.makeFirstResponder(self)
            moveCaretToEnd()
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            guard currentEditor() != nil, modifiers == .command else { return super.performKeyEquivalent(with: event) }
            if event.charactersIgnoringModifiers?.lowercased() == "v" {
                pasteCode(nil)
                return true
            }
            return super.performKeyEquivalent(with: event)
        }

        @objc func pasteCode(_ sender: Any?) {
            guard isEnabled, isEditable else { return }
            window?.makeFirstResponder(self)
            guard let raw = pasteboardStringProvider?() ?? pasteboard.string(forType: .string) else { return }
            let pasted = MeshOTPPinInput.sanitizeDigits(raw)
            guard !pasted.isEmpty else { return }
            let current = MeshOTPPinInput.sanitizeDigits(stringValue)
            let combined = (pasted.count >= MeshOTPPinInput.length || current.count >= MeshOTPPinInput.length)
                ? pasted
                : String((current + pasted).prefix(MeshOTPPinInput.length))
            (delegate as? OTPCaptureRepresentable.Coordinator)?.applyRawInput(combined, in: self)
        }
    }
}
