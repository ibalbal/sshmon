import AppKit
import SSHMonCore
import SwiftUI

/// Summonable floating Soul Copilot bar (`⇧⌘L`) mounted as a non-layout-shifting stage overlay.
///
/// Safety invariants:
/// - `high` / `critical` commands NEVER expose an auto-Enter execution button (copy or insert-only).
/// - Generated commands and software actions stay strictly bound to their originating `MacCopilotBoundTarget`.
struct MacCopilotBarView: View {
    @Bindable var coordinator: MacCopilotCoordinator
    let attachment: MacCopilotPaneAttachment?
    let model: AppModel
    weak var ownerWindow: WorkbenchWindowController?
    let focusRevision: Int
    let onDismiss: () -> Void

    @FocusState private var inputFocused: Bool
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var contextBadge: String {
        guard let attachment else { return "This Mac · 本地推理" }
        let dir = attachment.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        return dir.isEmpty ? attachment.hostDisplayName : "\(attachment.hostDisplayName) · \(dir)"
    }

    private var canRunQuery: Bool {
        if coordinator.isBarBusy { return false }
        if coordinator.barMode == .commandAndAction {
            return !coordinator.barDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            modeAndContextRow
            inputRow
            if let errorMessage = coordinator.barErrorMessage {
                errorStrip(errorMessage)
            }
            if let result = coordinator.barResult {
                resultCard(result)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: 820)
        .background(AirTTYPalette.Surface.headerBar, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(AirTTYPalette.Border.card, lineWidth: 0.85) }
        .shadow(color: .black.opacity(0.20), radius: 14, y: 4)
        .onAppear { inputFocused = true; Task { await coordinator.refreshRuntimeStatus() } }
        .onChange(of: focusRevision) { _, _ in inputFocused = true }
        .onExitCommand { onDismiss() }
    }

    private var modeAndContextRow: some View {
        HStack(spacing: 6) {
            Label("灵魂副驾", systemImage: "cpu")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MonitorColor.mint)

            ForEach(MacCopilotCoordinator.BarMode.allCases) { mode in
                let selected = (coordinator.barMode == mode)
                Button {
                    coordinator.barMode = mode
                    coordinator.clearBarOutput()
                } label: {
                    Text(mode.title)
                        .font(.system(size: 11, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? MonitorColor.text : MonitorColor.secondary)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(selected ? AirTTYPalette.Surface.segmentThumb : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }

            if coordinator.barMode == .translate {
                Button {
                    coordinator.translateDirection = (coordinator.translateDirection == "en2zh") ? "zh2en" : "en2zh"
                    coordinator.clearBarOutput()
                } label: {
                    Label(
                        coordinator.translateDirection == "en2zh" ? "英 → 中" : "中 → 英",
                        systemImage: "arrow.left.arrow.right"
                    )
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MonitorColor.text)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 24)
                    .background(AirTTYPalette.Surface.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("切换翻译方向")
                .accessibilityLabel(coordinator.translateDirection == "en2zh" ? "当前英译中，点按切换为中译英" : "当前中译英，点按切换为英译中")
            }

            Spacer(minLength: 8)

            Text(verbatim: "端侧本地 · \(contextBadge)")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(MonitorColor.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 250, alignment: .trailing)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WorkbenchPressableStyle(cornerRadius: 5, minWidth: 24, minHeight: 24))
            .help("收起灵魂副驾栏 (⇧⌘L / Esc)")
            .accessibilityLabel("关闭灵魂副驾栏")
        }
    }

    private var inputRow: some View {
        HStack(spacing: 8) {
            TextField(
                "",
                text: $coordinator.barDraft,
                prompt: Text(coordinator.barMode.placeholder).foregroundStyle(AirTTYPalette.Ink.tertiary)
            )
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
            .foregroundStyle(MonitorColor.text)
            .focused($inputFocused)
            .onSubmit {
                coordinator.submitBarQuery(attachment: attachment, model: model, ownerWindow: ownerWindow)
            }
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(AirTTYPalette.Surface.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(inputFocused ? MonitorColor.mint.opacity(0.65) : AirTTYPalette.Border.card, lineWidth: 0.75)
            }
            .accessibilityLabel(coordinator.barMode.title)

            Button {
                coordinator.submitBarQuery(attachment: attachment, model: model, ownerWindow: ownerWindow)
            } label: {
                HStack(spacing: 5) {
                    if coordinator.isBarBusy && !reduceMotion {
                        ProgressView().controlSize(.mini).accessibilityHidden(true)
                    }
                    Text(coordinator.isBarBusy ? "推理中…" : "生成 ↩")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(canRunQuery
                    ? (controlActiveState == .key ? AirTTYPalette.Ink.onAccent : MonitorColor.text)
                    : AirTTYPalette.Ink.tertiary)
                .padding(.horizontal, 11)
                .frame(minHeight: 28)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(canRunQuery ? MonitorColor.mint : AirTTYPalette.Surface.subtleFill)
                )
            }
            .buttonStyle(.plain)
            .disabled(!canRunQuery)
            .accessibilityLabel("运行灵魂副驾推理")
        }
    }

    private func errorStrip(_ message: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "info.circle")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MonitorColor.copper)
                .accessibilityHidden(true)
            Text(verbatim: message)
                .font(.system(size: 11.5))
                .foregroundStyle(MonitorColor.text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MonitorColor.copper.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    @ViewBuilder
    private func resultCard(_ result: MacCopilotCoordinator.BarResult) -> some View {
        switch result {
        case .shellCommand(let cmd, let risk, let target, let ms):
            commandCard(command: cmd, risk: risk, boundTarget: target, latencyMs: ms, reasonHeading: nil)

        case .appAction(let call, let summary, let target, let ms):
            let needsSamePane = coordinator.actionRequiresBoundPane(call)
            let canRunAction = !needsSamePane || (target != nil && target?.paneID == attachment?.paneID)
            HStack(spacing: 10) {
                Image(systemName: "bolt.horizontal.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(MonitorColor.mint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: summary)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                    let lockSuffix = (!canRunAction && target != nil) ? " · 已锁定在「\(target!.hostDisplayName)」" : ""
                    Text(verbatim: String(format: "软件动作 · %@ · %.0f ms%@", call.action, ms, lockSuffix))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                }
                Spacer(minLength: 8)
                if canRunAction {
                    actionPill(call.confirm ? "确认执行" : "执行动作", prominent: true) {
                        coordinator.executeActionCall(call, boundTarget: target, activeAttachment: attachment, model: model, ownerWindow: ownerWindow)
                    }
                }
            }
            .padding(10)
            .background(AirTTYPalette.Surface.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

        case .explanation(let explanation, let risk, let target, let ms):
            if let fix = explanation.fixCommand, let risk {
                commandCard(command: fix, risk: risk, boundTarget: target, latencyMs: ms, reasonHeading: "原因：\(explanation.reason)")
            } else {
                textResultBox(title: String(format: "报错诊断 (%.0f ms)", ms), body: "原因：\(explanation.reason)")
            }

        case .textOutput(let title, let bodyText, let ms):
            textResultBox(title: String(format: "%@ (%.0f ms)", title, ms), body: bodyText)
        }
    }

    private func commandCard(
        command: String,
        risk: AirTTYCopilotRiskAssessment,
        boundTarget: MacCopilotBoundTarget?,
        latencyMs: Double,
        reasonHeading: String?
    ) -> some View {
        let tint = riskTint(risk.level)
        let isHighOrUnconfirmed = !risk.allowsAutoExecution
        let sameActivePane = (boundTarget != nil && boundTarget?.writeTarget != nil && boundTarget?.paneID == attachment?.paneID)
        return VStack(alignment: .leading, spacing: 7) {
            if let reasonHeading {
                Text(verbatim: reasonHeading)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MonitorColor.text)
            }
            HStack(spacing: 8) {
                Text(verbatim: command)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(MonitorColor.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                copyButton(command)

                if sameActivePane {
                    actionPill(isHighOrUnconfirmed ? "填入终端（不执行）" : "填入终端", prominent: !isHighOrUnconfirmed) {
                        coordinator.deliverBarCommand(command, risk: risk, execute: false, boundTarget: boundTarget, activeAttachment: attachment, model: model)
                    }
                    if risk.allowsAutoExecution {
                        actionPill("填入并执行", prominent: false) {
                            coordinator.deliverBarCommand(command, risk: risk, execute: true, boundTarget: boundTarget, activeAttachment: attachment, model: model)
                        }
                    }
                }
            }
            HStack(spacing: 6) {
                Label(risk.level.badgeTitle, systemImage: isHighOrUnconfirmed ? "exclamationmark.triangle.fill" : "checkmark.shield")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(tint)
                let note = isHighOrUnconfirmed ? " · 已禁用自动回车，请在终端手动确认" : ""
                let mismatchNote = (!sameActivePane && boundTarget != nil) ? " · 已锁定在「\(boundTarget!.hostDisplayName)」，切换主机后禁止跨窗格发送" : ""
                Text(verbatim: "\(risk.reason) · 范围 \(risk.scope) · \(Int(latencyMs.rounded())) ms\(note)\(mismatchNote)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(2)
            }
        }
        .padding(10)
        .background(AirTTYPalette.Surface.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isHighOrUnconfirmed ? tint.opacity(0.55) : AirTTYPalette.Border.card, lineWidth: 0.85)
        }
    }

    private func textResultBox(title: String, body: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                Spacer()
                copyButton(body)
            }
            ScrollView(.vertical) {
                Text(verbatim: body)
                    .font(.system(size: 12))
                    .foregroundStyle(MonitorColor.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxHeight: 170)
        }
        .padding(10)
        .background(AirTTYPalette.Surface.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func copyButton(_ text: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        } label: {
            Label("复制", systemImage: "doc.on.doc")
                .font(.system(size: 11, weight: .medium)).foregroundStyle(MonitorColor.secondary)
                .padding(.horizontal, 8).frame(minHeight: 24)
                .background(AirTTYPalette.Surface.hover, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("复制生成内容")
    }

    private func actionPill(_ title: String, prominent: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 11, weight: .semibold))
                .foregroundStyle(prominent ? AirTTYPalette.Ink.onAccent : MonitorColor.text)
                .padding(.horizontal, 9).frame(minHeight: 24)
                .background(prominent ? MonitorColor.mint : AirTTYPalette.Surface.hover, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func riskTint(_ level: AirTTYCopilotRiskLevel) -> Color {
        switch level {
        case .low: MonitorColor.mint
        case .medium: MonitorColor.copper
        case .high, .critical: MonitorColor.coral
        }
    }
}
