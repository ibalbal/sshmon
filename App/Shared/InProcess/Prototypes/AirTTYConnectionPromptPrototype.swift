import SSHMonCore
import SwiftUI

/// Local preview harness. The live app has no entry point to this fixture.
struct AirTTYConnectionPromptPrototype: View {
    let scene: AirTTYConnectionPromptScene
    let language: AirTTYPrototypeLanguage
    let rendersSnapshot: Bool
    let showsSnapshotControl: Bool

    @State private var fixture: AirTTYConnectionPromptFixture
    @State private var showsWaitingHosts: Bool
    @State private var initialNoticeDismissed = false
    @State private var statusOverride: AirTTYPrototypeConnectionState?
    @State private var sampleInput = ""
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize

    init(
        scene: AirTTYConnectionPromptScene,
        language: AirTTYPrototypeLanguage = .english,
        rendersSnapshot: Bool = false,
        showsSnapshotControl: Bool = false
    ) {
        self.scene = scene
        self.language = language
        self.rendersSnapshot = rendersSnapshot
        self.showsSnapshotControl = showsSnapshotControl
        _fixture = State(initialValue: AirTTYConnectionPromptFixture(scene: scene, language: language))
        if case .queueDetails = scene {
            _showsWaitingHosts = State(initialValue: true)
        } else {
            _showsWaitingHosts = State(initialValue: false)
        }
    }

    private var status: AirTTYPrototypeConnectionState? {
        let state = statusOverride ?? (initialNoticeDismissed ? nil : scene.status)
        if case let .reconnecting(queuedBytes, full, seconds) = state {
            let total = min(65_536, queuedBytes + sampleInput.utf8.count)
            return .reconnecting(queuedBytes: total, queueFull: full || total == 65_536, elapsedSeconds: seconds)
        }
        if case let .serviceRestarting(queuedBytes) = state {
            return .serviceRestarting(queuedBytes: min(65_536, queuedBytes + sampleInput.utf8.count))
        }
        return state
    }

    private var pending: AirTTYPromptPresenter.Presentation { fixture.presenter.presentation }

    private var isRevoked: Bool {
        if case .revokedKey = scene { return !initialNoticeDismissed }
        return false
    }

    private var showsModal: Bool {
        pending.current != nil || isRevoked || status?.isModal == true
    }

    private var usesActiveTerminal: Bool {
        switch scene {
        case .backgroundQueue, .queueDetails, .reviewingQueue, .snapshotDismissed: true
        default: false
        }
    }

    private var host: String {
        usesActiveTerminal ? AirTTYConnectionPromptFixture.activeTerminal : AirTTYConnectionPromptFixture.destination
    }

    var body: some View {
        Group {
            if rendersSnapshot {
                snapshot
            } else {
                workspace
                    .sheet(isPresented: Binding(
                        get: { showsModal },
                        set: { if !$0 { dismissModal() } }
                    )) {
                        nativeSheet
                    }
            }
        }
        .environment(\.locale, language.locale)
        .environment(\.timeZone, TimeZone(secondsFromGMT: 0)!)
    }

    private var workspace: some View {
        HStack(spacing: 0) {
            #if os(macOS)
            sidebar
            Divider()
            #endif
            VStack(spacing: 0) {
                workspaceHeader
                Divider()
                if showsWaitingHosts, !pending.waiting.isEmpty {
                    waitingHosts
                    Divider()
                }
                if let status, status == .empty || status == .loading {
                    ScrollView {
                        statusView(status).padding(pagePadding)
                    }
                } else {
                    AirTTYPrototypeWorkspaceSurface(
                        surface: scene.surfaces, host: host, language: language,
                        blocksInput: status?.blocksInput == true, sampleInput: $sampleInput
                    )
                    .safeAreaInset(edge: statusEdge, spacing: 0) {
                        if let status, !status.isModal {
                            statusView(status)
                                .padding(pagePadding)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(.background)
                        }
                    }
                }
            }
        }
        .background(.background)
    }

