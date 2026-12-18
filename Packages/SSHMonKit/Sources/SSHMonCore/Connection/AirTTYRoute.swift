import Foundation
import SSHMonShared

// MARK: - Localization Helper

/// Route labels use the same language in app views, summaries and accessibility output.
public enum AirTTYRouteL10n {
    public static func text(zhHans: String, en: String, languageCode: String? = nil) -> String {
        (languageCode ?? L10n.resolvedLanguageCode).lowercased().hasPrefix("zh") ? zhHans : en
    }

    public static func waitingForRoute(languageCode: String) -> String {
        text(zhHans: "等待路由", en: "Waiting for route", languageCode: languageCode)
    }

    public static func disconnected(languageCode: String) -> String {
        text(zhHans: "已断开", en: "Disconnected", languageCode: languageCode)
    }

    public static func reconnecting(languageCode: String) -> String {
        text(zhHans: "正在重新连接…", en: "Reconnecting…", languageCode: languageCode)
    }
}

// MARK: - Route Wire Enums

/// 唯一传输路径枚举（P1-00 §7 #5 冻结裁定：6 种路径，已移除 `hostSSH`）。
public enum AirTTYRouteKind: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case local
    case direct
    case lan
    case meshDirect
    case meshRelay
    case jump

    /// 当前应用语言下的本地化路由名称（支持中英文）。
    public var displayName: String {
        displayName(languageCode: nil)
    }

    /// 指定语言代码下的本地化路由名称（`zh*` 返回简体中文，其余返回英文或 `.main` 目录译文）。
    public func displayName(languageCode: String? = nil) -> String {
        switch self {
        case .local:
            return AirTTYRouteL10n.text(zhHans: "本机", en: "Local", languageCode: languageCode)
        case .direct:
            return AirTTYRouteL10n.text(zhHans: "直连", en: "Direct", languageCode: languageCode)
        case .lan:
            return AirTTYRouteL10n.text(zhHans: "局域网", en: "LAN", languageCode: languageCode)
        case .meshDirect:
            return AirTTYRouteL10n.text(zhHans: "Mesh 直连", en: "Mesh Direct", languageCode: languageCode)
        case .meshRelay:
            return AirTTYRouteL10n.text(zhHans: "Mesh 中继", en: "Mesh Relay", languageCode: languageCode)
        case .jump:
            return AirTTYRouteL10n.text(zhHans: "跳板", en: "Jump", languageCode: languageCode)
        }
    }

    /// 与该传输路径对应的 SF Symbol 名称。
    public var symbolName: String {
        switch self {
        case .lan:
            return "wifi"
        case .direct:
            return "globe"
        case .meshDirect:
            return "point.3.connected.trianglepath.dotted"
        case .meshRelay:
            return "arrow.triangle.branch"
        case .jump:
            return "arrow.turn.down.right"
        case .local:
            return "desktopcomputer"
        }
    }

    /// 当前应用语言下的无障碍路径名称。
    public var accessibilityLabel: String {
        accessibilityLabel(languageCode: nil)
    }

    /// 指定语言代码下的无障碍路径名称。
    public func accessibilityLabel(languageCode: String? = nil) -> String {
        displayName(languageCode: languageCode)
    }
}

/// 连接内核执行引擎（P1-00 §7 #6 & §8 Q1）。
/// `local` 路由无引擎（在 `AirTTYRoute` / `AirTTYRouteStep` 中为 `nil`）；
/// `netd` 仅可与 `peerService == .peer` 及 `lan` / `meshDirect` / `meshRelay` 组合。
public enum AirTTYEngine: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case sshcore
    case openssh
    case netd

    public var displayName: String {
        displayName(languageCode: nil)
    }

    public func displayName(languageCode: String? = nil) -> String {
        switch self {
        case .sshcore:
            return AirTTYRouteL10n.text(zhHans: "内建引擎", en: "Built-in Engine", languageCode: languageCode)
        case .openssh:
            return AirTTYRouteL10n.text(zhHans: "系统 OpenSSH", en: "System OpenSSH", languageCode: languageCode)
        case .netd:
            return AirTTYRouteL10n.text(zhHans: "netd 原生", en: "Native netd", languageCode: languageCode)
        }
    }
}

/// Mesh 目标服务意图 / 观测结果（P1-00 §7 #5 & §8 Q1：仅 Mesh 目标填写，不在徽标主位展示）。
public enum AirTTYPeerService: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case hostSSH
    case subnet
    case peer

    public var displayName: String {
        displayName(languageCode: nil)
    }

    public func displayName(languageCode: String? = nil) -> String {
        switch self {
        case .hostSSH:
            return AirTTYRouteL10n.text(zhHans: "节点 SSH", en: "Host SSH", languageCode: languageCode)
        case .subnet:
            return AirTTYRouteL10n.text(zhHans: "子网直连", en: "Subnet", languageCode: languageCode)
        case .peer:
            return AirTTYRouteL10n.text(zhHans: "设备直连（无需 SSH）", en: "Device (no SSH)", languageCode: languageCode)
        }
    }
}

