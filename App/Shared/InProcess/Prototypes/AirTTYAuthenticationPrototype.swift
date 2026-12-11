import SSHMonCore
import SwiftUI

struct AirTTYAuthenticationPrototype: View {
    enum Content {
        case prompt(AirTTYPrompt)
        case revoked(host: String, username: String)

        var prompt: AirTTYPrompt? {
            guard case let .prompt(prompt) = self else { return nil }
            return prompt
        }

        var endpoint: String {
            let host: String
            let username: String
            switch self {
            case let .prompt(prompt):
                host = prompt.port == 22 ? prompt.host : "\(prompt.host):\(prompt.port)"
                username = prompt.username
            case let .revoked(revokedHost, revokedUser):
                host = revokedHost
                username = revokedUser
            }
            return username.isEmpty ? host : "\(username)@\(host)"
        }
    }

    let content: Content
    let waitingCount: Int
    let language: AirTTYPrototypeLanguage
    let rememberPasswordSupported: Bool
    let destination: String?
    let externalSignInstruction: String?
    let onAnswer: (AirTTYPromptAnswer) -> Void

    @State private var replacing: Bool
    @State private var responses: [String]
    @State private var remember = false
    @FocusState private var focusedQuestion: Int?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .callout) private var minimumFingerprintWidth = 182

    init(
        content: Content,
        waitingCount: Int = 0,
        language: AirTTYPrototypeLanguage,
        rememberPasswordSupported: Bool = true,
        destination: String? = nil,
        externalSignInstruction: String? = nil,
        startsAtReplacementConfirmation: Bool = false,
        onAnswer: @escaping (AirTTYPromptAnswer) -> Void
    ) {
        self.content = content
        self.waitingCount = waitingCount
        self.language = language
        self.rememberPasswordSupported = rememberPasswordSupported
        self.destination = destination
        self.externalSignInstruction = externalSignInstruction
        self.onAnswer = onAnswer
        _replacing = State(initialValue: startsAtReplacementConfirmation)
        let fieldCount = content.prompt?.kind == .challenge ? content.prompt?.questions?.count ?? 0 : 1
        _responses = State(initialValue: Array(repeating: "", count: fieldCount))
    }

    var body: some View {
        VStack(spacing: 0) {
            #if os(iOS)
            HStack {
                cancelButton
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.top, 6)
            #endif

            ViewThatFits(in: .vertical) {
                page.fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    page
                }
                .scrollBounceBehavior(.basedOnSize)
            }

            #if os(macOS)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    cancelButton
                    primaryButton
                }
                VStack(alignment: .trailing, spacing: 8) {
                    primaryButton
                    cancelButton
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, 24)
            .padding(.bottom, 20)
            #else
            primaryButton
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
            #endif
        }
        .frame(maxWidth: .infinity)
        .airttyPrototypeFont(.body)
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                let target = destination ?? content.endpoint
                Text(language.text("Connect to \(target)", "连接 \(target)"))
                    .airttyPrototypeFont(.title2, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                    .textSelection(.enabled)
                if let prompt = content.prompt, let hop = prompt.jumpHop {
                    Label(
                        language.text("Jump host \(hop + 1) · \(content.endpoint)", "第 \(hop + 1) 跳 · \(content.endpoint)"),
                        systemImage: "arrow.triangle.branch"
                    )
                    .airttyPrototypeFont(.callout)
                }
                if waitingCount > 0 {
                    Text(waitingLabel)
                        .airttyPrototypeFont(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Divider()
            switch content {
            case .revoked:
                sectionTitle(language.text("Host Fingerprint Revoked", "主机指纹已吊销"), icon: "xmark.shield", warning: true)
                Text(language.text(
                    "This host key was revoked. Ask the server administrator for a replacement key.",
                    "此主机密钥已吊销。请联系服务器管理员更换密钥。"
                ))
            case let .prompt(prompt):
                promptBody(prompt)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24)
        .padding(.top, 18)
        .padding(.bottom, 22)
    }

    private var waitingLabel: String {
        let english = waitingCount == 1 ? "1 other host waiting" : "\(waitingCount) other hosts waiting"
        return language.text(english, "还有 \(waitingCount) 台主机在等")
    }

    @ViewBuilder
    private func promptBody(_ prompt: AirTTYPrompt) -> some View {
        switch prompt.kind {
        case .hostKeyUnknown:
            sectionTitle(language.text("Verify Host Fingerprint", "核对主机指纹"), icon: "checkmark.shield")
            Text(language.text(
                "Compare this fingerprint with one from the server administrator. Trusting it saves the fingerprint for future connections.",
                "请与服务器管理员核对指纹。信任后，指纹会写入信任库，供以后连接时验证。"
            ))
            fingerprint(
                label: language.text("Host Fingerprint", "主机指纹"),
                algorithm: prompt.algorithm,
                value: prompt.fingerprint
            )
        case .hostKeyChanged:
            changedFingerprint(prompt)
        case .password, .passphrase, .oneTimeCode, .challenge:
            credentials(prompt)
        case .externalSign:
            sectionTitle(language.text("Confirm on Your Device", "在设备上确认"), icon: "key.horizontal")
            Text(externalSignInstruction ?? language.text(
                "Confirm the signing request on your device. If you’re using a security key, touch it when prompted.",
                "请在设备上确认签名请求。使用安全密钥时，请按设备提示轻触密钥。"
            ))
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
                Text(language.text("Waiting for your device…", "正在等待设备确认…"))
            }
            .airttyPrototypeFont(.callout)
        }
    }

    private func changedFingerprint(_ prompt: AirTTYPrompt) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionTitle(
                replacing ? language.text("Replace Host Fingerprint?", "替换主机指纹？")
                    : language.text("Host Fingerprint Changed", "主机指纹已变化"),
                icon: "exclamationmark.shield",
                warning: true
            )
            Text(replacing ? language.text(
                "Verify the new fingerprint with the administrator before replacing the saved one.",
                "请与管理员核对新指纹，再替换已保存的指纹。"
            ) : language.text(
                "Someone could be impersonating this host. Verify the new fingerprint with the administrator.",
                "可能有人在冒充这台主机。请与管理员核对新指纹。"
            ))
            AirTTYFingerprintComparisonLayout(minimumColumnWidth: minimumFingerprintWidth) {
                previousFingerprint(prompt)
                receivedFingerprint(prompt)
            }
            if prompt.fingerprint.isEmpty || prompt.previousFingerprint?.isEmpty != false {
                Text(language.text(
                    "One of the fingerprints is unavailable. Ask the server administrator to verify the host.",
                    "缺少可核对的指纹。请联系服务器管理员验证主机身份。"
                ))
                .airttyPrototypeFont(.callout)
            }
        }
    }

    private func previousFingerprint(_ prompt: AirTTYPrompt) -> some View {
        fingerprint(
            label: language.text("Saved Fingerprint", "已保存指纹"),
            algorithm: prompt.previousAlgorithm ?? "",
            value: prompt.previousFingerprint ?? ""
        )
    }

    private func receivedFingerprint(_ prompt: AirTTYPrompt) -> some View {
        fingerprint(
            label: language.text("New Fingerprint", "新指纹"),
            algorithm: prompt.algorithm,
            value: prompt.fingerprint
        )
    }

    private func fingerprint(label: String, algorithm: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).airttyPrototypeFont(.callout, weight: .semibold)
            if !algorithm.isEmpty {
                Text(algorithm).airttyPrototypeFont(.footnote, design: .monospaced)
            }
            Text(value.isEmpty ? language.text("Unavailable", "无法获取") : value)
                .airttyPrototypeFont(typeSize.isAccessibilitySize ? .caption2 : .footnote, design: .monospaced)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9).strokeBorder(.quaternary)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func credentials(_ prompt: AirTTYPrompt) -> some View {
        sectionTitle(credentialTitle(prompt.kind), icon: "lock")
        switch prompt.kind {
        case .password:
            Text(language.text("Enter the password for this host.", "请输入这台主机的密码。"))
        case .passphrase:
            Text(language.text("Enter the passphrase to unlock your SSH key.", "请输入口令以解锁你的 SSH 密钥。"))
            if let key = prompt.keyRef, !key.isEmpty {
                Text(key).airttyPrototypeFont(.callout, design: .monospaced).textSelection(.enabled)
            }
        case .oneTimeCode:
            Text(language.text("Enter the current code from your authenticator.", "请输入验证器当前显示的验证码。"))
        case .challenge:
            if !prompt.instruction.isEmpty {
                Text(prompt.instruction)
            }
        default:
            EmptyView()
        }

        let questions = questions(for: prompt)
        VStack(alignment: .leading, spacing: 12) {
            ForEach(questions.indices, id: \.self) { index in
                credentialField(questions[index], index: index, count: questions.count, kind: prompt.kind)
            }
        }

        VStack(alignment: .leading, spacing: 5) {
            Toggle(isOn: $remember) {
                Text(language.text("Remember in Keychain", "记住并存入钥匙串"))
                    #if os(iOS)
                    .frame(minHeight: 44, alignment: .leading)
                    #endif
            }
            .disabled(prompt.kind != .password || !rememberPasswordSupported)
            Text(rememberExplanation(for: prompt.kind))
                .airttyPrototypeFont(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func credentialTitle(_ kind: AirTTYPromptKind) -> String {
        switch kind {
        case .password: language.text("Host Password", "主机密码")
        case .passphrase: language.text("SSH Key Passphrase", "SSH 密钥口令")
        case .oneTimeCode: language.text("One-Time Code", "一次性验证码")
        default: language.text("Verification Questions", "验证问题")
        }
    }

    private func questions(for prompt: AirTTYPrompt) -> [AirTTYPromptQuestion] {
        if prompt.kind == .challenge { return prompt.questions ?? [] }
        let label = switch prompt.kind {
        case .password: language.text("Password", "密码")
        case .passphrase: language.text("Passphrase", "密钥口令")
        default: language.text("Verification Code", "验证码")
        }
        return [AirTTYPromptQuestion(text: label)]
    }

    private func credentialField(
        _ question: AirTTYPromptQuestion,
        index: Int,
        count: Int,
        kind: AirTTYPromptKind
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(question.text)
                .airttyPrototypeFont(.callout, weight: .medium)
                .accessibilityHidden(true)
            HStack(spacing: 8) {
                if question.echo {
                    TextField(question.text, text: $responses[index], prompt: Text(verbatim: " "))
                } else {
                    SecureField(question.text, text: $responses[index], prompt: Text(verbatim: " "))
                    Image(systemName: "lock")
                        .airttyPrototypeFont(.callout)
                        .accessibilityHidden(true)
                }
            }
            .textFieldStyle(.plain)
            .padding(.horizontal, 10)
            #if os(iOS)
            .frame(minHeight: 44)
            .textInputAutocapitalization(.never)
            .textContentType(kind == .oneTimeCode ? .oneTimeCode : nil)
            #else
            .frame(minHeight: 28)
            #endif
            .autocorrectionDisabled()
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(
                        focusedQuestion == index ? Color.accentColor : Color.primary.opacity(0.22),
                        lineWidth: focusedQuestion == index ? 2 : 1
                    )
                    .allowsHitTesting(false)
            }
            .focused($focusedQuestion, equals: index)
            .submitLabel(index + 1 < count ? .next : .done)
            .onSubmit {
                if index + 1 < count {
                    focusedQuestion = index + 1
                } else {
                    submit()
                }
            }
        }
    }

    private func rememberExplanation(for kind: AirTTYPromptKind) -> String {
        switch kind {
        case .password where rememberPasswordSupported:
            language.text("Save this password for future connections to this host.", "保存密码，供以后连接这台主机时使用。")
        case .password:
            language.text("Keychain is unavailable on this device.", "此设备目前无法使用钥匙串。")
        case .passphrase:
            language.text("AirTTY doesn’t save key passphrases.", "AirTTY 不保存密钥口令。")
        case .oneTimeCode:
            language.text("This code can be used only once.", "此验证码只能使用一次。")
        default:
            language.text("Answers can change with each connection.", "每次连接时，需要回答的问题及答案可能不同。")
        }
    }

    private func sectionTitle(_ title: String, icon: String, warning: Bool = false) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: icon)
                .foregroundStyle(warning ? Color.red : Color.primary)
        }
        .airttyPrototypeFont(.headline, weight: .semibold)
        .accessibilityAddTraits(.isHeader)
    }

    private var cancelButton: some View {
        Button(role: .cancel) {
            clearResponses()
            onAnswer(AirTTYPromptAnswer(promptID: content.prompt?.id, accepted: false, reason: .cancelled))
        } label: {
            Text(language.text("Cancel", "取消"))
                .airttyPrototypeFont(.body)
                #if os(iOS)
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                #else
                .frame(minWidth: 28, minHeight: 28)
                #endif
        }
        .controlSize(.large)
        .keyboardShortcut(.cancelAction)
    }

    @ViewBuilder private var primaryButton: some View {
        switch content {
        case .revoked:
            Button { submit() } label: {
                actionLabel(language.text("Trust and Connect", "信任并连接"))
            }
            .buttonStyle(.borderedProminent)
            .disabled(true)
        case let .prompt(prompt):
            if prompt.kind == .hostKeyChanged && replacing {
                Button(role: .destructive) { submit() } label: {
                    actionLabel(language.text("Replace and Trust", "替换并信任"))
                        .foregroundStyle(colorScheme == .dark ? Color(red: 1, green: 0.56, blue: 0.52)
                                         : Color(red: 0.65, green: 0.14, blue: 0.13))
                }
                .buttonStyle(.bordered)
                .disabled(!canSubmit)
            } else if prompt.kind != .externalSign {
                Button { submit() } label: {
                    actionLabel(primaryLabel(for: prompt.kind))
                }
                .buttonStyle(.borderedProminent)
                .tint(.airttyPrototypeActionFill)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSubmit)
            }
        }
    }

    private func actionLabel(_ title: String) -> some View {
        Text(title)
            .airttyPrototypeFont(.body, weight: .semibold)
            #if os(iOS)
            .frame(maxWidth: .infinity, minHeight: 44)
            #else
            .frame(minHeight: 28)
            #endif
    }

    private func primaryLabel(for kind: AirTTYPromptKind) -> String {
        switch kind {
        case .hostKeyUnknown: language.text("Trust and Connect", "信任并连接")
        case .hostKeyChanged: language.text("Review Replacement…", "核对并准备替换…")
        default: language.text("Continue", "继续")
        }
    }

    private var canSubmit: Bool {
        guard let prompt = content.prompt else { return false }
        switch prompt.kind {
        case .hostKeyUnknown: return !prompt.fingerprint.isEmpty
        case .hostKeyChanged: return !prompt.fingerprint.isEmpty && prompt.previousFingerprint?.isEmpty == false
        case .challenge: return !responses.isEmpty
        case .externalSign: return false
        default: return responses.first?.isEmpty == false
        }
    }

    private func submit() {
        guard canSubmit, let prompt = content.prompt else { return }
        if prompt.kind == .hostKeyChanged && !replacing {
            replacing = true
            return
        }
        let answer: AirTTYPromptAnswer
        switch prompt.kind {
        case .hostKeyUnknown, .hostKeyChanged:
            answer = AirTTYPromptAnswer(promptID: prompt.id, accepted: true)
        case .challenge:
            answer = AirTTYPromptAnswer(promptID: prompt.id, accepted: true, answers: responses)
        case .password, .passphrase, .oneTimeCode:
            answer = AirTTYPromptAnswer(
                promptID: prompt.id,
                accepted: true,
                secret: responses.first,
                remember: prompt.kind == .password && rememberPasswordSupported ? remember : nil
            )
        case .externalSign:
            return
        }
        clearResponses()
        onAnswer(answer)
    }

    private func clearResponses() {
        focusedQuestion = nil
        responses = responses.map { _ in "" }
        remember = false
    }
}
