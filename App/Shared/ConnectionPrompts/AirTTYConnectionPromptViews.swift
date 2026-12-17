import SSHMonCore
import SwiftUI

extension View {
    func airttyConnectionPrompts(owner: UUID? = nil, isActive: Bool = true) -> some View {
        modifier(AirTTYConnectionPromptSurface(owner: owner, enabled: isActive))
            .environment(\.airttyConnectionPromptOwner, owner)
    }
}

private enum AirTTYConnectionPromptOwnerKey: EnvironmentKey {
    static let defaultValue: UUID? = nil
}

extension EnvironmentValues {
    var airttyConnectionPromptOwner: UUID? {
        get { self[AirTTYConnectionPromptOwnerKey.self] }
        set { self[AirTTYConnectionPromptOwnerKey.self] = newValue }
    }
}

private struct AirTTYConnectionPromptSurface: ViewModifier {
    let owner: UUID?
    let enabled: Bool
    @State private var id = UUID()
    @State private var shown: AirTTYConnectionPresentation.Sheet?
    #if os(macOS)
    @Environment(\.appearsActive) private var windowActive
    #endif

    private var active: Bool {
        #if os(macOS)
        enabled && windowActive
        #else
        enabled
        #endif
    }

    func body(content: Content) -> some View {
        let model = AirTTYConnectionPresentation.shared
        content
            .onChange(of: active, initial: true) { _, active in
                #if os(iOS)
                if !active { model.deactivateSurface(id) }
                #endif
                if active { model.activateSurface(id, owner: owner) }
            }
            .onDisappear { model.deactivateSurface(id) }
            .onChange(of: model.sheet(on: id)?.id, initial: true) { _, _ in
                shown = model.sheet(on: id)
            }
            .sheet(item: Binding(
                get: { shown },
                set: { next in
                    if next == nil, let shown, model.sheet(on: id)?.id == shown.id { model.dismiss(shown) }
                    shown = next
                }
            )) { sheet in
                AirTTYConnectionPromptSheet(sheet: sheet)
            }
    }
}

struct AirTTYConnectionPromptSheet: View {
    let sheet: AirTTYConnectionPresentation.Sheet
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let model = AirTTYConnectionPresentation.shared
        Group {
            switch sheet {
            case .prompt(let item):
                AirTTYAuthenticationPromptView(
                    content: .prompt(item.prompt),
                    waitingCount: model.presentation.queuedCount,
                    rememberPasswordSupported: model.canRememberPassword(for: item),
                    destination: destination(for: item),
                    isResponding: model.answering == item.id,
                    responseError: model.responseError,
                    onAnswer: { model.answer($0, for: item) }
                )
                .task(id: item.id) {
                    if item.prompt.kind == .externalSign { await model.sign(item) }
                }
            case .failure(let failure):
                failureContent(failure)
            case .requests:
                AirTTYConnectionRequests(close: { model.dismiss(sheet) })
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 540, maxWidth: 620, minHeight: 250, maxHeight: 650)
        #else
        .presentationDetents(detents)
        .presentationDragIndicator(.visible)
        #endif
        .interactiveDismissDisabled(model.answering != nil)
    }

    #if os(iOS)
    private var detents: Set<PresentationDetent> {
        if case .failure = sheet, !typeSize.isAccessibilitySize { return [.medium, .large] }
        return [.large]
    }
    #endif

    @ViewBuilder
    private func failureContent(_ failure: AirTTYConnectionPresentation.OpenFailure) -> some View {
        let model = AirTTYConnectionPresentation.shared
        if failure.error.code == .hostKeyRevoked {
            AirTTYAuthenticationPromptView(
                content: .revoked(host: failure.host, username: failure.username),
                onAnswer: { _ in model.dismiss(sheet) }
            )
        } else {
            let state: AirTTYConnectionStatus = switch failure.error.code {
            case .authFailed: .authFailed
            case .authRequired: failure.error.authRequiredReason == .transportUnavailable ? .transportRecovering : .authRequired
            default: .openDenied(failure.error.reason ?? .notPermitted)
            }
            AirTTYConnectionStatusView(
                state: state,
                host: failure.username.isEmpty ? failure.host : "\(failure.username)@\(failure.host)",
                denialDetail: failure.error.detail,
                allowsOpenHost: false,
                action: { _ in model.dismiss(sheet) }
            )
        }
    }