/// 单目标或单主机的 TUN 绕过三态覆盖（P1-00 §1 & §7 #4）。
/// 按裁定 4，JSON 空串 `""` 解码时归一化为 `.inherit`，其余非法值抛出解码错误。
public enum AirTTYBypassOverride: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case inherit
    case on
    case off

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        if raw.isEmpty {
            self = .inherit
            return
        }
        guard let value = Self(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid bypassOverride value: \(raw)"
            )
        }
        self = value
    }

    public var displayName: String {
        displayName(languageCode: nil)
    }

    public func displayName(languageCode: String? = nil) -> String {
        switch self {
        case .inherit:
            return AirTTYRouteL10n.text(zhHans: "跟随全局", en: "Inherit", languageCode: languageCode)
        case .on:
            return AirTTYRouteL10n.text(zhHans: "开启绕过", en: "On", languageCode: languageCode)
        case .off:
            return AirTTYRouteL10n.text(zhHans: "关闭绕过", en: "Off", languageCode: languageCode)
        }
    }
}

// MARK: - Route Validation

/// 路由组合不变量校验错误（与 Go `proto.RouteInfo.Validate` / `RouteStep.Validate` 对齐）。
public enum AirTTYRouteValidationError: Error, LocalizedError, Equatable, Sendable {
    case localRouteMustOmitEngine(AirTTYEngine)
    case localRouteMustOmitPeerService(AirTTYPeerService)
    case localRouteMustOmitTransportFields
    case netdAndPeerServiceMustBePaired(engine: AirTTYEngine?, peerService: AirTTYPeerService?)
    case netdRequiresMeshOrLANRoute(AirTTYRouteKind)
    case remoteRouteRequiresSSHEngine(AirTTYRouteKind)
    case directRouteMustOmitPeerService(AirTTYPeerService)
    case invalidRTT(Int)

    public var errorDescription: String? {
        switch self {
        case let .localRouteMustOmitEngine(engine):
            return "local route must have nil engine, got \(engine.rawValue)"
        case let .localRouteMustOmitPeerService(service):
            return "local route must have nil peerService, got \(service.rawValue)"
        case .localRouteMustOmitTransportFields:
            return "local route cannot set bypassTUN, interface, or via"
        case let .netdAndPeerServiceMustBePaired(engine, service):
            return "engine netd and peerService peer must be used together (got engine \(engine?.rawValue ?? ""), peerService \(service?.rawValue ?? ""))"
        case let .netdRequiresMeshOrLANRoute(kind):
            return "engine netd requires a lan/meshDirect/meshRelay route, got \(kind.rawValue)"
        case let .remoteRouteRequiresSSHEngine(kind):
            return "route kind \(kind.rawValue) requires engine sshcore or openssh"
        case let .directRouteMustOmitPeerService(service):
            return "direct route must not set peerService \(service.rawValue)"
        case let .invalidRTT(rttMs):
            return "rttMs must be >= -1, got \(rttMs)"
        }
    }
}

private func validateRouteCombination(
    kind: AirTTYRouteKind,
    engine: AirTTYEngine?,
    peerService: AirTTYPeerService?
) throws {
    if kind == .local {
        if let engine {
            throw AirTTYRouteValidationError.localRouteMustOmitEngine(engine)
        }
        if let peerService {
            throw AirTTYRouteValidationError.localRouteMustOmitPeerService(peerService)
        }
        return
    }
    if engine == .netd || peerService == .peer {
        guard engine == .netd, peerService == .peer else {
            throw AirTTYRouteValidationError.netdAndPeerServiceMustBePaired(
                engine: engine,
                peerService: peerService
            )
        }
        guard kind == .lan || kind == .meshDirect || kind == .meshRelay else {
            throw AirTTYRouteValidationError.netdRequiresMeshOrLANRoute(kind)
        }
        return
    }
    guard engine == .sshcore || engine == .openssh else {
        throw AirTTYRouteValidationError.remoteRouteRequiresSSHEngine(kind)
    }
    if kind == .direct, let peerService {
        throw AirTTYRouteValidationError.directRouteMustOmitPeerService(peerService)
    }
}

// MARK: - Route Observation & Plan Models

/// 一次已建立或已观测连接的路由信息（对应 Go `proto.RouteInfo`）。
public struct AirTTYRoute: Codable, Hashable, Sendable, Equatable {
    public var kind: AirTTYRouteKind
    public var engine: AirTTYEngine?
    public var via: [String]?
    public var rttMs: Int
    public var bypassTUN: Bool
    public var interface: String?
    public var peerService: AirTTYPeerService?
    public var observedAt: Date

    public init(
        kind: AirTTYRouteKind,
        engine: AirTTYEngine? = nil,
        via: [String]? = nil,
        rttMs: Int = -1,
        bypassTUN: Bool = false,
        interface: String? = nil,
        peerService: AirTTYPeerService? = nil,
        observedAt: Date
    ) {
        self.kind = kind
        self.engine = engine
        self.via = via
        self.rttMs = rttMs
        self.bypassTUN = bypassTUN
        self.interface = interface
        self.peerService = peerService
        self.observedAt = observedAt
    }

