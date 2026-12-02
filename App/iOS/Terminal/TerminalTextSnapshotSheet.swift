import SwiftUI
import UIKit

/// 1-Tap "Freeze / Text Snapshot Copy Sheet" presenting a native selectable `UITextView`
/// with automatic URL & file-path detection for effortless mobile log selection and sharing.
struct TerminalTextSnapshotSheet: View {
    @Environment(\.dismiss) private var dismiss

    let title: String
    let visibleText: String
    let scrollbackText: String
    var onOpenPathInSFTP: ((String) -> Void)?
    var onOpenLocalhostPort: ((Int) -> Void)?

    enum Scope: String, CaseIterable, Identifiable {
        case viewport = "当前屏幕"
        case scrollback = "历史滚屏 (400行)"
        var id: String { rawValue }
    }

    @State private var scope: Scope = .scrollback
    @State private var showLineNumbers: Bool = false
    @State private var filterText: String = ""
    @State private var copiedBannerVisible: Bool = false

    private var activeRawText: String {
        scope == .viewport ? visibleText : (scrollbackText.isEmpty ? visibleText : scrollbackText)
    }

    private var displayedText: String {
        let lines = activeRawText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let filtered: [(Int, String)]
        if filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            filtered = Array(lines.enumerated()).map { ($0.offset + 1, $0.element) }
        } else {
            let needle = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
            filtered = lines.enumerated().compactMap { idx, line in
                line.localizedCaseInsensitiveContains(needle) ? (idx + 1, line) : nil
            }
        }
        if showLineNumbers {
            return filtered.map { String(format: "%4d │ %@", $0.0, $0.1) }.joined(separator: "\n")
        }
        return filtered.map(\.1).joined(separator: "\n")
    }

    private var detectedArtifacts: [SnapshotArtifact] {
        SnapshotArtifact.extract(from: activeRawText)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Picker("范围", selection: $scope) {
                            ForEach(Scope.allCases) { item in
                                Text(item.rawValue).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)

                        Toggle(isOn: $showLineNumbers) {
                            Image(systemName: "list.number")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .toggleStyle(.button)
                        .accessibilityLabel("显示行号")
                    }

                    HStack(spacing: 8) {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                            .foregroundStyle(MobilePalette.secondary)
                        TextField("按关键字过滤日志行…", text: $filterText)
                            .font(MobileType.footnoteMedium)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if !filterText.isEmpty {
                            Button {
                                filterText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(MobilePalette.muted)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(MobilePalette.wellBackground, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                    if !detectedArtifacts.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(detectedArtifacts) { art in
                                    Button {
                                        handleArtifactTap(art)
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: art.iconName)
                                                .font(.system(size: 11, weight: .semibold))
                                            Text(art.label)
                                                .font(MobileType.monoMicro)
                                                .lineLimit(1)
                                        }
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 5)
                                        .background(MobilePalette.surface, in: Capsule())
                                        .foregroundStyle(MobilePalette.accentText)
                                        .overlay(Capsule().strokeBorder(MobilePalette.line, lineWidth: 0.5))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(MobilePalette.surface)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(MobilePalette.line).frame(height: 0.5)
                }

                SelectableSnapshotTextView(text: displayedText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(MobilePalette.terminalBackground)
            }
            .navigationTitle("文本快照 · \(title)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("完成") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    ShareLink(item: displayedText) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("分享快照文本")

                    Button {
                        UIPasteboard.general.string = displayedText
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        copiedBannerVisible = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.4))
                            copiedBannerVisible = false
                        }
                    } label: {
                        Text(copiedBannerVisible ? "已复制" : "复制全部")
                            .font(MobileType.footnoteStrong)
                    }
                }
            }
        }
    }

    private func handleArtifactTap(_ artifact: SnapshotArtifact) {
        switch artifact.kind {
        case .url(let url):
            UIApplication.shared.open(url)
        case .localhostPort(let port):
            if let onOpenLocalhostPort {
                dismiss()
                onOpenLocalhostPort(port)
            } else {
                UIPasteboard.general.string = "http://127.0.0.1:\(port)"
            }
        case .remotePath(let path):
            if let onOpenPathInSFTP {
                dismiss()
                onOpenPathInSFTP(path)
            } else {
                UIPasteboard.general.string = path
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        }
    }
}