    private func destination(for item: AirTTYPromptPresenter.Item) -> String? {
        guard item.prompt.jumpHop != nil, let target = item.target else { return nil }
        let host = target.host.isEmpty ? (target.sshConfigAlias ?? item.prompt.host) : target.host
        return target.username.isEmpty ? host : "\(target.username)@\(host)"
    }
}

struct AirTTYConnectionAttention: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var isExpanded = false

    var body: some View {
        let model = AirTTYConnectionPresentation.shared
        let count = model.presentation.needsAttentionCount
        if count > 0 {
            #if os(iOS)
            VStack(alignment: .leading, spacing: 4) {
                Button { isExpanded.toggle() } label: { badge(count) }
                    .buttonStyle(.plain)
                    .accessibilityHint(AirTTYConnectionText.string("attention.waitingHostsHint"))
                if isExpanded, !model.presentation.waiting.isEmpty {
                    waitingList(model)
                }
            }
            #else
            Button { model.review() } label: { badge(count) }
                .buttonStyle(.plain)
                .help(AirTTYConnectionText.string("attention.reviewWaitingHosts"))
            #endif
        }
        if model.passwordSaveFailed {
            HStack {
                Label(AirTTYConnectionText.string("authentication.passwordSaveFailed"), systemImage: "key.slash")
                Button(AirTTYConnectionText.string("denial.close")) { model.acknowledgePasswordSaveFailure() }
            }
        }
    }

    private func badge(_ count: Int) -> some View {
        Label(AirTTYConnectionText.string("attention.count", count), systemImage: "person.crop.circle.badge.exclamationmark")
            .font(.callout.weight(.semibold))
            .foregroundStyle(Color.airttyConnectionAttention(colorScheme))
            #if os(iOS)
            .frame(minHeight: 44)
            #else
            .frame(minHeight: 28)
            #endif
    }

    #if os(iOS)
    private func waitingList(_ model: AirTTYConnectionPresentation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(AirTTYConnectionText.string("attention.waitingHosts"), systemImage: "person.crop.circle")
                .font(.headline)
            ForEach(model.presentation.waiting) { item in
                Text(AirTTYAuthenticationPromptView.Content.prompt(item.prompt).endpoint)
                    .font(.callout)
            }
            Button(AirTTYConnectionText.string("attention.reviewNextHost")) {
                isExpanded = false
                model.review()
            }
            .buttonStyle(.bordered)
            .frame(minHeight: 44)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.background)
    }
    #endif
}

struct AirTTYWaitingForAuthentication: View {
    let owner: UUID
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let model = AirTTYConnectionPresentation.shared
        if model.presentation.waiting.contains(where: { $0.owner == owner }) {
            Button {
                model.review(owner: owner)
            } label: {
                Label(AirTTYConnectionText.string("attention.waitingContinue"), systemImage: "person.crop.circle.badge.exclamationmark")
                    .foregroundStyle(Color.airttyConnectionAttention(colorScheme))
                    #if os(iOS)
                    .frame(minHeight: 44)
                    #else
                    .frame(minHeight: 28)
                    #endif
            }
            .buttonStyle(.plain)
        }
    }
}

struct AirTTYConnectionRequests: View {
    let close: () -> Void

    var body: some View {
        let model = AirTTYConnectionPresentation.shared
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(AirTTYConnectionText.string("attention.requests"))
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(AirTTYConnectionText.string("denial.close"), action: close)
                    #if os(iOS)
                    .frame(minHeight: 44)
                    #endif
            }
            if model.presentation.waiting.isEmpty {
                AirTTYConnectionStatusView(state: model.availability, host: "")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(model.presentation.waiting) { item in
                            Text(AirTTYAuthenticationPromptView.Content.prompt(item.prompt).endpoint)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                Button(AirTTYConnectionText.string("attention.reviewNextHost")) { model.review() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
    }
}
