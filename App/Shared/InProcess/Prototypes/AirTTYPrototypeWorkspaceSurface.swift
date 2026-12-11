import SwiftUI

extension AirTTYPrototypeStreamSurface {
    func fixtureTitle(_ language: AirTTYPrototypeLanguage) -> String {
        switch self {
        case .terminal: language.text("Terminal", "终端")
        case .sftp: language.text("Files", "文件")
        case .fleet: language.text("Fleet", "监控")
        }
    }
}

struct AirTTYPrototypeWorkspaceSurface: View {
    let surface: AirTTYPrototypeStreamSurface
    let host: String
    let language: AirTTYPrototypeLanguage
    let blocksInput: Bool
    @Binding var sampleInput: String

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        switch surface {
        case .terminal: terminal
        case .sftp: files
        case .fleet: fleet
        }
    }

    private var terminal: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("""
                    \(host):~ $ uptime
                     09:41:12 up 42 days, 1 user
                    \(host):~ $ git status --short
                     M  deploy.conf
                    """)
                    .accessibilityLabel(language.text("Terminal output.", "终端输出。"))
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(host):~ $").accessibilityHidden(true)
                    if !blocksInput {
                        TextField("", text: $sampleInput)
                            .textFieldStyle(.plain)
                            .accessibilityLabel(language.text("Terminal input", "终端输入"))
                    }
                }
            }
            .airttyPrototypeFont(.body, design: .monospaced)
            .foregroundStyle(colorScheme == .dark ? Color(white: 0.89) : Color(white: 0.12))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
        }
        .background(colorScheme == .dark ? Color(red: 0.06, green: 0.08, blue: 0.11) : Color(white: 0.97))
    }

    private var files: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("/srv/releases").airttyPrototypeFont(.title3, design: .monospaced)
                    .accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: 0) {
                    file("2026-12-11", symbol: "folder", size: nil)
                    file("current", symbol: "folder.badge.gearshape", size: nil)
                    file("deploy.conf", symbol: "doc.text", size: "2 KB")
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(language.text("Unfinished Transfer", "未完成的传输"))
                        .airttyPrototypeFont(.headline, weight: .semibold)
                    Text("assets.tar.gz")
                    ProgressView(value: 0.39)
                        .tint(.secondary)
                        .accessibilityLabel(language.text("Transfer stopped at 39 percent.", "传输在 39% 时停止。"))
                    Text(language.text("39% transferred · stopped", "已传输 39% · 已停止"))
                        .airttyPrototypeFont(.subheadline)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
    }

    private func file(_ name: String, symbol: String, size: String?) -> some View {
        VStack(spacing: 0) {
            HStack {
                Label(name, systemImage: symbol)
                Spacer(minLength: 4)
                if let size { Text(size).monospacedDigit() }
            }
            .padding(.vertical, 12)
            Divider()
        }
        .airttyPrototypeFont(.body)
    }

    private var fleet: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(language.text("Last Sample · 09:41 · Out of Date", "最后一次采样 · 09:41 · 已过期"))
                    .airttyPrototypeFont(.headline, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: 10) {
                    metric("CPU", "17%")
                    Divider()
                    metric(language.text("Memory", "内存"), "50%")
                    Divider()
                    metric(language.text("Processors", "处理器"), "2 vCPU")
                }
                .padding(14)
                .background(.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
    }

    private func metric(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer(minLength: 8)
            Text(value).monospacedDigit()
        }
        .airttyPrototypeFont(.body)
    }
}
