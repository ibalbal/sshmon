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

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> SecureEditor {
        let field = SecureEditor()
        field.delegate = context.coordinator
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.isEditable = true; field.isSelectable = true
        field.isBezeled = bordered; field.bezelStyle = .roundedBezel
        field.drawsBackground = bordered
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
        field.placeholderAttributedString = NSAttributedString(string: title,
            attributes: [.foregroundColor: NSColor(name: nil) { appearance in
                NSColor(white: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0.72 : 0.38, alpha: 1)
            }])
        field.setAccessibilityLabel(title)
        field.isEnabled = isEnabled
        if field.stringValue != text {
            field.stringValue = text
            field.currentEditor()?.string = text
        }
    }
    static func dismantleNSView(_ field: SecureEditor, coordinator: Coordinator) {
        field.stringValue = ""; field.currentEditor()?.string = ""; field.delegate = nil
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var owner: PasteableSecureField
        init(_ owner: PasteableSecureField) { self.owner = owner }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            owner.text = field.stringValue
        }
        func controlTextDidBeginEditing(_ notification: Notification) { owner.onFocusChange?(true) }
        func controlTextDidEndEditing(_ notification: Notification) { owner.onFocusChange?(false) }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSTextView.insertNewline(_:)), let submit = owner.onSubmit {
                submit(); return true
            }
            return false
        }
    }

    final class SecureEditor: NSSecureTextField {
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            let actions = NSMenu()
            let paste = NSMenuItem(title: "粘贴", action: #selector(pastePassword(_:)), keyEquivalent: "")
            paste.target = self; actions.addItem(paste)
            let select = NSMenuItem(title: "全选", action: #selector(selectPassword(_:)), keyEquivalent: "")
            select.target = self; actions.addItem(select)
            menu = actions
        }
        required init?(coder: NSCoder) { super.init(coder: coder) }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            guard currentEditor() != nil, modifiers == .command else { return super.performKeyEquivalent(with: event) }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "v": pastePassword(nil); return true
            case "a": selectPassword(nil); return true
            default: return super.performKeyEquivalent(with: event)
            }
        }
        @objc private func pastePassword(_ sender: Any?) {
            guard isEnabled, isEditable else { return }
            window?.makeFirstResponder(self)
            currentEditor()?.paste(sender)
        }
        @objc private func selectPassword(_ sender: Any?) {
            guard isEnabled else { return }
            window?.makeFirstResponder(self); selectText(sender)
        }
    }
}
