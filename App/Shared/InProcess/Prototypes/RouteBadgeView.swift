import SSHMonCore
import SwiftUI

/// `observing` with no route is an active session awaiting its first route event.
enum AirTTYRouteBadgeState: Equatable {
    case hidden
    case observing
    case disconnected
    case reconnecting(waitedSeconds: Int)
}

struct AirTTYRouteBadgeDetailContext {
    var source: String? = nil
    var destination: String? = nil
    var reason: String? = nil
}

struct RouteBadgeView: View {
    let route: AirTTYRoute?
    let state: AirTTYRouteBadgeState
    var detailContext = AirTTYRouteBadgeDetailContext()
    var reconnect: (() -> Void)? = nil

    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var showsDetails = false
    @State private var isHovering = false
    @FocusState private var isBadgeFocused: Bool

    private var copy: AirTTYRouteBadgeCopy { .init(locale: locale) }

    var body: some View {
        switch state {
        case .hidden:
            EmptyView()
        case .observing:
            if let route {
                observedBadge(route)
            } else {
                status(copy.text("等待路由", "Waiting for route"), symbol: "questionmark.circle")
            }
        case .disconnected:
            status(copy.text("已断开", "Disconnected"), symbol: "wifi.slash")
        case let .reconnecting(waitedSeconds):
            reconnecting(waitedSeconds)
        }
    }

    private func observedBadge(_ route: AirTTYRoute) -> some View {
        let badge = Button {
            showsDetails = true
        } label: {
            Group {
                if reduceMotion {
                    routeLabel(route)
                } else {
                    routeLabel(route)
                        .id(route.kind)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: route.kind)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.primary.opacity(isHovering ? 0.12 : 0.055), in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(stroke, lineWidth: isBadgeFocused ? 2 : 1)
            }
            .frame(minWidth: AirTTYRouteBadgeMetrics.target, minHeight: AirTTYRouteBadgeMetrics.target)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focused($isBadgeFocused)
        .onHover { isHovering = $0 }
        .accessibilityLabel(Text(verbatim: copy.routeAccessibility(route)))
        .accessibilityHint(Text(verbatim: copy.text("打开路由详情", "Opens route details")))
        .airttyRouteBadgePresentation(isPresented: $showsDetails, route: route, context: detailContext)

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                badge
                if route.bypassTUN { bypassLabel }
            }
            VStack(alignment: .leading, spacing: 0) {
                badge
                if route.bypassTUN { bypassLabel }
            }
        }
    }

    private var stroke: Color {
        isBadgeFocused ? .accentColor : .primary.opacity(contrast == .increased ? 0.55 : 0.24)
    }

    private func routeLabel(_ route: AirTTYRoute) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                routeName(route)
                latency(route)
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 2) {
                routeName(route)
                latency(route)
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 2) {
                routeName(route)
                latency(route)
            }
        }
    }

    private func routeName(_ route: AirTTYRoute) -> some View {
        Label {
            Text(verbatim: route.displayName(languageCode: locale.identifier))
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: route.symbolName)
        }
        .airttyConnectionPromptFont(.caption, weight: .semibold)
    }

    @ViewBuilder
    private func latency(_ route: AirTTYRoute) -> some View {
        if route.hasKnownRTT, route.kind != .local {
            Text(verbatim: copy.milliseconds(route.rttMs))
                .airttyConnectionPromptFont(.caption, weight: .medium, design: .monospaced)
                .monospacedDigit()
        }
    }

    private var bypassLabel: some View {
        status(copy.text("已绕过代理", "Proxy bypassed"), symbol: "arrow.right.to.line.compact")
            .accessibilityHidden(true)
    }

    private func status(_ title: String, symbol: String) -> some View {
        Label {
            Text(verbatim: title)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol)
        }
        .airttyConnectionPromptFont(.caption, weight: .medium)
    }

    private func reconnecting(_ waitedSeconds: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 4) {
                status(copy.text("正在重新连接…", "Reconnecting…"), symbol: "arrow.clockwise")
                Text(verbatim: copy.waitingTime(waitedSeconds))
                    .airttyConnectionPromptFont(.caption, design: .monospaced)
                    .monospacedDigit()
                    .accessibilityLabel(Text(verbatim: copy.spokenWaitingTime(waitedSeconds)))
            }
            .accessibilityElement(children: .combine)
            if let reconnect {
                Button(action: reconnect) {
                    Text(verbatim: copy.text("立即重连", "Reconnect Now"))
                        .airttyConnectionPromptFont(.caption, weight: .semibold)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minWidth: AirTTYRouteBadgeMetrics.target, minHeight: AirTTYRouteBadgeMetrics.target)
                        .contentShape(.rect)
                }
                .buttonStyle(.bordered)
            }
        }
    }
}

enum AirTTYRouteBadgeMetrics {
    #if os(macOS)
    static let target: CGFloat = 28
    #else
    static let target: CGFloat = 44
    #endif
}

private struct AirTTYRouteBadgeCopy {
    var locale: Locale

    func text(_ zh: String, _ en: String) -> String {
        locale.language.languageCode?.identifier == "zh" ? zh : en
    }

    func milliseconds(_ value: Int) -> String {
        "\(value.formatted(.number.locale(locale)))\u{00A0}ms"
    }

