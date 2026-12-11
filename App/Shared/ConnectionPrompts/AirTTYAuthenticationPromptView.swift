import SSHMonCore
import SwiftUI

struct AirTTYAuthenticationPromptView: View {
    let content: Content
    let waitingCount: Int
    let rememberPasswordSupported: Bool
    let destination: String?
    let externalSignInstruction: String?
    let isResponding: Bool
    let responseError: String?
    let onAnswer: (AirTTYPromptAnswer) -> Void

    @State private var replacing: Bool
    @State private var responses: [String]
    @State private var remember = false
    @FocusState private var focusedQuestion: Int?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.locale) private var locale

    private var copy: AirTTYConnectionPromptText { .init(locale: locale) }
    @ScaledMetric(relativeTo: .callout) private var minimumFingerprintWidth = 182

    init(
        content: Content,
        waitingCount: Int = 0,
        rememberPasswordSupported: Bool = true,
        destination: String? = nil,
        externalSignInstruction: String? = nil,
        startsAtReplacementConfirmation: Bool = false,
        isResponding: Bool = false,
        responseError: String? = nil,
        onAnswer: @escaping (AirTTYPromptAnswer) -> Void
    ) {
        self.content = content
        self.waitingCount = waitingCount
        self.rememberPasswordSupported = rememberPasswordSupported
        self.destination = destination
        self.externalSignInstruction = externalSignInstruction
        self.isResponding = isResponding
        self.responseError = responseError
        self.onAnswer = onAnswer
        _replacing = State(initialValue: startsAtReplacementConfirmation)
        let fieldCount = content.prompt?.kind == .challenge ? content.prompt?.questions?.count ?? 0 : 1
        _responses = State(initialValue: Array(repeating: "", count: fieldCount))
    }

    var body: some View {
        VStack(spacing: 0) {
            #if os(iOS)
            if !isReviewingReplacement {
                cancelButton
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.top, 6)
            }
            #endif

            #if os(iOS)
            if content.hasCredentialFields {
                // Keep the field alive when the keyboard changes the sheet's height.
                ScrollView { page }
                    .scrollBounceBehavior(.basedOnSize)
            } else {
                noneditablePage
            }
            #else
            noneditablePage
            #endif

            #if os(macOS)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    if !isReviewingReplacement { cancelButton }
                    primaryButton
                    if isReviewingReplacement { cancelButton }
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
            VStack(spacing: 8) {
                primaryButton
                if isReviewingReplacement { cancelButton }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
            #endif
        }
        .frame(maxWidth: .infinity)
        .airttyConnectionPromptFont(.body)
        .disabled(isResponding)
        #if os(macOS)
        .onExitCommand(perform: cancel)
        #endif
    }

    private var noneditablePage: some View {
        ViewThatFits(in: .vertical) {
            page.fixedSize(horizontal: false, vertical: true)
            ScrollView { page }
                .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                let target = destination ?? content.endpoint
                Text(copy("prompt.connectTo", target))
                    .airttyConnectionPromptFont(.title2, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                    .textSelection(.enabled)
                if let prompt = content.prompt, let hop = prompt.jumpHop {
                    Label(
                        copy("prompt.jumpHost", hop + 1, content.endpoint),
                        systemImage: "arrow.triangle.branch"
                    )
                    .airttyConnectionPromptFont(.callout)
                }
                if waitingCount > 0 {
                    Text(waitingLabel)
                        .airttyConnectionPromptFont(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Divider()
            switch content {
            case .revoked:
                sectionTitle(copy("prompt.fingerprintRevoked"), icon: "xmark.shield", warning: true)
                Text(copy("prompt.revokedGuidance"))
            case let .prompt(prompt):
                promptBody(prompt)
            }
            if let responseError { Text(responseError).foregroundStyle(.red) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24)
        .padding(.top, 18)
        .padding(.bottom, 22)
    }

    private var waitingLabel: String {
        waitingCount == 1 ? copy("prompt.waitingOne") : copy("prompt.waitingMany", waitingCount)
    }

    @ViewBuilder
    private func promptBody(_ prompt: AirTTYPrompt) -> some View {
        switch prompt.kind {
        case .hostKeyUnknown:
            sectionTitle(copy("prompt.verifyFingerprint"), icon: "checkmark.shield")
            Text(copy("prompt.verifyGuidance"))
            fingerprint(
                label: copy("prompt.fingerprint"),
                algorithm: prompt.algorithm,
                value: prompt.fingerprint
            )
        case .hostKeyChanged:
            changedFingerprint(prompt)
        case .challenge where !prompt.requiresAnswer:
            deviceConfirmation(instruction: nil)
        case .password, .passphrase, .oneTimeCode, .challenge:
            credentials(prompt)
        case .externalSign:
            deviceConfirmation(instruction: externalSignInstruction)
        }
    }

    @ViewBuilder
    private func deviceConfirmation(instruction: String?) -> some View {
        sectionTitle(copy("prompt.confirmDevice"), icon: "key.horizontal")
        Text(instruction ?? copy("prompt.confirmDeviceGuidance"))
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(copy("prompt.waitingForDevice"))
        }
        .airttyConnectionPromptFont(.callout)
    }
    private func changedFingerprint(_ prompt: AirTTYPrompt) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionTitle(
                replacing ? copy("prompt.replaceFingerprint")
                    : copy("prompt.fingerprintChanged"),
                icon: "exclamationmark.shield",
                warning: true
            )
            Text(replacing ? copy("prompt.confirmReplacement") : copy("prompt.impersonationRisk"))
            AirTTYFingerprintColumns(minimumColumnWidth: minimumFingerprintWidth) {
                previousFingerprint(prompt)
                receivedFingerprint(prompt)
            }
            if prompt.fingerprint.isEmpty || prompt.previousFingerprint?.isEmpty != false {
                Text(copy("prompt.missingFingerprint"))
                .airttyConnectionPromptFont(.callout)
            }
        }
    }

    private func previousFingerprint(_ prompt: AirTTYPrompt) -> some View {
        fingerprint(
            label: copy("prompt.savedFingerprint"),
            algorithm: prompt.previousAlgorithm ?? "",
            value: prompt.previousFingerprint ?? ""
        )
    }

    private func receivedFingerprint(_ prompt: AirTTYPrompt) -> some View {
        fingerprint(
            label: copy("prompt.newFingerprint"),
            algorithm: prompt.algorithm,
            value: prompt.fingerprint
        )
    }

    private func fingerprint(label: String, algorithm: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).airttyConnectionPromptFont(.callout, weight: .semibold)
            if !algorithm.isEmpty {
                Text(algorithm).airttyConnectionPromptFont(.footnote, design: .monospaced)
            }
            Text(value.isEmpty ? copy("prompt.unavailable") : value)
                .airttyConnectionPromptFont(typeSize.isAccessibilitySize ? .caption2 : .footnote, design: .monospaced)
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
            Text(copy("prompt.passwordGuidance"))
        case .passphrase:
            Text(copy("prompt.passphraseGuidance"))
            if let key = prompt.keyRef, !key.isEmpty {
                Text(key).airttyConnectionPromptFont(.callout, design: .monospaced).textSelection(.enabled)
            }
        case .oneTimeCode:
            Text(copy("prompt.oneTimeCodeGuidance"))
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
                Text(copy("prompt.rememberPassword"))
                    #if os(iOS)
                    .frame(minHeight: 44, alignment: .leading)
                    #endif
            }
            .disabled(prompt.kind != .password || !rememberPasswordSupported)
            .accessibilityIdentifier("airtty-remember-password")
            Text(rememberExplanation(for: prompt.kind))
                .airttyConnectionPromptFont(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func credentialTitle(_ kind: AirTTYPromptKind) -> String {
        switch kind {
        case .password: copy("prompt.hostPassword")
        case .passphrase: copy("prompt.sshKeyPassphrase")
        case .oneTimeCode: copy("prompt.oneTimeCode")
        default: copy("prompt.verificationQuestions")
        }
    }

    private func questions(for prompt: AirTTYPrompt) -> [AirTTYPromptQuestion] {
        if prompt.kind == .challenge { return prompt.questions ?? [] }
        let label = switch prompt.kind {
        case .password: copy("prompt.password")
        case .passphrase: copy("prompt.passphrase")
        default: copy("prompt.verificationCode")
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
                .airttyConnectionPromptFont(.callout, weight: .medium)
                .accessibilityHidden(true)
            HStack(spacing: 8) {
                if question.echo {
                    TextField(question.text, text: $responses[index], prompt: Text(verbatim: " "))
                        .accessibilityLabel(Text(question.text))
                        .focused($focusedQuestion, equals: index)
                } else {
                    SecureField(question.text, text: $responses[index], prompt: Text(verbatim: " "))
                        .accessibilityLabel(Text(question.text))
                        .focused($focusedQuestion, equals: index)
                    Image(systemName: "lock")
                        .airttyConnectionPromptFont(.callout)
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
            copy("prompt.savePasswordGuidance")
        case .password:
            copy("prompt.keychainUnavailable")
        case .passphrase:
            copy("prompt.passphraseNotSaved")
        case .oneTimeCode:
            copy("prompt.codeUsedOnce")
        default:
            copy("prompt.answersChange")
        }
    }

    private func sectionTitle(_ title: String, icon: String, warning: Bool = false) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: icon)
                .foregroundStyle(warning ? Color.red : Color.primary)
        }
        .airttyConnectionPromptFont(.headline, weight: .semibold)
        .accessibilityAddTraits(.isHeader)
    }
    private var isReviewingReplacement: Bool { content.prompt?.kind == .hostKeyChanged && !replacing }

    @ViewBuilder private var cancelButton: some View {
        let title = copy(content.prompt?.requiresAnswer == false ? "denial.close" : "prompt.cancel")
        if isReviewingReplacement {
            Button(role: .cancel, action: cancel) { actionLabel(title) }
                .buttonStyle(.borderedProminent)
                .tint(.airttyConnectionActionFill)
                .keyboardShortcut(.defaultAction)
        } else {
            Button(role: .cancel, action: cancel) { actionLabel(title) }
                .fixedSize(horizontal: true, vertical: false)
                .controlSize(.large)
                .keyboardShortcut(.cancelAction)
        }
    }

    private func cancel() {
        guard !isResponding else { return }
        clearResponses()
        onAnswer(AirTTYPromptAnswer(promptID: content.prompt?.id, accepted: false, reason: .cancelled))
    }

    @ViewBuilder private var primaryButton: some View {
        switch content {
        case .revoked:
            Button { submit() } label: {
                actionLabel(copy("prompt.trustAndConnect"))
            }
            .buttonStyle(.borderedProminent)
            .disabled(true)
        case let .prompt(prompt):
            if prompt.kind == .hostKeyChanged && replacing {
                Button(role: .destructive) { submit() } label: {
                    actionLabel(copy("prompt.replaceAndTrust"))
                        .foregroundStyle(colorScheme == .dark ? Color(red: 1, green: 0.56, blue: 0.52)
                                         : Color(red: 0.65, green: 0.14, blue: 0.13))
                }
                .buttonStyle(.bordered)
                .disabled(!canSubmit)
            } else if prompt.kind == .hostKeyChanged {
                Button(action: submit) { actionLabel(copy("prompt.reviewReplacement")) }
                    .buttonStyle(.bordered)
                    .disabled(!canSubmit)
            } else if prompt.kind != .externalSign && prompt.requiresAnswer {
                let title = prompt.kind == .hostKeyUnknown ? copy("prompt.trustAndConnect") : copy("prompt.continue")
                Button { submit() } label: {
                    actionLabel(title)
                }
                .buttonStyle(.borderedProminent)
                .tint(.airttyConnectionActionFill)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSubmit)
            }
        }
    }

    private func actionLabel(_ title: String) -> some View {
        Text(title)
            .airttyConnectionPromptFont(.body, weight: .semibold)
            #if os(iOS)
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
            #else
            .frame(minHeight: 28)
            #endif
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
        guard !isResponding, canSubmit, let prompt = content.prompt else { return }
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
