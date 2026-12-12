import SSHMonCore
import SwiftUI

/// `observing` with no route is an active session awaiting its first route event.
enum AirTTYRouteBadgeState: Equatable, Sendable {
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
    var reconnectingSince: Date? = nil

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
                status(AirTTYRouteL10n.waitingForRoute(languageCode: locale.identifier), symbol: "questionmark.circle")
            }
        case .disconnected:
            status(AirTTYRouteL10n.disconnected(languageCode: locale.identifier), symbol: "wifi.slash")
        case let .reconnecting(waitedSeconds):
            reconnecting(waitedSeconds)
        }
    }

    private func observedBadge(_ route: AirTTYRoute) -> some View {
        Button {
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
        .accessibilityHint(Text(verbatim: AirTTYRouteL10n.text(
            zhHans: "打开路由详情", en: "Opens route details", languageCode: locale.identifier
        )))
        .airttyRouteBadgePresentation(isPresented: $showsDetails, route: route, context: detailContext)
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
            HStack(spacing: 4) {
                Text(verbatim: route.displayName(languageCode: locale.identifier))
                    .fixedSize(horizontal: false, vertical: true)
                if route.bypassTUN {
                    Image(systemName: "arrow.right.to.line.compact")
                        .imageScale(.small)
                        .accessibilityHidden(true)
                }
            }
        } icon: {
            Image(systemName: route.symbolName)
        }
        .labelStyle(.titleAndIcon)
        .foregroundStyle(.primary)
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

    private func status(_ title: String, symbol: String) -> some View {
        Label {
            Text(verbatim: title)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol)
        }
        .labelStyle(.titleAndIcon)
        .foregroundStyle(.primary)
        .airttyConnectionPromptFont(.caption, weight: .medium)
    }

    private func reconnecting(_ waitedSeconds: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 4) {
                status(AirTTYRouteL10n.reconnecting(languageCode: locale.identifier), symbol: "arrow.clockwise")
                Group {
                    if let reconnectingSince {
                        HStack(spacing: 4) {
                            Text(verbatim: copy.waiting)
                            Text(reconnectingSince, style: .timer)
                        }
                    } else {
                        Text(verbatim: copy.waitingTime(waitedSeconds))
                            .accessibilityLabel(Text(verbatim: copy.spokenWaitingTime(waitedSeconds)))
                    }
                }
                .airttyConnectionPromptFont(.caption, design: .monospaced)
                .monospacedDigit()
            }
            .accessibilityElement(children: .combine)
            if let reconnect {
                Button(action: reconnect) {
                    Text(verbatim: AirTTYRouteL10n.text(
                        zhHans: "立即重连", en: "Reconnect Now", languageCode: locale.identifier
                    ))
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
    let locale: Locale

    private var speechLocale: Locale {
        Locale(identifier: AirTTYRouteL10n.text(zhHans: "zh-Hans", en: "en", languageCode: locale.identifier))
    }

    var proxyBypassed: String {
        AirTTYRouteL10n.text(zhHans: "已绕过代理", en: "Proxy bypassed", languageCode: locale.identifier)
    }

    func milliseconds(_ value: Int) -> String {
        "\(value.formatted(.number.locale(locale)))\u{00A0}ms"
    }

    var waiting: String {
        AirTTYRouteL10n.text(zhHans: "已等待", en: "Waiting", languageCode: locale.identifier)
    }

    func waitingTime(_ seconds: Int) -> String {
        let duration = Duration.seconds(max(0, seconds))
        let pattern: Duration.TimeFormatStyle.Pattern = seconds >= 3_600 ? .hourMinuteSecond : .minuteSecond
        let clock = duration.formatted(.time(pattern: pattern).locale(locale))
        return "\(waiting) \(clock)"
    }

    func spokenWaitingTime(_ seconds: Int) -> String {
        let duration = Duration.seconds(max(0, seconds)).formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .wide).locale(speechLocale)
        )
        return "\(waiting) \(duration)"
    }

    func routeAccessibility(_ route: AirTTYRoute) -> String {
        let name = route.displayName(languageCode: locale.identifier)
        guard route.kind != .local else { return name }
        let latency = if route.hasKnownRTT {
            AirTTYRouteL10n.text(
                zhHans: "延迟 \(route.rttMs) 毫秒", en: "Latency \(route.rttMs) milliseconds", languageCode: locale.identifier
            )
        } else {
            AirTTYRouteL10n.text(zhHans: "延迟未知", en: "Latency unknown", languageCode: locale.identifier)
        }
        var parts = [name, latency]
        if route.bypassTUN {
            parts.append(proxyBypassed)
        }
        return parts.joined(separator: AirTTYRouteL10n.text(zhHans: "，", en: ", ", languageCode: locale.identifier))
    }

    func latencyDetail(_ route: AirTTYRoute) -> String {
        guard route.kind != .local else {
            return AirTTYRouteL10n.text(zhHans: "不适用", en: "Not applicable", languageCode: locale.identifier)
        }
        guard route.hasKnownRTT else {
            return AirTTYRouteL10n.text(zhHans: "尚未测量", en: "Awaiting measurement", languageCode: locale.identifier)
        }
        let level = switch route.rttMs {
        case ..<50: AirTTYRouteL10n.text(zhHans: "低", en: "Low", languageCode: locale.identifier)
        case ..<150: AirTTYRouteL10n.text(zhHans: "中等", en: "Moderate", languageCode: locale.identifier)
        default: AirTTYRouteL10n.text(zhHans: "高", en: "High", languageCode: locale.identifier)
        }
        return "\(milliseconds(route.rttMs)) · \(level)"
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
                Text(verbatim: AirTTYRouteL10n.text(zhHans: "关闭", en: "Close", languageCode: locale.identifier))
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
                Text(verbatim: AirTTYRouteL10n.text(zhHans: "路由详情", en: "Route Details", languageCode: locale.identifier))
            } icon: {
                Image(systemName: route.symbolName)
                    .accessibilityHidden(true)
            }
            .airttyConnectionPromptFont(.title2, weight: .semibold)
            .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 8) {
                fieldTitle(AirTTYRouteL10n.text(zhHans: "路由链", en: "Route path", languageCode: locale.identifier))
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
                field(
                    AirTTYRouteL10n.text(zhHans: "引擎", en: "Engine", languageCode: locale.identifier),
                    route.engine?.displayName(languageCode: locale.identifier)
                )
                field(
                    AirTTYRouteL10n.text(zhHans: "网卡", en: "Network interface", languageCode: locale.identifier),
                    route.interface
                )
            }
            pairedFields {
                field(
                    AirTTYRouteL10n.text(zhHans: "往返延迟", en: "Round-trip latency", languageCode: locale.identifier),
                    copy.latencyDetail(route)
                )
                if route.bypassTUN {
                    field(
                        AirTTYRouteL10n.text(zhHans: "代理", en: "Proxy", languageCode: locale.identifier),
                        copy.proxyBypassed
                    )
                }
            }
            if let service = route.peerServiceDisplayName(languageCode: locale.identifier) {
                field(
                    AirTTYRouteL10n.text(zhHans: "服务", en: "Service", languageCode: locale.identifier),
                    service
                )
            }
            if let reason = context.reason, !reason.isEmpty {
                Divider()
                field(
                    AirTTYRouteL10n.text(zhHans: "选择原因", en: "Why this route", languageCode: locale.identifier),
                    reason
                )
            }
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
        return [context.source ?? AirTTYRouteL10n.text(zhHans: "此设备", en: "This device", languageCode: locale.identifier)]
            + (route.via ?? [])
            + [context.destination ?? AirTTYRouteL10n.text(zhHans: "目标主机", en: "Destination", languageCode: locale.identifier)]
    }

    private func fieldTitle(_ title: String) -> some View {
        Text(verbatim: title)
            .airttyConnectionPromptFont(.caption, weight: .semibold)
    }

    private func field(_ title: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            fieldTitle(title)
            Text(verbatim: value ?? AirTTYRouteL10n.text(zhHans: "未报告", en: "Not reported", languageCode: locale.identifier))
                .airttyConnectionPromptFont(.body)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
