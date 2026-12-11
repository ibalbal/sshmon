import SwiftUI

extension AirTTYConnectionSurface {
    func fixtureTitle(_ language: AirTTYPrototypeLanguage) -> String {
        switch self {
        case .terminal: language.text("preview.terminal")
        case .sftp: language.text("preview.files")
        case .fleet: language.text("preview.fleet")
        }
    }
}

struct AirTTYPrototypeWorkspaceSurface: View {
    let surface: AirTTYConnectionSurface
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
                    .accessibilityLabel(language.text("preview.terminalOutput"))
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(host):~ $").accessibilityHidden(true)
                    if !blocksInput {
                        TextField("", text: $sampleInput)
                            .textFieldStyle(.plain)
                            .accessibilityLabel(language.text("preview.terminalInput"))
                    }
                }
            }
            .airttyConnectionPromptFont(.body, design: .monospaced)
            .foregroundStyle(colorScheme == .dark ? Color(white: 0.89) : Color(white: 0.12))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
        }
        .background(colorScheme == .dark ? Color(red: 0.06, green: 0.08, blue: 0.11) : Color(white: 0.97))
    }

    private var files: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("/srv/releases").airttyConnectionPromptFont(.title3, design: .monospaced)
                    .accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: 0) {
                    file("2026-12-11", symbol: "folder", size: nil)
                    file("current", symbol: "folder.badge.gearshape", size: nil)
                    file("deploy.conf", symbol: "doc.text", size: "2 KB")
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(language.text("preview.unfinishedTransfer"))
                        .airttyConnectionPromptFont(.headline, weight: .semibold)
                    Text("assets.tar.gz")
                    ProgressView(value: 0.39)
                        .tint(.secondary)
                        .accessibilityLabel(language.text("preview.transferProgressAccessibility"))
                    Text(language.text("preview.transferProgress"))
                        .airttyConnectionPromptFont(.subheadline)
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
        .airttyConnectionPromptFont(.body)
    }

    private var fleet: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(language.text("preview.lastSample"))
                    .airttyConnectionPromptFont(.headline, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: 10) {
                    metric("CPU", "17%")
                    Divider()
                    metric(language.text("preview.memory"), "50%")
                    Divider()
                    metric(language.text("preview.processors"), "2 vCPU")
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
        .airttyConnectionPromptFont(.body)
    }
}
