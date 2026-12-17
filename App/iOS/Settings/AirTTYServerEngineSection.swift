import SSHMonCore
import SwiftUI

struct AirTTYServerEngineSection: View {
    enum Request: Equatable {
        case incomplete
        case invalid(String)
        case ready(AirTTYConnectionTarget)
    }

    @Binding var selection: AirTTYEnginePreference
    let request: Request

    @State private var inspection: (target: AirTTYConnectionTarget, result: Result<AirTTYEngineOptions, any Error>)?

    private var target: AirTTYConnectionTarget? {
        guard case .ready(let target) = request else { return nil }
        return target
    }

    private var options: AirTTYEngineOptions? {
        guard let result, case .success(let options) = result else { return nil }
        return options
    }

    private var result: Result<AirTTYEngineOptions, any Error>? {
        guard let inspection, inspection.target == target else { return nil }
        return inspection.result
    }

    var body: some View {
        Section {
            ForEach(AirTTYEnginePreference.allCases, id: \.self) { choice in
                Button {
                    selection = choice
                } label: {
                    HStack {
                        Text(title(for: choice))
                        Spacer()
                        if choice == selection {
                            Image(systemName: "checkmark")
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
                }
                .disabled(options?.supports(choice) != true)
                .accessibilityAddTraits(choice == selection ? .isSelected : [])
            }
        } header: {
            Text("SSH 连接引擎")
        } footer: {
            feedback
                .font(.footnote)
                .foregroundStyle(MobilePalette.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task(id: target) {
            guard let target else { return }
            inspection = nil
            do {
                let options = try await MobileBridgeClient.connectionClient().maintenance.engineOptions(target: target)
                try Task.checkCancellation()
                inspection = (target, .success(options))
            } catch {
                guard !Task.isCancelled else { return }
                inspection = (target, .failure(error))
            }
        }
    }

    @ViewBuilder
    private var feedback: some View {
        switch request {
        case .incomplete:
            Text("填写主机地址后可检查连接引擎。")
        case .invalid(let explanation):
            Text(explanation)
        case .ready:
            switch result {
            case .none:
                Text("正在检查连接引擎…")
            case .failure(let error):
                Text(error.localizedDescription)
            case .success(let options):
                engineFeedback(options)
            }
        }
    }

    private func engineFeedback(_ options: AirTTYEngineOptions) -> some View {
        let reasons = options.auto.reasons + options.sshcore.reasons + options.openssh.reasons
        let displayedReasons = AirTTYEngineReason.allCases.filter(reasons.contains)
        return VStack(alignment: .leading, spacing: 4) {
            if let engine = options.auto.engine, options.supports(.auto) {
                Text("自动选择：\(engine.displayName)")
            } else {
                Text("自动选择不可用。")
            }
            ForEach(displayedReasons, id: \.self) { reason in
                Text(reason.localizedDescription())
            }
            if selection == .openssh && options.openssh.available {
                Text("使用系统 OpenSSH 时，自动重连、Mesh 路由和延迟显示不可用。")
            }
        }
    }

    private func title(for choice: AirTTYEnginePreference) -> LocalizedStringKey {
        switch choice {
        case .auto: "自动（推荐）"
        case .sshcore: "内置"
        case .openssh: "系统 OpenSSH"
        }
    }

}
