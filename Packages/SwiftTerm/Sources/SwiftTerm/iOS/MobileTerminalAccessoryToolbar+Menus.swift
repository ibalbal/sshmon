#if os(iOS) || os(visionOS)
import UIKit

/// Accessory toolbar button that expands vertical hit-testing to at least 44 pt (HIG Mobility)
/// without inflating the compact 48 pt keyboard bar layout.
final class MobileToolbarKeyButton: UIButton {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let minTarget: CGFloat = 44.0
        let dx = min(0, -(minTarget - bounds.width) * 0.5)
        let dy = min(0, -(minTarget - bounds.height) * 0.5)
        return bounds.insetBy(dx: dx, dy: dy).contains(point)
    }
}

// MARK: - Live Snippets Menu & Key Cap Button Builders

extension MobileTerminalAccessoryToolbar {
    func buildSnippetsAndCustomizeMenu() -> UIMenu {
        let dynamicElement = UIDeferredMenuElement.uncached { [weak self] completion in
            guard let self else { completion([]); return }
            var sections: [UIMenuElement] = []

            if !self.customSnippets.isEmpty {
                let actions = self.customSnippets.prefix(10).map { item in
                    UIAction(
                        title: item.title,
                        subtitle: item.command,
                        image: UIImage(systemName: item.requiresVariableInput ? "curlybraces" : "terminal")
                    ) { [weak self] _ in
                        self?.terminalView?.handleCustomSnippetSelection(item)
                    }
                }
                sections.append(UIMenu(title: "我的指令片段", options: .displayInline, children: actions))
            }

            let diagActions = Self.diagnosticSnippets.map { pair in
                UIAction(title: pair.title, image: UIImage(systemName: "waveform.path.ecg")) { [weak self] _ in
                    self?.terminalView?.sendSpecialKey(.literal(pair.command))
                }
            }
            sections.append(UIMenu(title: "快速诊断 Runbooks", options: .displayInline, children: diagActions))

            let openVault = UIAction(title: "管理指令库与变量模板…", image: UIImage(systemName: "slider.horizontal.3")) { [weak self] _ in
                self?.terminalView?.triggerShortcut(.openSnippets)
            }

            let slotActions = MobileTerminalKeySlot.allCases.map { slot in
                let isEnabled = self.activeSlots.contains(slot)
                return UIAction(
                    title: slot.label,
                    state: isEnabled ? .on : .off
                ) { [weak self] _ in
                    self?.toggleSlot(slot)
                }
            }
            let resetSlots = UIAction(title: "恢复默认键位", image: UIImage(systemName: "arrow.counterclockwise")) { [weak self] _ in
                self?.updateSlots(MobileTerminalKeySlot.defaultBarSlots)
            }
            let customizeSubmenu = UIMenu(
                title: "自定义触控键栏",
                image: UIImage(systemName: "rectangle.grid.1x2"),
                children: [resetSlots] + slotActions
            )

            sections.append(UIMenu(options: .displayInline, children: [openVault, customizeSubmenu]))
            completion(sections)
        }
        return UIMenu(children: [dynamicElement])
    }

    func makeSlotButton(for slot: MobileTerminalKeySlot) -> UIButton {
        var cfg = UIButton.Configuration.filled()
        cfg.title = slot.label
        cfg.cornerStyle = .fixed
        cfg.background.cornerRadius = 7
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6)
        cfg.baseBackgroundColor = Self.keyCapBg
        cfg.baseForegroundColor = Self.keyCapFg
        cfg.titleLineBreakMode = .byClipping

        let isModifier = (slot == .ctrl || slot == .alt || slot == .cmd)
        let fontSize: CGFloat = (slot.label.count >= 3) ? 12.0 : 13.5
        cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
            return out
        }

        let btn = MobileToolbarKeyButton(configuration: cfg)
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.accessibilityLabel = slot.label

        if slot.isRepeatableArrow {
            btn.addAction(UIAction { [weak self, weak btn] _ in
                if let btn { Self.applyImmediatePressFeedback(btn, pressed: true) }
                self?.startKeyRepeat(for: slot)
            }, for: .touchDown)

            for ev: UIControl.Event in [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit] {
                btn.addAction(UIAction { [weak self, weak btn] _ in
                    if let btn { Self.applyImmediatePressFeedback(btn, pressed: false) }
                    self?.stopKeyRepeat()
                }, for: ev)
            }
        } else {
            btn.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                if !isModifier { self.lightImpact.impactOccurred() }
                self.triggerSlot(slot)
            }, for: .touchUpInside)

            btn.addAction(UIAction { [weak btn] _ in
                if let btn { Self.applyImmediatePressFeedback(btn, pressed: true) }
            }, for: .touchDown)

            for ev: UIControl.Event in [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit] {
                btn.addAction(UIAction { [weak btn] _ in
                    if let btn { Self.applyImmediatePressFeedback(btn, pressed: false) }
                }, for: ev)
            }
        }

        let minWidth: CGFloat = (slot.label.count >= 3) ? 42 : 36
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth),
            btn.heightAnchor.constraint(equalToConstant: 40),
        ])
        return btn
    }

    func makeMenuIconButton(systemImage: String, accessibilityLabel: String) -> UIButton {
        var cfg = UIButton.Configuration.filled()
        cfg.image = UIImage(
            systemName: systemImage,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 13.0, weight: .semibold)
        )
        cfg.cornerStyle = .fixed
        cfg.background.cornerRadius = 7
        cfg.baseBackgroundColor = Self.keyCapBg
        cfg.baseForegroundColor = Self.keyCapFg
        cfg.contentInsets = .zero
        let btn = MobileToolbarKeyButton(configuration: cfg)
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.accessibilityLabel = accessibilityLabel
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 40),
            btn.heightAnchor.constraint(equalToConstant: 40),
        ])
        return btn
    }

    func makeActionIconButton(systemImage: String, accessibilityLabel: String, action: @escaping () -> Void) -> UIButton {
        let btn = makeMenuIconButton(systemImage: systemImage, accessibilityLabel: accessibilityLabel)
        btn.addAction(UIAction { [weak self] _ in
            self?.lightImpact.impactOccurred()
            action()
        }, for: .touchUpInside)
        return btn
    }

    /// Immediate press-frame visual feedback without spring animation (interaction-motion.md §3).
    static func applyImmediatePressFeedback(_ button: UIButton, pressed: Bool) {
        button.alpha = pressed ? 0.72 : 1.0
    }
}
#endif