    func waitingTime(_ seconds: Int) -> String {
        let duration = Duration.seconds(max(0, seconds))
        let pattern: Duration.TimeFormatStyle.Pattern = seconds >= 3_600 ? .hourMinuteSecond : .minuteSecond
        let clock = duration.formatted(.time(pattern: pattern).locale(locale))
        return text("已等待 \(clock)", "Waiting \(clock)")
    }

    func spokenWaitingTime(_ seconds: Int) -> String {
        let duration = Duration.seconds(max(0, seconds)).formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .wide).locale(locale)
        )
        return text("已等待 \(duration)", "Waiting \(duration)")
    }

    func routeAccessibility(_ route: AirTTYRoute) -> String {
        let name = route.displayName(languageCode: locale.identifier)
        guard route.kind != .local else { return name }
        let latency = if route.hasKnownRTT {
            text("延迟 \(route.rttMs) 毫秒", "Latency \(route.rttMs) milliseconds")
        } else {
            text("延迟未知", "Latency unknown")
        }
        var parts = [name, latency]
        if route.bypassTUN {
            parts.append(text("已绕过代理", "Proxy bypassed"))
        }
        return parts.joined(separator: text("，", ", "))
    }

    func latencyDetail(_ route: AirTTYRoute) -> String {
        switch route.rttMs {
        case _ where route.kind == .local:
            text("不适用", "Not applicable")
        case ..<0:
            text("尚未测量", "Awaiting measurement")
        case ..<50:
            text("\(milliseconds(route.rttMs)) · 低", "\(milliseconds(route.rttMs)) · Low")
        case ..<150:
            text("\(milliseconds(route.rttMs)) · 中等", "\(milliseconds(route.rttMs)) · Moderate")
        default:
            text("\(milliseconds(route.rttMs)) · 高", "\(milliseconds(route.rttMs)) · High")
        }
    }
}

extension View {
    func airttyRouteBadgePresentation(
        isPresented: Binding<Bool>, route: AirTTYRoute, context: AirTTYRouteBadgeDetailContext
    ) -> some View {
        #if os(macOS)
        popover(isPresented: isPresented, arrowEdge: .bottom) {
            AirTTYRouteBadgeDetailView(route: route, context: context)
        }
        #else
        sheet(isPresented: isPresented) {
            AirTTYRouteBadgeDetailView(route: route, context: context)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        #endif
    }
}

struct AirTTYRouteBadgeDetailView: View {
    let route: AirTTYRoute
    let context: AirTTYRouteBadgeDetailContext

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var copy: AirTTYRouteBadgeCopy { .init(locale: locale) }

    var body: some View {
        #if os(macOS)
        ScrollView {
            fields
        }
        .frame(width: 420, height: dynamicTypeSize.isAccessibilitySize ? 520 : 410)
        #else
        VStack(alignment: .leading, spacing: 0) {
            Button(action: { dismiss() }) {
                Text(verbatim: copy.text("关闭", "Close"))
                    .airttyConnectionPromptFont(.body, weight: .semibold)
                    .frame(minWidth: AirTTYRouteBadgeMetrics.target, minHeight: AirTTYRouteBadgeMetrics.target)
            }
            .tint(.primary)
            .padding(.horizontal, 22)
            .padding(.top, 12)
            ScrollView {
                fields
            }
        }
        #endif
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(verbatim: copy.text("路由详情", "Route Details"))
            } icon: {
                Image(systemName: route.symbolName)
                    .accessibilityHidden(true)
            }
            .airttyConnectionPromptFont(.title2, weight: .semibold)
            .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 8) {
                fieldTitle(copy.text("路由链", "Route path"))
                Text(verbatim: route.displayName(languageCode: locale.identifier))
                    .airttyConnectionPromptFont(.body, weight: .semibold)
                let hops = routeHops
                if !hops.isEmpty {
                    ForEach(hops.indices, id: \.self) { index in
                        Label {
                            Text(verbatim: hops[index])
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: index == 0 ? "circle" : "arrow.turn.down.right")
                                .accessibilityHidden(true)
                        }
                        .airttyConnectionPromptFont(.callout)
                    }
                }
            }
            Divider()
            pairedFields {
                field(copy.text("引擎", "Engine"), route.engine?.displayName(languageCode: locale.identifier))
                field(copy.text("网卡", "Network interface"), route.interface)
            }
            pairedFields {
                field(copy.text("往返延迟", "Round-trip latency"), copy.latencyDetail(route))
                if route.bypassTUN {
                    field(copy.text("代理", "Proxy"), copy.text("已绕过代理", "Proxy bypassed"))
                }
            }
            if let service = route.peerServiceDisplayName(languageCode: locale.identifier) {
                field(copy.text("服务", "Service"), service)
            }
            Divider()
            field(copy.text("选择原因", "Why this route"), context.reason)
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pairedFields<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 22) { content() }
                .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 12) { content() }
        }
    }

    private var routeHops: [String] {
        guard route.kind != .local else { return [] }
        return [context.source ?? copy.text("此设备", "This device")]
            + (route.via ?? [])
            + [context.destination ?? copy.text("目标主机", "Destination")]
    }

    private func fieldTitle(_ title: String) -> some View {
        Text(verbatim: title)
            .airttyConnectionPromptFont(.caption, weight: .semibold)
    }

    private func field(_ title: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            fieldTitle(title)
            Text(verbatim: value ?? copy.text("未报告", "Not reported"))
                .airttyConnectionPromptFont(.body)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