    private var workspaceHeader: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                workspaceLabel
                Spacer(minLength: 12)
                if showsAttention { attentionButton }
            }
            VStack(alignment: .leading, spacing: 6) {
                workspaceLabel
                if showsAttention { attentionButton }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, pagePadding)
        .padding(.vertical, 12)
    }

    private var showsAttention: Bool { pending.queuedCount > 0 }

    private var workspaceLabel: some View {
        VStack(alignment: .leading, spacing: 2) {
            if status == .empty || status == .loading {
                Text(language.text("Connection Requests", "连接请求"))
                    .airttyPrototypeFont(.headline, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
            } else {
                Text(host).airttyPrototypeFont(.headline, weight: .semibold).accessibilityAddTraits(.isHeader)
                Text(scene.surfaces.fixtureTitle(language)).airttyPrototypeFont(.subheadline)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var attentionButton: some View {
        Button {
            #if os(iOS)
            showsWaitingHosts.toggle()
            #else
            fixture.beginReview()
            #endif
        } label: {
            Label(
                language.text("Needs You · \(pending.needsAttentionCount)", "需要你 · \(pending.needsAttentionCount)"),
                systemImage: "person.crop.circle.badge.exclamationmark"
            )
            .airttyPrototypeFont(.subheadline, weight: .semibold)
            .foregroundStyle(attentionInk)
            .padding(.horizontal, 12)
            #if os(iOS)
            .frame(minHeight: 44)
            #else
            .frame(minHeight: 28)
            #endif
            .background(attentionInk.opacity(colorScheme == .dark ? 0.16 : 0.10), in: Capsule())
        }
        .buttonStyle(.plain)
        .help(language.text("Review Waiting Hosts", "处理等待认证的主机"))
        .accessibilityHint(Self.isPhone
            ? language.text("Shows hosts waiting for authentication.", "显示等待认证的主机。")
            : language.text("Reviews one host at a time.", "每次处理一台主机。"))
    }

    private var waitingHosts: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(language.text("Waiting for Authentication", "等待认证的主机"))
                .airttyPrototypeFont(.headline, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
            ForEach(pending.waiting) { item in
                Label("\(item.prompt.username)@\(item.prompt.host)",
                      systemImage: "person.crop.circle.badge.exclamationmark")
                    .airttyPrototypeFont(.subheadline)
                    .foregroundStyle(attentionInk)
            }
            Button {
                showsWaitingHosts = false
                fixture.beginReview()
            } label: {
                Text(language.text("Review Next Host", "处理下一台主机"))
                    .airttyPrototypeFont(.body, weight: .semibold)
                    .frame(minHeight: Self.isPhone ? 44 : 28)
            }
            .buttonStyle(.bordered)
        }
        .padding(pagePadding)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var statusEdge: VerticalEdge {
        if case .reconnecting = status { return .top }
        if case .serviceRestarting = status { return .top }
        return .bottom
    }

    private var attentionInk: Color {
        colorScheme == .dark
            ? Color(red: 0.45, green: 0.89, blue: 0.84)
            : Color(red: 0.00, green: 0.34, blue: 0.32)
    }

    #if os(macOS)
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("AirTTY", systemImage: "terminal")
                .airttyPrototypeFont(.headline, weight: .semibold)
            VStack(alignment: .leading, spacing: 12) {
                Text(language.text("Hosts", "主机")).airttyPrototypeFont(.caption, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                hostRow(host, icon: "terminal", selected: true)
                if usesActiveTerminal {
                    ForEach(pending.waiting.map(\.prompt) + [pending.current?.prompt].compactMap { $0 }) { prompt in
                        hostRow("\(prompt.username)@\(prompt.host)", icon: "person.crop.circle.badge.exclamationmark")
                    }
                }
            }
            Spacer(minLength: 0)
            if showsSnapshotControl {
                Button(language.text("Simulate a New Snapshot", "模拟新快照")) { fixture.replaceSnapshot() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            }
        }
        .padding(18)
        .frame(width: typeSize.isAccessibilitySize ? 224 : 194, alignment: .leading)
        .background(.secondary.opacity(0.08))
    }

    private func hostRow(_ title: String, icon: String, selected: Bool = false) -> some View {
        Label(title, systemImage: icon)
            .airttyPrototypeFont(.subheadline)
            .foregroundStyle(selected ? Color.primary : attentionInk)
            .padding(.vertical, 6)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .accessibilityHint(selected ? "" : language.text("Needs you.", "需要你。"))
    }
    #endif

    private var snapshot: some View {
        GeometryReader { geometry in
            workspace
                .overlay(alignment: Self.isPhone ? .bottom : .top) {
                    if showsModal {
                        ZStack(alignment: Self.isPhone ? .bottom : .top) {
                            Color.black.opacity(colorScheme == .dark ? 0.54 : 0.31)
                            let width = Self.isPhone ? geometry.size.width : min(560, geometry.size.width - 32)
                            ViewThatFits(in: .vertical) {
                                styledSnapshotSheet(width: width, fitsContent: true)
                                styledSnapshotSheet(width: width, fitsContent: false)
                            }
                            .frame(maxHeight: geometry.size.height * (Self.isPhone ? 0.94 : 0.87),
                                   alignment: Self.isPhone ? .bottom : .top)
                            .padding(.top, Self.isPhone ? 0 : 24)
                        }
                    }
                }
        }
    }

    private func styledSnapshotSheet(width: CGFloat, fitsContent: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.isPhone ? 28 : 16)
        return snapshotSheet
            .frame(width: width)
            .fixedSize(horizontal: false, vertical: fitsContent)
            .background(.background, in: shape)
            .clipShape(shape)
            .shadow(color: .black.opacity(0.22), radius: 14, y: 4)
    }

    private var snapshotSheet: some View {
        VStack(spacing: 0) {
            if Self.isPhone {
                Capsule().fill(.secondary).frame(width: 34, height: 4)
                    .padding(.top, 8).accessibilityHidden(true)
            }
            modalContent
        }
    }

    private var nativeSheet: some View {
        #if os(iOS)
        modalContent
            .presentationDetents(status?.isModal == true && !typeSize.isAccessibilitySize ? [.medium, .large] : [.large])
            .presentationDragIndicator(.visible)
        #else
        modalContent
            .frame(minWidth: 440, idealWidth: 520, maxWidth: 580, maxHeight: 640)
        #endif
    }

    @ViewBuilder private var modalContent: some View {
        if let current = pending.current {
            let detail = authDetail
            AirTTYAuthenticationPrototype(
                content: .prompt(current.prompt),
                waitingCount: pending.queuedCount,
                language: language,
                rememberPasswordSupported: detail != .noKeychain,
                destination: detail == .jump ? AirTTYConnectionPromptFixture.destination : nil,
                externalSignInstruction: current.prompt.kind == .externalSign ? current.prompt.instruction : nil,
                startsAtReplacementConfirmation: detail == .replace
            ) { _ in
                fixture.removePrompt(current.prompt.id)
            }
            .id(current.id)
            if showsSnapshotControl {
                Button(language.text("Simulate a New Snapshot", "模拟新快照")) { fixture.replaceSnapshot() }
                    .padding(.bottom, 12)
            }
        } else if isRevoked {
            AirTTYAuthenticationPrototype(
                content: .revoked(host: "prod-1", username: "deploy"), language: language
            ) { _ in
                dismissModal()
            }
        } else if let status, status.isModal {
            statusView(status)
        }
    }

    private var authDetail: AirTTYConnectionPromptScene.AuthDetail {
        guard case let .authentication(_, detail) = scene else { return .standard }
        return detail
    }

    private func dismissModal() {
        if let current = pending.current { fixture.removePrompt(current.prompt.id) }
        initialNoticeDismissed = true
    }

    private func statusView(_ state: AirTTYPrototypeConnectionState) -> some View {
        AirTTYConnectionStatusPrototype(
            state: state, host: host, language: language,
            denialDetail: AirTTYConnectionPromptFixture.denialDetail
        ) { action in
            switch action {
            case .close: dismissModal()
            case .reconnectNow:
                sampleInput = ""
                statusOverride = .sessionReplaced
            case .openConnections:
                statusOverride = .loading
            }
        }
    }

    private var pagePadding: CGFloat { Self.isPhone ? 16 : 20 }

    private static var isPhone: Bool {
        #if os(iOS)
        true
        #else
        false
        #endif
    }
}
