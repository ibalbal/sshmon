import AppKit
import SwiftUI

struct SettingsDiagnosticView: View {
    let title: String
    let detail: String
    @State private var expanded = false
    @State private var copied = false

    var body: some View {
        SettingsSection(title: "连接诊断日志", subtitle: "输出已自动过滤敏感凭据。") {
            DisclosureGroup(isExpanded: $expanded) {
                ScrollView {
                    Text(detail)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .foregroundStyle(MonitorColor.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(maxHeight: 168)
                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(SettingsPalette.fieldBorder, lineWidth: 1)
                }
                .padding(.top, 8)
            } label: {
                HStack(spacing: 10) {
                    Label(title, systemImage: "terminal")
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Button {
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString(detail, forType: .string)
                    } label: {
                        Label(copied ? "已复制" : "复制诊断", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .tint(copied ? MonitorColor.mint : nil)
                    .help("复制已脱敏的连接诊断")
                }
            }
        }
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = false
        }
        .onChange(of: detail) { _, _ in copied = false }
    }
}