    /// 校验冻结的 `(kind, engine, peerService)` 组合、`rttMs >= -1` 与 `local` 约束。
    public func validate() throws {
        try validateRouteCombination(kind: kind, engine: engine, peerService: peerService)
        if rttMs < -1 {
            throw AirTTYRouteValidationError.invalidRTT(rttMs)
        }
        if kind == .local, bypassTUN || !(interface ?? "").isEmpty || !(via ?? []).isEmpty {
            throw AirTTYRouteValidationError.localRouteMustOmitTransportFields
        }
    }

    /// 是否已观测到有效往返延迟（`-1` 表示未知）。
    public var hasKnownRTT: Bool {
        rttMs >= 0
    }

    /// 本地化传输路径名称（仅显示传输路径，不含 `peerService`）。
    public var displayName: String {
        kind.displayName
    }

    /// 指定语言代码下的本地化传输路径名称。
    public func displayName(languageCode: String? = nil) -> String {
        kind.displayName(languageCode: languageCode)
    }

    /// 详情弹窗中展示的 Mesh 服务本地化名称（`peer` 为「设备直连（无需 SSH）」/ `Device (no SSH)`）。
    public var peerServiceDisplayName: String? {
        peerService?.displayName
    }

    /// 指定语言代码下的 Mesh 服务详情名称。
    public func peerServiceDisplayName(languageCode: String? = nil) -> String? {
        peerService?.displayName(languageCode: languageCode)
    }

    /// 对应的 SF Symbol 名称。
    public var symbolName: String {
        kind.symbolName
    }

    /// 无障碍朗读文案，包含路径、延迟与是否绕过 TUN 代理。
    /// 例如：`局域网，延迟 3 毫秒，已绕过代理` / `LAN, latency 3 ms, proxy bypassed`。
    public var accessibilityLabel: String {
        accessibilityLabel(languageCode: nil)
    }

    /// 指定语言代码下的无障碍朗读文案。
    public func accessibilityLabel(languageCode: String? = nil) -> String {
        let routeLabel = kind.displayName(languageCode: languageCode)
        let latencyLabel: String
        if rttMs >= 0 {
            latencyLabel = AirTTYRouteL10n.text(
                zhHans: "延迟 \(rttMs) 毫秒", en: "latency \(rttMs) ms", languageCode: languageCode
            )
        } else {
            latencyLabel = AirTTYRouteL10n.text(zhHans: "延迟未知", en: "latency unknown", languageCode: languageCode)
        }
        let bypassLabel: String
        if bypassTUN {
            bypassLabel = AirTTYRouteL10n.text(
                zhHans: "已绕过代理",
                en: "proxy bypassed",
                languageCode: languageCode
            )
        } else {
            bypassLabel = AirTTYRouteL10n.text(
                zhHans: "未绕过代理",
                en: "proxy not bypassed",
                languageCode: languageCode
            )
        }
        let separator = AirTTYRouteL10n.text(zhHans: "，", en: ", ", languageCode: languageCode)
        return [routeLabel, latencyLabel, bypassLabel].joined(separator: separator)
    }

    private enum CodingKeys: String, CodingKey {
        case kind, engine, via, rttMs, bypassTUN, interface, peerService, observedAt
    }
}

/// 路由计划中的单个候选步骤（对应 Go `proto.RouteStep`，P1-00 §7 #2/#5 & §8 Q1）。
public struct AirTTYRouteStep: Codable, Hashable, Sendable, Equatable {
    public var kind: AirTTYRouteKind
    public var engine: AirTTYEngine?
    public var via: [String]?
    public var bypassTUN: Bool
    public var peerService: AirTTYPeerService?

    public init(
        kind: AirTTYRouteKind,
        engine: AirTTYEngine? = nil,
        via: [String]? = nil,
        bypassTUN: Bool = false,
        peerService: AirTTYPeerService? = nil
    ) {
        self.kind = kind
        self.engine = engine
        self.via = via
        self.bypassTUN = bypassTUN
        self.peerService = peerService
    }

    /// 校验冻结的 `(kind, engine, peerService)` 组合与 `local` 约束。
    public func validate() throws {
        try validateRouteCombination(kind: kind, engine: engine, peerService: peerService)
        if kind == .local, bypassTUN || !(via ?? []).isEmpty {
            throw AirTTYRouteValidationError.localRouteMustOmitTransportFields
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind, engine, via, bypassTUN, peerService
    }
}

/// Planner 输出的有序候选路由计划（对应 Go `conn.RoutePlan`）。
public struct AirTTYRoutePlan: Codable, Hashable, Sendable, Equatable {
    public var target: AirTTYConnectionTarget
    public var candidates: [AirTTYRouteStep]
    public var reason: String

    public init(
        target: AirTTYConnectionTarget,
        candidates: [AirTTYRouteStep],
        reason: String
    ) {
        self.target = target
        self.candidates = candidates
        self.reason = reason
    }

    private enum CodingKeys: String, CodingKey {
        case target, candidates, reason
    }
}
