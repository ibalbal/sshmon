import SSHMonCore
import SwiftUI

private struct AirTTYRouteBadgeFixture: Identifiable {
    let title: String
    let subtitle: String
    let category: String
    var route: AirTTYRoute? = nil
    var state: AirTTYRouteBadgeState = .observing

    var id: String { title }

    var symbol: String {
        switch category {
        case "This Mac": "desktopcomputer"
        case "Mesh node": "point.3.connected.trianglepath.dotted"
        default: "server.rack"
        }
    }

    var detailContext: AirTTYRouteBadgeDetailContext {
        .init(destination: title, reason: Self.reason(for: route?.kind))
    }

    private static func reason(for kind: AirTTYRouteKind?) -> String? {
        switch kind {
        case .local: "The session runs on this device."
        case .direct: "A direct connection to the SSH host is available."
        case .lan: "A local network path to the device is available."
        case .meshDirect: "The two devices established a direct Mesh connection."
        case .meshRelay: "The devices could not establish a direct Mesh path."
        case .jump: "Saved SSH settings specify two jump hosts."
        case nil: nil
        }
    }

    static let local = Self(title: "This Mac", subtitle: "Local terminal", category: "This Mac", route: sample(.local))
    static let direct = Self(title: "build.studio", subtitle: "SSH host", category: "SSH host", route: sample(.direct, 32))
    static let lan = Self(title: "Mac Studio", subtitle: "Mesh node", category: "Mesh node", route: sample(.lan, 3, engine: .netd))
    static let meshDirect = Self(title: "Render Mini", subtitle: "Mesh node", category: "Mesh node", route: sample(.meshDirect, 68, engine: .netd))
    static let meshRelay = Self(title: "Build Runner", subtitle: "Mesh node", category: "Mesh node", route: sample(.meshRelay, 182, engine: .netd))
    static let jump = Self(title: "Build Archive", subtitle: "SSH host", category: "SSH host", route: sample(.jump, 96, engine: .openssh, via: ["ops-gateway", "build-bastion"]))
    static let jumpWithBypass = Self(title: jump.title, subtitle: jump.subtitle, category: jump.category, route: sample(.jump, 96, engine: .openssh, via: ["ops-gateway", "build-bastion"], bypass: true))
    static let bypass = Self(title: "qa.studio", subtitle: "SSH host", category: "SSH host", route: sample(.direct, 24, bypass: true))
    static let unknown = Self(title: "New session", subtitle: "Waiting for the first route update", category: "SSH host")
    static let disconnected = Self(title: "Bench Mini", subtitle: "Mesh node", category: "Mesh node", state: .disconnected)
    static let reconnecting = Self(title: "Render session", subtitle: "Connection interrupted", category: "SSH host", state: .reconnecting(waitedSeconds: 18))
    static let inactive = Self(title: "backup.studio", subtitle: "SSH host", category: "SSH host", state: .hidden)

    private static func sample(
        _ kind: AirTTYRouteKind, _ latency: Int = -1, engine: AirTTYEngine = .sshcore,
        via: [String]? = nil, bypass: Bool = false
    ) -> AirTTYRoute {
        AirTTYRoute(
            kind: kind, engine: kind == .local ? nil : engine, via: via,
            rttMs: latency, bypassTUN: bypass, interface: bypass ? "en0" : nil,
            peerService: engine == .netd ? .peer : nil,
            observedAt: Date(timeIntervalSince1970: 1_797_050_400)
        )
    }
}

enum AirTTYRouteBadgePrototypeScene: String, CaseIterable {
    case states, session, sidebar, fleet, mesh, details

    static var platformScenes: [Self] {
        #if os(macOS)
        allCases
        #else
        [.states, .session, .fleet, .details]
        #endif
    }

    var hasMatrix: Bool { self == .states || self == .details }

    var title: String {
        switch self {
        case .states: "Route states"
        case .session: "Terminal"
        case .sidebar: "Workbench"
        case .fleet: "Fleet"
        case .mesh: "Mesh Nodes"
        case .details: "Route Details"
        }
    }
}

