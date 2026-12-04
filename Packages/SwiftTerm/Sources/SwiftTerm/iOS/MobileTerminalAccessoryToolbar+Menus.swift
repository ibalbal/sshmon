#if os(iOS) || os(visionOS)
import UIKit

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
                        image: UIImage(systemName: item.command.contains("{{") ? "curlybraces" : "terminal")
                    ) { [weak self] _ in
                        guard let self else { return }
                        if let handler = self.onSelectCustomSnippet {
                            handler(item)
                        } else {
                            self.terminalView?.sendSpecialKey(.literal(item.command + "\r"))
                        }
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
                guard let self, let tv = self.terminalView else { return }
                tv.mobileDelegate?.mobileTerminalRequestSnippetsSheet(source: tv)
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

        let btn = UIButton(configuration: cfg)
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.accessibilityLabel = slot.label

        if slot.isRepeatableArrow {
            btn.addAction(UIAction { [weak self, weak btn] _ in
                if let btn { Self.animateKeyPress(btn, pressed: true) }
                self?.startKeyRepeat(for: slot)
            }, for: .touchDown)

            for ev: UIControl.Event in [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit] {
                btn.addAction(UIAction { [weak self, weak btn] _ in
                    if let btn { Self.animateKeyPress(btn, pressed: false) }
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
                if let btn { Self.animateKeyPress(btn, pressed: true) }
            }, for: .touchDown)

            for ev: UIControl.Event in [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit] {
                btn.addAction(UIAction { [weak btn] _ in
                    if let btn { Self.animateKeyPress(btn, pressed: false) }
                }, for: ev)
            }
        }

        let minWidth: CGFloat = (slot.label.count >= 3) ? 40 : 34
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth),
            btn.heightAnchor.constraint(equalToConstant: 38),
        ])
        return btn
    }

    func makeMenuIconButton(systemImage: String, accessibilityLabel: String) -> UIButton {
        var cfg = UIButton.Configuration.filled()
        cfg.image = UIImage(systemName: systemImage, withConfiguration: UIImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold))
        cfg.cornerStyle = .fixed
        cfg.background.cornerRadius = 7
        cfg.baseBackgroundColor = Self.keyCapBg
        cfg.baseForegroundColor = Self.keyCapFg
        cfg.contentInsets = .zero
        let btn = UIButton(configuration: cfg)
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.accessibilityLabel = accessibilityLabel
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 36),
            btn.heightAnchor.constraint(equalToConstant: 38),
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

    static func animateKeyPress(_ button: UIButton, pressed: Bool) {
        if UIAccessibility.isReduceMotionEnabled {
            button.alpha = pressed ? 0.78 : 1.0
            return
        }
        UIViewPropertyAnimator(duration: 0.11, dampingRatio: 0.84) {
            button.transform = pressed ? CGAffineTransform(scaleX: 0.92, y: 0.92) : .identity
        }.startAnimation()
    }
}
#endif
