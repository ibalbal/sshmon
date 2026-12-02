#if os(iOS) || os(visionOS)
import UIKit

/// Pro Touch Accessory Toolbar (`UIInputView`) for `MobileTerminalView`:
/// - Horizontal slide-to-scrub cursor trackpad mode across the key bar (`←`/`→`/`↑`/`↓` with haptic detents)
/// - Press-and-hold auto-repeating `↑` `↓` `←` `→` keys with acceleration
/// - Sticky `Ctrl` / `Alt` / `Cmd` modifiers (tap = latch, double-tap = lock)
/// - User-customizable key bar slots persisted in `UserDefaults`
/// - Live Snippets / Runbooks `UIMenu` + dedicated Hide-Keyboard button
public final class MobileTerminalAccessoryToolbar: UIInputView, UIGestureRecognizerDelegate {
    public static let slotsDefaultsKey = "ios.terminal.toolbarSlots.v1"

    public static let diagnosticSnippets: [(title: String, command: String)] = [
        ("磁盘空间 (df -h)", "df -h\r"),
        ("容器状态 (docker stats)", "docker stats --no-stream\r"),
        ("实时进程 (top)", "top\r"),
        ("最近日志 (journalctl)", "journalctl -n 50 --no-pager\r"),
        ("监听端口 (ss -tulpn)", "ss -tulpn\r"),
    ]

    weak var terminalView: MobileTerminalView?
    private let keyScrollView = UIScrollView()
    private let keyStack = UIStackView()
    private let trackpadHUD = UILabel()
    private var slotButtons: [MobileTerminalKeySlot: UIButton] = [:]

    let lightImpact = UIImpactFeedbackGenerator(style: .light)
    private let rigidImpact = UIImpactFeedbackGenerator(style: .rigid)
    private let selectionFeedback = UISelectionFeedbackGenerator()

    // Trackpad scrub state
    private var trackpadPanGesture: UIPanGestureRecognizer!
    public private(set) var isTrackpadScrubbing: Bool = false
    private var scrubResidualX: CGFloat = 0
    private var scrubResidualY: CGFloat = 0
    private var totalScrubCols: Int = 0

    // Key repeat state (`↑↓←→`)
    private var repeatTimer: Timer?
    private var repeatDelayWorkItem: DispatchWorkItem?
    private var repeatTickCount: Int = 0

    // Double-tap sticky lock tracking
    private var lastModifierTapTime: [MobileTerminalKeySlot: TimeInterval] = [:]

    // Dynamic snippets injected from `MobileSnippetVault`
    public var customSnippets: [MobileTerminalSnippetItem] = []
    public var onSelectCustomSnippet: ((MobileTerminalSnippetItem) -> Void)?

    public private(set) var activeSlots: [MobileTerminalKeySlot] = []

    // MARK: - Dynamic Theme Colors

