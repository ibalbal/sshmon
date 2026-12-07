import SwiftUI
import SSHMonCore

/// Hardened opt-in Sandbox dry-run planner & security guardrail audit sheet (`<= 320L`).
/// Runs `SandboxPlanRequest.validated(resolveSymlinks:)` pre-flight before hitting `netd`,
/// supports remote Linux paths (`resolveSymlinks: false`), and presents a read-only notice under MAS.
struct SandboxPlannerSheetView: View {
    @Bindable var store: EcosystemWorkbenchStore
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var netModeNamespace

    private var preflightError: String? {
        if case let .failure(err) = store.validateSandboxDraft() { return err.localizedDescription }
        return nil
    }

    private var isMASRestricted: Bool {
        #if SSHMON_MAS
        return !store.isDemo
        #else
        return store.isMASBuild && !store.isDemo
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            SettingsPalette.divider.frame(height: 0.75)

            if isMASRestricted {
                EcosystemStatusBanner(icon: "lock.shield", text: EcosystemBackend.masSandboxNotice, tint: MonitorColor.copper)
            }
            if let error = store.sandboxError, !error.isEmpty {
                EcosystemStatusBanner(icon: "exclamationmark.triangle.fill", text: error, tint: MonitorColor.coral) {
                    store.sandboxError = nil
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    backendCardsSection
                    plannerFormCard
                    if let report = store.lastSandboxPlan {
                        SandboxPlanVerdictCard(report: report).transition(.opacity)
                    }
                    if !store.sandboxInstances.isEmpty {
                        SandboxInstancesSectionView(instances: store.sandboxInstances)
                    }
                }
                .padding(16)
            }
        }
        .background(SettingsPalette.canvas)
        .frame(minWidth: 700, idealWidth: 790, minHeight: 540, idealHeight: 640)
        .task {
            if !store.hasLoadedSandbox { await store.refreshSandbox() }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "shippingbox.and.arrow.backward")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(MonitorColor.mint)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: "沙盒隔离计划与审计")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                Text(verbatim: "Opt-in Dry-Run 预检 · 不修改工作区 · 自动注入加固参数")
                    .font(.system(size: 10.5))
                    .foregroundStyle(MonitorColor.secondary)
            }
            Spacer(minLength: 8)
            if store.isDemo {
                Button {
                    withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                        store.loadBlockedGuardrailDemoSample()
                    }
                } label: {
                    Label("拦截样例", systemImage: "exclamationmark.shield").font(.system(size: 10.5, weight: .medium))
                }
                .buttonStyle(.bordered).controlSize(.small)
                .help(Text(verbatim: "载入包含 --privileged 与 docker.sock 的拦截演示报告"))
            }
            Button {
                Task { @MainActor in await store.refreshSandbox() }
            } label: {
                if store.isLoadingSandbox {
                    ProgressView().controlSize(.mini).frame(width: 14, height: 14)
                } else {
                    Image(systemName: "arrow.clockwise").font(.system(size: 11.5))
                }
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .disabled(store.isLoadingSandbox)
            .help(Text(verbatim: "重新探测沙盒后端与实例"))
            .accessibilityLabel(Text(verbatim: "刷新沙盒后端"))

            Button("完成", action: onClose)
                .buttonStyle(.borderedProminent).tint(MonitorColor.mint)
                .foregroundStyle(SettingsPalette.onAccent).controlSize(.small)
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(SettingsPalette.headerBar)
    }

    private var backendCardsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: "已探测隔离后端")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(MonitorColor.secondary)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                ForEach(SandboxBackendKind.allCases, id: \.rawValue) { kind in
                    let status = store.sandboxBackends.first { $0.kind == kind }
                        ?? SandboxBackendStatus(kind: kind, displayName: SandboxBackendMeta.title(kind), available: false, reason: "未探测到后端状态")
                    SandboxBackendCardView(kind: kind, status: status, isSelected: store.selectedBackend == kind) {
                        withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                            store.selectedBackend = kind
                        }
                    }
                }
            }
        }
    }

    private var plannerFormCard: some View {
        let innerRadius = WorkbenchMotion.concentricRadius(outer: 14, padding: 6, minimum: 6)
        return VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text(verbatim: "Dry-Run 隔离参数配置")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                Spacer()
                Toggle(isOn: $store.isRemoteLinuxPath) {
                    Text(verbatim: "远端 Linux 路径 (skip local symlinks)")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(MonitorColor.secondary)
                }
                .toggleStyle(.checkbox)
                .help(Text(verbatim: "开启后 pre-flight 传入 resolveSymlinks: false，避免按本机 macOS 符号链接解析远端路径"))
            }

            HStack(spacing: 10) {
                labeledField("工作区绝对路径", radius: innerRadius) {
                    TextField("/Users/dev/workspace/project", text: $store.workspacePathInput)
                        .textFieldStyle(.plain).font(.system(size: 11.5, design: .monospaced))
                }
                labeledField("镜像引用（可选）", radius: innerRadius) {
                    TextField("ghcr.io/airtty/dev-sandbox:latest", text: $store.imageInput)
                        .textFieldStyle(.plain).font(.system(size: 11.5, design: .monospaced))
                }
            }

            HStack(spacing: 12) {
                resourceStepper("CPUs", value: $store.cpusInput, range: SandboxPlanRequest.cpusRange, step: 1, unit: "核")
                resourceStepper("内存", value: $store.memoryMiBInput, range: SandboxPlanRequest.memoryMiBRange, step: 512, unit: "MiB")
                resourceStepper("PID 上限", value: $store.pidsLimitInput, range: SandboxPlanRequest.pidsLimitRange, step: 64, unit: "")
            }

            HStack(spacing: 14) {
                Toggle(isOn: $store.readOnlyRootInput) {
                    Text(verbatim: "只读根文件系统 (--read-only)")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(MonitorColor.text)
                }
                .toggleStyle(.switch).controlSize(.small)

                HStack(spacing: 4) {
                    Text(verbatim: "网络模式").font(.system(size: 11, weight: .medium)).foregroundStyle(MonitorColor.secondary)
                    networkModePicker
                }
                Spacer()
                Button {
                    Task { @MainActor in _ = await store.runSandboxPlan() }
                } label: {
                    HStack(spacing: 5) {
                        if store.isPlanningSandbox { ProgressView().controlSize(.mini) }
                        else { Image(systemName: "shield.lefthalf.filled.badge.checkmark").font(.system(size: 11, weight: .semibold)) }
                        Text(verbatim: "运行预检计划").font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(SettingsPalette.onAccent)
                }
                .buttonStyle(.borderedProminent).tint(MonitorColor.mint).controlSize(.regular)
                .disabled(isMASRestricted || store.isPlanningSandbox || preflightError != nil)
            }

            if let msg = preflightError ?? store.sandboxValidationError {
                HStack(spacing: 6) {
                    Image(systemName: "xmark.octagon.fill").font(.system(size: 11))
                    Text(verbatim: "Pre-flight 拦截：\(msg)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(MonitorColor.coral).padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(MonitorColor.coral.opacity(0.10), in: RoundedRectangle(cornerRadius: innerRadius, style: .continuous))
            }
        }
        .padding(12)
        .modifier(WorkbenchSolidCard(cornerRadius: 14))
    }

    private var networkModePicker: some View {
        HStack(spacing: 2) {
            ForEach(["none", "bridge"], id: \.self) { mode in
                let active = store.networkModeInput == mode
                Button {
                    withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                        store.networkModeInput = mode
                    }
                } label: {
                    Text(verbatim: mode == "none" ? "none · 断网" : "bridge")
                        .font(.system(size: 10.5, weight: active ? .semibold : .medium, design: .monospaced))
                        .foregroundStyle(active ? MonitorColor.text : MonitorColor.secondary)
                        .padding(.horizontal, 8).padding(.vertical, 3.5)
                        .background {
                            if active {
                                Capsule().fill(SettingsPalette.segmentThumb)
                                    .modifier(EcosystemMatchedGeometryModifier(id: "netModeThumb", namespace: netModeNamespace, reduceMotion: reduceMotion))
                            }
                        }
                }
                .buttonStyle(WorkbenchPressableStyle(cornerRadius: 999, minHeight: 24))
            }
        }
        .padding(2)
        .background(SettingsPalette.subtleFill, in: Capsule())
        .overlay { Capsule().strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.7) }
    }

    private func labeledField<Content: View>(_ label: String, radius: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: label).font(.system(size: 10.5, weight: .medium)).foregroundStyle(MonitorColor.secondary)
            content()
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(SettingsPalette.fieldBorder, lineWidth: 0.75) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func resourceStepper(_ title: String, value: Binding<Int>, range: ClosedRange<Int>, step: Int, unit: String) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: title).font(.system(size: 10.5, weight: .medium)).foregroundStyle(MonitorColor.secondary)
            Spacer(minLength: 2)
            Text(verbatim: unit.isEmpty ? "\(value.wrappedValue)" : "\(value.wrappedValue) \(unit)")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .monospacedDigit().foregroundStyle(MonitorColor.text)
            Stepper("", value: value, in: range, step: step).labelsHidden().controlSize(.small)
        }
        .padding(.horizontal, 9).padding(.vertical, 5)
        .frame(maxWidth: .infinity)
        .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