private struct SnapshotArtifact: Identifiable, Equatable {
    enum Kind: Equatable {
        case url(URL)
        case localhostPort(Int)
        case remotePath(String)
    }

    let id: String
    let label: String
    let iconName: String
    let kind: Kind

    static func extract(from text: String) -> [SnapshotArtifact] {
        var results: [SnapshotArtifact] = []
        var seen = Set<String>()
        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: min(ns.length, 32_000))

        // 1. Localhost dev ports (`localhost:5173`, `127.0.0.1:3000`, `0.0.0.0:8080`)
        if let portRegex = try? NSRegularExpression(pattern: #"(?:https?://)?(?:localhost|127\.0\.0\.1|0\.0\.0\.0):(\d{2,5})\b"#, options: [.caseInsensitive]) {
            for m in portRegex.matches(in: text, range: fullRange) where m.numberOfRanges >= 2 {
                let portStr = ns.substring(with: m.range(at: 1))
                if let port = Int(portStr), (1...65535).contains(port), seen.insert("port:\(port)").inserted {
                    results.append(SnapshotArtifact(
                        id: "port:\(port)",
                        label: "转发预览 :\(port)",
                        iconName: "globe",
                        kind: .localhostPort(port)
                    ))
                }
            }
        }

        // 2. Standard HTTP(S) URLs
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            for m in detector.matches(in: text, range: fullRange) {
                guard let url = m.url,
                      let scheme = url.scheme?.lowercased(),
                      (scheme == "http" || scheme == "https"),
                      let host = url.host?.lowercased(),
                      host != "localhost", host != "127.0.0.1", host != "0.0.0.0" else { continue }
                let key = url.absoluteString
                if seen.insert(key).inserted {
                    results.append(SnapshotArtifact(
                        id: key,
                        label: host + (url.path.isEmpty || url.path == "/" ? "" : url.path),
                        iconName: "safari",
                        kind: .url(url)
                    ))
                }
                if results.count >= 12 { break }
            }
        }

        // 3. Absolute Unix file paths (`/var/log/nginx/error.log`, `/etc/ssh/sshd_config`, `/Users/.../main.go:42`)
        if let pathRegex = try? NSRegularExpression(pattern: #"(?:^|[\s"'(:])(/(?:var|etc|opt|usr|home|root|tmp|srv|app|Users|Library|data)[A-Za-z0-9._/\-]+)"#) {
            for m in pathRegex.matches(in: text, range: fullRange) where m.numberOfRanges >= 2 {
                let path = ns.substring(with: m.range(at: 1))
                if path.count >= 5, seen.insert("path:\(path)").inserted {
                    results.append(SnapshotArtifact(
                        id: "path:\(path)",
                        label: path,
                        iconName: "folder.badge.gearshape",
                        kind: .remotePath(path)
                    ))
                }
                if results.count >= 18 { break }
            }
        }

        return results
    }
}

private struct SelectableSnapshotTextView: UIViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.dataDetectorTypes = [.link]
        tv.alwaysBounceVertical = true
        tv.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 24, right: 10)
        tv.font = UIFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        applyColors(to: tv)
        tv.text = text
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        applyColors(to: uiView)
        if uiView.text != text {
            uiView.text = text
        }
    }

    private func applyColors(to tv: UITextView) {
        if colorScheme == .dark {
            tv.backgroundColor = UIColor(red: 0.039, green: 0.047, blue: 0.055, alpha: 1.0)
            tv.textColor = UIColor(red: 0.92, green: 0.95, blue: 0.94, alpha: 1.0)
        } else {
            tv.backgroundColor = UIColor(red: 0.969, green: 0.973, blue: 0.980, alpha: 1.0)
            tv.textColor = UIColor(red: 0.08, green: 0.10, blue: 0.13, alpha: 1.0)
        }
    }
}
