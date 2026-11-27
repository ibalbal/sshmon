import AppKit
import SwiftUI

/// Native secure editor with responder-chain paste support in this accessory
/// AppKit application. Clipboard access happens only after a user paste action.
@MainActor
struct PasteableSecureField: NSViewRepresentable {
    let title: String
    @Binding var text: String
    let onSubmit: (() -> Void)?
    let autofocus: Bool
    let bordered: Bool
    let onFocusChange: ((Bool) -> Void)?
    @Environment(\.isEnabled) private var isEnabled

    init(_ title: String, text: Binding<String>, onSubmit: (() -> Void)? = nil, autofocus: Bool = false,
         bordered: Bool = true, onFocusChange: ((Bool) -> Void)? = nil) {
        self.title = title; _text = text
        self.onSubmit = onSubmit; self.autofocus = autofocus
        self.bordered = bordered; self.onFocusChange = onFocusChange
    }

    nonisolated static func sanitize(_ raw: String) -> String {
        guard raw.utf8.contains(0x0D) || raw.utf8.contains(0x0A) else { return raw }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(raw.unicodeScalars.count)
        for scalar in raw.unicodeScalars where scalar != "\r" && scalar != "\n" {
            scalars.append(scalar)
        }
        return String(scalars)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> SecureEditor {
        let field = SecureEditor()
        field.delegate = context.coordinator
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.isEditable = true
        field.isSelectable = true
        field.isBezeled = bordered
        field.bezelStyle = .roundedBezel
        field.drawsBackground = bordered
        field.configureSingleLinePasswordBehavior()
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if autofocus {
            DispatchQueue.main.async { [weak field] in
                guard let field, field.window?.isKeyWindow == true else { return }
                field.window?.makeFirstResponder(field)
            }
        }
        return field
    }

    func updateNSView(_ field: SecureEditor, context: Context) {
        context.coordinator.owner = self
        field.configureSingleLinePasswordBehavior()
        field.placeholderAttributedString = NSAttributedString(string: title,
            attributes: [.foregroundColor: NSColor(name: nil) { appearance in
                NSColor(white: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0.72 : 0.38, alpha: 1)
            }])
        field.setAccessibilityLabel(title)
        field.isEnabled = isEnabled
        let clean = Self.sanitize(text)
        if field.stringValue != clean {
            field.stringValue = clean
            field.currentEditor()?.string = clean
        }
    }

    static func dismantleNSView(_ field: SecureEditor, coordinator: Coordinator) {
        field.stringValue = ""; field.currentEditor()?.string = ""; field.delegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var owner: PasteableSecureField
        init(_ owner: PasteableSecureField) { self.owner = owner }

        func syncText(from field: NSTextField) {
            let raw = field.currentEditor()?.string ?? field.stringValue
            let clean = PasteableSecureField.sanitize(raw)
            if field.stringValue != clean {
                field.stringValue = clean
            }
            if let editor = field.currentEditor(), editor.string != clean {
                let previous = editor.selectedRange
                editor.string = clean
                let clamped = min(previous.location, (clean as NSString).length)
                editor.selectedRange = NSRange(location: clamped, length: 0)
            }
            if owner.text != clean {
                owner.text = clean
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            syncText(from: field)
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            owner.onFocusChange?(true)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            if let field = notification.object as? NSTextField {
                syncText(from: field)
            }
            owner.onFocusChange?(false)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSTextView.insertNewline(_:)), let submit = owner.onSubmit {
                if let field = control as? NSTextField {
                    syncText(from: field)
                }
                submit()
                return true
            }
            return false
        }
    }

    final class SecureEditor: NSSecureTextField {
        var pasteboard: NSPasteboard = .general
        var pasteboardStringProvider: (() -> String?)?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            configureSingleLinePasswordBehavior()
            let actions = NSMenu()
            let paste = NSMenuItem(title: "粘贴", action: #selector(pastePassword(_:)), keyEquivalent: "")
            paste.target = self; actions.addItem(paste)
            let select = NSMenuItem(title: "全选", action: #selector(selectPassword(_:)), keyEquivalent: "")
            select.target = self; actions.addItem(select)
            menu = actions
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            configureSingleLinePasswordBehavior()
        }

        func configureSingleLinePasswordBehavior() {
            usesSingleLineMode = true
            cell?.wraps = false
            cell?.isScrollable = true
            lineBreakMode = .byClipping
            contentType = .password
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            guard currentEditor() != nil, modifiers == .command else { return super.performKeyEquivalent(with: event) }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "v": pastePassword(nil); return true
            case "a": selectPassword(nil); return true
            default: return super.performKeyEquivalent(with: event)
            }
        }

        @objc func pastePassword(_ sender: Any?) {
            guard isEnabled, isEditable else { return }
            window?.makeFirstResponder(self)
            if let raw = pasteboardStringProvider?() ?? pasteboard.string(forType: .string) {
                let clean = PasteableSecureField.sanitize(raw)
                if let textView = currentEditor() as? NSTextView {
                    textView.insertText(clean, replacementRange: textView.selectedRange())
                } else {
                    stringValue = clean
                }
            } else {
                currentEditor()?.paste(sender)
            }
            let clean = PasteableSecureField.sanitize(currentEditor()?.string ?? stringValue)
            if stringValue != clean { stringValue = clean }
            if let editor = currentEditor(), editor.string != clean { editor.string = clean }
            (delegate as? Coordinator)?.syncText(from: self)
        }

        @objc private func selectPassword(_ sender: Any?) {
            guard isEnabled else { return }
            window?.makeFirstResponder(self); selectText(sender)
        }
    }
}