struct AirTTYRouteBadgePrototype: View {
    let scene: AirTTYRouteBadgePrototypeScene
    var rendersDetailContent = false
    var startsAtEnd = false

    @State private var switchesToDirect = false
    @State private var demoReconnected = false
    @State private var showsDetailExample = true
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            switch scene {
            case .session: terminalScene
            case .sidebar: sidebarScene
            case .fleet: listScene(
                [.lan, .meshDirect, .jump, .inactive], header: "Devices and saved hosts",
                detail: fleetDetail, icon: "server.rack"
            )
            case .mesh: listScene(
                [.lan, .meshDirect, .meshRelay, .disconnected], header: "Devices on your Mesh",
                detail: "3 of 4 nodes connected", icon: "point.3.connected.trianglepath.dotted"
            )
            case .states: stateScene
            case .details: detailScene
            }
        }
        .foregroundStyle(.primary)
        .background(windowFill)
    }

    private var fleetDetail: String? {
        #if os(macOS)
        "3 routes available"
        #else
        nil
        #endif
    }

    private var stateScene: some View {
        page {
            listPanel {
                let states: [AirTTYRouteBadgeFixture] = [
                    .local, .direct, .lan, .meshDirect, .meshRelay, .jump,
                    .unknown, .disconnected, .bypass, demoReconnected ? .meshDirect : .reconnecting,
                ]
                ForEach(Array(states.enumerated()), id: \.offset) { index, state in
                    row(state, showSubtitle: false, reconnect: state.state == .reconnecting(waitedSeconds: 18) ? {
                        demoReconnected = true
                    } : nil)
                    if index < states.count - 1 { Divider() }
                }
            }
            let switchLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                : AnyLayout(HStackLayout(spacing: 14))
            switchLayout {
                RouteBadgeView(
                    route: switchesToDirect ? AirTTYRouteBadgeFixture.meshDirect.route : AirTTYRouteBadgeFixture.meshRelay.route,
                    state: .observing, detailContext: .init(destination: "Render Mini")
                )
                Button(action: { switchesToDirect.toggle() }) {
                    Text("Switch route")
                        .airttyConnectionPromptFont(.caption)
                        .frame(minWidth: AirTTYRouteBadgeMetrics.target, minHeight: AirTTYRouteBadgeMetrics.target)
                        .contentShape(.rect)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var terminalScene: some View {
        VStack(alignment: .leading, spacing: 0) {
            shellTitle
            Divider()
            terminal
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var shellTitle: some View {
        let active = AirTTYRouteBadgeFixture.bypass
        #if os(macOS)
        let layout = AnyLayout(HStackLayout(spacing: 12))
        #else
        let layout = AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
        #endif
        return layout {
            Text("qa.studio")
                .airttyConnectionPromptFont(.title2, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
            RouteBadgeView(route: active.route, state: active.state, detailContext: active.detailContext)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 22)
        .padding(.vertical, 10)
    }

    private var terminal: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("studio@qa:~/workspace")
                .foregroundStyle(Color(red: 0.51, green: 0.87, blue: 0.75))
            Text("$ git status --short")
            Text(" M Sources/Build.swift\n M Tests/BuildTests.swift")
            Text("$ git branch --show-current")
                .padding(.top, 8)
            Text("main")
            HStack(spacing: 7) {
                Text("$")
                Rectangle().fill(.white).frame(width: 8, height: 14).accessibilityHidden(true)
            }
        }
        .airttyConnectionPromptFont(.body, design: .monospaced)
        .foregroundStyle(.white)
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(red: 0.07, green: 0.09, blue: 0.12))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Terminal output")
    }

    private var sidebarScene: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 15) {
                Text("Workbench")
                    .airttyConnectionPromptFont(.title2, weight: .semibold)
                VStack(alignment: .leading, spacing: 12) {
                    Label("Inbox", systemImage: "tray")
                    Label("Projects", systemImage: "folder")
                }
                .airttyConnectionPromptFont(.callout)
                Divider()
                Text("Locations")
                    .airttyConnectionPromptFont(.caption, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                row(.local, showSubtitle: false)
                row(.lan, showSubtitle: false)
                row(.inactive, showSubtitle: false)
            }
            .frame(maxHeight: .infinity, alignment: .topLeading)
            .padding(18)
            .frame(width: 290)
            Divider()
            terminalScene
        }
    }

    private func listScene(
        _ devices: [AirTTYRouteBadgeFixture], header: String, detail: String?, icon: String
    ) -> some View {
        page {
            VStack(alignment: .leading, spacing: 4) {
                Label(header, systemImage: icon)
                    .airttyConnectionPromptFont(.headline, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                if let detail {
                    Text(detail)
                        .airttyConnectionPromptFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            listPanel {
                ForEach(devices) { device in
                    row(device)
                    if device.id != devices.last?.id { Divider() }
                }
            }
        }
    }

    private var detailScene: some View {
        let example = AirTTYRouteBadgeFixture.jumpWithBypass
        let context = AirTTYRouteBadgeDetailContext(
            source: "This device", destination: example.title, reason: example.detailContext.reason
        )
        return Group {
            if let route = example.route {
                if rendersDetailContent {
                    AirTTYRouteBadgeDetailView(route: route, context: context)
                        .background(panelFill)
                } else {
                    page {
                        HStack(spacing: 12) {
                            Text(example.title)
                                .airttyConnectionPromptFont(.headline, weight: .semibold)
                            RouteBadgeView(route: route, state: .observing, detailContext: context)
                                .airttyRouteBadgePresentation(isPresented: $showsDetailExample, route: route, context: context)
                        }
                    }
                }
            }
        }
    }

    static func detailFixture() -> (AirTTYRoute?, AirTTYRouteBadgeDetailContext) {
        let example = AirTTYRouteBadgeFixture.jumpWithBypass
        return (example.route, example.detailContext)
    }

    static func validateFixtures() throws {
        let examples: [AirTTYRouteBadgeFixture] = [.local, .direct, .lan, .meshDirect, .meshRelay, .jump, .jumpWithBypass, .bypass]
        for example in examples {
            try example.route?.validate()
        }
    }

    private func row(
        _ node: AirTTYRouteBadgeFixture, showSubtitle: Bool = true, reconnect: (() -> Void)? = nil
    ) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 14) {
                nodeLabel(node, showSubtitle: showSubtitle)
                Spacer(minLength: 0)
                badge(node, reconnect: reconnect)
                    .layoutPriority(1)
            }
            VStack(alignment: .leading, spacing: 4) {
                nodeLabel(node, showSubtitle: showSubtitle)
                badge(node, reconnect: reconnect)
                    .padding(.leading, 24)
            }
        }
        .padding(.vertical, scene == .states ? 3 : 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func nodeLabel(_ node: AirTTYRouteBadgeFixture, showSubtitle: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if scene != .states || !dynamicTypeSize.isAccessibilitySize {
                Image(systemName: node.symbol)
                    .imageScale(.medium)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: node.title)
                    .airttyConnectionPromptFont(.body, weight: .semibold)
                    .fixedSize(horizontal: false, vertical: true)
                if showSubtitle {
                    Text(verbatim: node.subtitle)
                        .airttyConnectionPromptFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func badge(_ node: AirTTYRouteBadgeFixture, reconnect: (() -> Void)?) -> some View {
        RouteBadgeView(route: node.route, state: node.state, detailContext: node.detailContext, reconnect: reconnect)
    }

    private func page<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(verbatim: scene.title)
                    .airttyConnectionPromptFont(.largeTitle, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                content()
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .defaultScrollAnchor(startsAtEnd ? .bottom : .top)
    }

    private func listPanel<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .background(panelFill, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.12))
            }
    }

    private var panelFill: Color {
        #if os(macOS)
        Color(nsColor: .textBackgroundColor)
        #else
        Color(uiColor: .secondarySystemGroupedBackground)
        #endif
    }

    private var windowFill: Color {
        #if os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color(uiColor: .systemGroupedBackground)
        #endif
    }
}