    private static let barBg = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x1A / 255.0, green: 0x1E / 255.0, blue: 0x23 / 255.0, alpha: 0.98)
            : UIColor(red: 0xF5 / 255.0, green: 0xF6 / 255.0, blue: 0xF8 / 255.0, alpha: 0.98)
    }

    private static let topHairline = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x2C / 255.0, green: 0x31 / 255.0, blue: 0x38 / 255.0, alpha: 1.0)
            : UIColor(red: 0xDD / 255.0, green: 0xE0 / 255.0, blue: 0xE5 / 255.0, alpha: 1.0)
    }

    static let keyCapBg = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x31 / 255.0, green: 0x36 / 255.0, blue: 0x3D / 255.0, alpha: 1.0)
            : UIColor.white
    }

    static let keyCapFg = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0xF2 / 255.0, green: 0xF4 / 255.0, blue: 0xF6 / 255.0, alpha: 1.0)
            : UIColor(red: 0x11 / 255.0, green: 0x14 / 255.0, blue: 0x18 / 255.0, alpha: 1.0)
    }

    private static let activeModBg = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x3D / 255.0, green: 0xDC / 255.0, blue: 0x97 / 255.0, alpha: 1.0)
            : UIColor(red: 0x0A / 255.0, green: 0x7D / 255.0, blue: 0x50 / 255.0, alpha: 1.0)
    }

    private static let lockedModBg = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0xFF / 255.0, green: 0xB3 / 255.0, blue: 0x40 / 255.0, alpha: 1.0)
            : UIColor(red: 0xD9 / 255.0, green: 0x77 / 255.0, blue: 0x06 / 255.0, alpha: 1.0)
    }

    private static let activeModFg = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x06 / 255.0, green: 0x24 / 255.0, blue: 0x18 / 255.0, alpha: 1.0)
            : UIColor.white
    }

    // MARK: - Initialization

    public init(frame: CGRect) {
        super.init(frame: frame, inputViewStyle: .keyboard)
        allowsSelfSizing = true
        activeSlots = Self.loadSavedSlots()
        setupViews()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        allowsSelfSizing = true
        activeSlots = Self.loadSavedSlots()
        setupViews()
    }

    deinit {
        stopKeyRepeat()
    }

    override public var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 48)
    }

    public func attach(to view: MobileTerminalView) {
        self.terminalView = view
        syncModifierStates()
    }

    public static func loadSavedSlots() -> [MobileTerminalKeySlot] {
        if let raw = UserDefaults.standard.stringArray(forKey: slotsDefaultsKey) {
            let parsed = raw.compactMap(MobileTerminalKeySlot.init(rawValue:))
            if !parsed.isEmpty { return parsed }
        }
        return MobileTerminalKeySlot.defaultBarSlots
    }

    public func updateSlots(_ newSlots: [MobileTerminalKeySlot]) {
        let resolved = newSlots.isEmpty ? MobileTerminalKeySlot.defaultBarSlots : newSlots
        activeSlots = resolved
        UserDefaults.standard.set(resolved.map(\.rawValue), forKey: Self.slotsDefaultsKey)
        rebuildKeyStack()
    }

    public func toggleSlot(_ slot: MobileTerminalKeySlot) {
        var next = activeSlots
        if let idx = next.firstIndex(of: slot) {
            guard next.count > 4 else { return }
            next.remove(at: idx)
        } else {
            next.append(slot)
        }
        updateSlots(next)
    }

    public func setCtrlActive(_ active: Bool) {
        terminalView?.ctrlModifierState = active ? .latched : .inactive
        syncModifierStates()
    }

    public func syncModifierStates() {
        guard let tv = terminalView else { return }
        applyModifierAppearance(button: slotButtons[.ctrl], slot: .ctrl, state: tv.ctrlModifierState)
        applyModifierAppearance(button: slotButtons[.alt], slot: .alt, state: tv.altModifierState)
        applyModifierAppearance(button: slotButtons[.cmd], slot: .cmd, state: tv.cmdModifierState)
    }

    private func applyModifierAppearance(button: UIButton?, slot: MobileTerminalKeySlot, state: MobileStickyModifierState) {
        guard let button else { return }
        var cfg = button.configuration
        switch state {
        case .inactive:
            cfg?.title = slot.label
            cfg?.baseBackgroundColor = Self.keyCapBg
            cfg?.baseForegroundColor = Self.keyCapFg
            button.accessibilityValue = "未开启"
        case .latched:
            cfg?.title = slot.label
            cfg?.baseBackgroundColor = Self.activeModBg
            cfg?.baseForegroundColor = Self.activeModFg
            button.accessibilityValue = "单次锁定"
        case .locked:
            cfg?.title = "\(slot.label)•"
            cfg?.baseBackgroundColor = Self.lockedModBg
            cfg?.baseForegroundColor = Self.activeModFg
            button.accessibilityValue = "持续锁定"
        }
        button.configuration = cfg
    }

    // MARK: - View Hierarchy & Pinned Trailing Controls

    private func setupViews() {
        backgroundColor = Self.barBg
        maximumContentSizeCategory = .extraLarge

        let topBorder = UIView()
        topBorder.translatesAutoresizingMaskIntoConstraints = false
        topBorder.backgroundColor = Self.topHairline
        addSubview(topBorder)

        keyScrollView.translatesAutoresizingMaskIntoConstraints = false
        keyScrollView.showsHorizontalScrollIndicator = false
        keyScrollView.alwaysBounceHorizontal = false
        keyScrollView.delaysContentTouches = false
        keyScrollView.canCancelContentTouches = true
        // Disable 1-finger scroll on keyScrollView so 1-finger horizontal slide acts as Cursor Trackpad!
        keyScrollView.panGestureRecognizer.minimumNumberOfTouches = 2
        addSubview(keyScrollView)

        keyStack.translatesAutoresizingMaskIntoConstraints = false
        keyStack.axis = .horizontal
        keyStack.alignment = .fill
        keyStack.distribution = .fill
        keyStack.spacing = 4
        keyScrollView.addSubview(keyStack)

        // Pinned trailing utility cluster: Snippets/Customize Menu (`⚡`) + Hide Keyboard (`⌄`)
        let trailingCluster = UIStackView()
        trailingCluster.translatesAutoresizingMaskIntoConstraints = false
        trailingCluster.axis = .horizontal
        trailingCluster.spacing = 4
        trailingCluster.alignment = .fill
        addSubview(trailingCluster)

        let snippetsBtn = makeMenuIconButton(systemImage: "bolt.fill", accessibilityLabel: "快捷指令与键栏设置")
        snippetsBtn.showsMenuAsPrimaryAction = true
        snippetsBtn.menu = buildSnippetsAndCustomizeMenu()
        trailingCluster.addArrangedSubview(snippetsBtn)

        let hideKBButton = makeActionIconButton(systemImage: "keyboard.chevron.compact.down", accessibilityLabel: "收起软键盘") { [weak self] in
            self?.stopKeyRepeat()
            _ = self?.terminalView?.resignFirstResponder()
        }
        trailingCluster.addArrangedSubview(hideKBButton)

        // Trackpad HUD pill (visible while sliding finger horizontally to scrub cursor)
        trackpadHUD.translatesAutoresizingMaskIntoConstraints = false
        trackpadHUD.font = UIFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        trackpadHUD.textAlignment = .center
        trackpadHUD.textColor = Self.activeModFg
        trackpadHUD.backgroundColor = Self.activeModBg
        trackpadHUD.layer.cornerRadius = 14
        trackpadHUD.layer.masksToBounds = true
        trackpadHUD.alpha = 0
        trackpadHUD.isUserInteractionEnabled = false
        addSubview(trackpadHUD)

        let bottomConstraint = keyScrollView.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -5)
        bottomConstraint.priority = .defaultHigh

        NSLayoutConstraint.activate([
            topBorder.topAnchor.constraint(equalTo: topAnchor),
            topBorder.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBorder.trailingAnchor.constraint(equalTo: trailingAnchor),
            topBorder.heightAnchor.constraint(equalToConstant: 0.5),

            keyScrollView.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            keyScrollView.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 5),
            keyScrollView.trailingAnchor.constraint(equalTo: trailingCluster.leadingAnchor, constant: -5),
            bottomConstraint,
            keyScrollView.heightAnchor.constraint(equalToConstant: 38),

            keyStack.topAnchor.constraint(equalTo: keyScrollView.contentLayoutGuide.topAnchor),
            keyStack.bottomAnchor.constraint(equalTo: keyScrollView.contentLayoutGuide.bottomAnchor),
            keyStack.leadingAnchor.constraint(equalTo: keyScrollView.contentLayoutGuide.leadingAnchor),
            keyStack.trailingAnchor.constraint(equalTo: keyScrollView.contentLayoutGuide.trailingAnchor),
            keyStack.heightAnchor.constraint(equalTo: keyScrollView.frameLayoutGuide.heightAnchor),

            trailingCluster.centerYAnchor.constraint(equalTo: keyScrollView.centerYAnchor),
            trailingCluster.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -5),
            trailingCluster.heightAnchor.constraint(equalToConstant: 38),

            trackpadHUD.centerXAnchor.constraint(equalTo: centerXAnchor),
            trackpadHUD.centerYAnchor.constraint(equalTo: keyScrollView.centerYAnchor),
            trackpadHUD.heightAnchor.constraint(equalToConstant: 28),
            trackpadHUD.widthAnchor.constraint(greaterThanOrEqualToConstant: 164),
        ])

        // 1-finger Trackpad Scrub pan across the entire toolbar
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleTrackpadPan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        pan.delegate = self
        addGestureRecognizer(pan)
        trackpadPanGesture = pan

        rebuildKeyStack()
    }

    private func rebuildKeyStack() {
        stopKeyRepeat()
        slotButtons.removeAll()
        keyStack.arrangedSubviews.forEach {
            keyStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        for slot in activeSlots {
            let btn = makeSlotButton(for: slot)
            slotButtons[slot] = btn
            keyStack.addArrangedSubview(btn)
        }
        syncModifierStates()
    }

    // MARK: - Horizontal Slide-to-Scrub Cursor Trackpad Mode

    override public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === trackpadPanGesture, let pan = gestureRecognizer as? UIPanGestureRecognizer {
            let v = pan.velocity(in: self)
            return abs(v.x) > 35 || abs(v.y) > 45
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    /// Programmatic entry point (also directly testable in unit tests) for cursor trackpad scrubbing.
    @discardableResult
    public func applyTrackpadScrubDelta(dx: CGFloat, dy: CGFloat) -> (horizontalSteps: Int, verticalSteps: Int) {
        let stepThresholdX: CGFloat = 13.0
        let stepThresholdY: CGFloat = 20.0
        scrubResidualX += dx
        scrubResidualY += dy

        let hSteps = Int(scrubResidualX / stepThresholdX)
        let vSteps = Int(scrubResidualY / stepThresholdY)

        if hSteps != 0 {
            scrubResidualX -= CGFloat(hSteps) * stepThresholdX
            totalScrubCols += hSteps
            let key: MobileTerminalView.SpecialKey = hSteps > 0 ? .right : .left
            for _ in 0..<min(12, abs(hSteps)) {
                terminalView?.sendSpecialKey(key)
            }
            selectionFeedback.selectionChanged()
        }
        if vSteps != 0 {
            scrubResidualY -= CGFloat(vSteps) * stepThresholdY
            let key: MobileTerminalView.SpecialKey = vSteps > 0 ? .down : .up
            for _ in 0..<min(6, abs(vSteps)) {
                terminalView?.sendSpecialKey(key)
            }
            selectionFeedback.selectionChanged()
        }
        return (hSteps, vSteps)
    }

    @objc private func handleTrackpadPan(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            stopKeyRepeat()
            isTrackpadScrubbing = true
            scrubResidualX = 0
            scrubResidualY = 0
            totalScrubCols = 0
            selectionFeedback.prepare()
            updateTrackpadHUDLabel()
            UIView.animate(withDuration: 0.14) {
                self.trackpadHUD.alpha = 1.0
                self.keyScrollView.alpha = 0.22
            }
        case .changed:
            let delta = gesture.translation(in: self)
            gesture.setTranslation(.zero, in: self)
            let moved = applyTrackpadScrubDelta(dx: delta.x, dy: delta.y)
            if moved.horizontalSteps != 0 || moved.verticalSteps != 0 {
                updateTrackpadHUDLabel()
            }
        default:
            isTrackpadScrubbing = false
            scrubResidualX = 0
            scrubResidualY = 0
            UIView.animate(withDuration: 0.18) {
                self.trackpadHUD.alpha = 0.0
                self.keyScrollView.alpha = 1.0
            }
        }
    }

    private func updateTrackpadHUDLabel() {
        let sign = totalScrubCols > 0 ? "+\(totalScrubCols)" : "\(totalScrubCols)"
        trackpadHUD.text = "  ◀ 光标触控板 \(sign) ▶  "
    }

    // MARK: - Key Slot Dispatch & Press-and-Hold Key Repeat

    func triggerSlot(_ slot: MobileTerminalKeySlot) {
        guard let tv = terminalView else { return }
        switch slot {
        case .ctrl, .alt, .cmd:
            let now = ProcessInfo.processInfo.systemUptime
            let prev = lastModifierTapTime[slot] ?? 0
            let isDoubleTap = (now - prev) < 0.32
            lastModifierTapTime[slot] = isDoubleTap ? 0 : now
            switch slot {
            case .ctrl: tv.ctrlModifierState.registerTap(doubleTap: isDoubleTap)
            case .alt: tv.altModifierState.registerTap(doubleTap: isDoubleTap)
            case .cmd: tv.cmdModifierState.registerTap(doubleTap: isDoubleTap)
            default: break
            }
            if isDoubleTap { rigidImpact.impactOccurred() } else { selectionFeedback.selectionChanged() }
        case .esc: tv.sendSpecialKey(.esc)
        case .tab: tv.sendSpecialKey(.tab)
        case .up: tv.sendSpecialKey(.up)
        case .down: tv.sendSpecialKey(.down)
        case .left: tv.sendSpecialKey(.left)
        case .right: tv.sendSpecialKey(.right)
        case .home: tv.sendSpecialKey(.home)
        case .end: tv.sendSpecialKey(.end)
        case .pageUp: tv.sendSpecialKey(.pageUp)
        case .pageDown: tv.sendSpecialKey(.pageDown)
        case .ctrlC: tv.sendSpecialKey(.ctrlC)
        case .ctrlD: tv.sendSpecialKey(.ctrlD)
        case .ctrlZ: tv.sendSpecialKey(.ctrlZ)
        case .ctrlL: tv.sendSpecialKey(.ctrlL)
        case .ctrlR: tv.sendSpecialKey(.ctrlR)
        case .pipe: tv.sendSpecialKey(.literal("|"))
        case .slash: tv.sendSpecialKey(.literal("/"))
        case .dash: tv.sendSpecialKey(.literal("-"))
        case .tilde: tv.sendSpecialKey(.literal("~"))
        case .underscore: tv.sendSpecialKey(.literal("_"))
        case .colon: tv.sendSpecialKey(.literal(":"))
        case .dollar: tv.sendSpecialKey(.literal("$"))
        case .ampersand: tv.sendSpecialKey(.literal("&"))
        case .paste: tv.requestPasteFromClipboard()
        }
    }

    func startKeyRepeat(for slot: MobileTerminalKeySlot) {
        stopKeyRepeat()
        lightImpact.impactOccurred()
        triggerSlot(slot)
        repeatTickCount = 0

        let delayItem = DispatchWorkItem { [weak self] in
            guard let self, !self.isTrackpadScrubbing else { return }
            self.scheduleRepeatTimer(slot: slot, interval: 0.055)
        }
        repeatDelayWorkItem = delayItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30, execute: delayItem)
    }

    private func scheduleRepeatTimer(slot: MobileTerminalKeySlot, interval: TimeInterval) {
        repeatTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            guard let self, !self.isTrackpadScrubbing else {
                self?.stopKeyRepeat()
                return
            }
            self.repeatTickCount += 1
            self.triggerSlot(slot)
            if self.repeatTickCount % 2 == 0 {
                self.selectionFeedback.selectionChanged()
            }
            // Accelerate smoothly after 12 repeats
            if self.repeatTickCount == 12 {
                self.scheduleRepeatTimer(slot: slot, interval: 0.032)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        repeatTimer = timer
    }

    public func stopKeyRepeat() {
        repeatDelayWorkItem?.cancel()
        repeatDelayWorkItem = nil
        repeatTimer?.invalidate()
        repeatTimer = nil
        repeatTickCount = 0
    }
}
#endif
