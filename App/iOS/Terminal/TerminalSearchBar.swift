import SwiftUI
import UIKit

/// Inline iOS Scrollback Search Bar (`⌘F`) with live `"3 / 42"` match count & Next/Previous navigation.
struct TerminalSearchBar: View {
    @Binding var query: String
    @Binding var caseSensitive: Bool
    @Binding var useRegex: Bool
    let currentMatch: Int
    let totalMatches: Int
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onClose: () -> Void

    @FocusState private var searchFieldFocused: Bool

    private var counterLabel: String {
        if query.isEmpty { return "0 / 0" }
        if totalMatches == 0 { return "无匹配" }
        return "\(currentMatch) / \(totalMatches)"
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(MobilePalette.secondary)

                TextField("搜索历史输出…", text: $query)
                    .font(MobileType.footnoteMedium)
                    .foregroundStyle(MobilePalette.text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($searchFieldFocused)
                    .onSubmit { onNext() }

                if !query.isEmpty {
                    Text(counterLabel)
                        .font(MobileType.monoMicro)
                        .foregroundStyle(totalMatches > 0 ? MobilePalette.amber : MobilePalette.coral)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(MobilePalette.wellBackground, in: Capsule())

                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(MobilePalette.muted)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(MobilePalette.wellBackground, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            Button {
                caseSensitive.toggle()
            } label: {
                Text("Aa")
                    .font(MobileType.monoCaptionStrong)
                    .foregroundStyle(caseSensitive ? MobilePalette.ctaForeground : MobilePalette.secondary)
                    .frame(width: 28, height: 30)
                    .background(
                        caseSensitive ? MobilePalette.ctaFill : MobilePalette.wellBackground,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("区分大小写")

            Button {
                useRegex.toggle()
            } label: {
                Text(".*")
                    .font(MobileType.monoCaptionStrong)
                    .foregroundStyle(useRegex ? MobilePalette.ctaForeground : MobilePalette.secondary)
                    .frame(width: 28, height: 30)
                    .background(
                        useRegex ? MobilePalette.ctaFill : MobilePalette.wellBackground,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("正则表达式")

            HStack(spacing: 2) {
                Button(action: onPrevious) {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(totalMatches > 0 ? MobilePalette.text : MobilePalette.muted)
                        .frame(width: 30, height: 30)
                }
                .disabled(totalMatches == 0)

                Button(action: onNext) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(totalMatches > 0 ? MobilePalette.text : MobilePalette.muted)
                        .frame(width: 30, height: 30)
                }
                .disabled(totalMatches == 0)
            }
            .background(MobilePalette.wellBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            Button("完成", action: onClose)
                .font(MobileType.footnoteStrong)
                .foregroundStyle(MobilePalette.accentText)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(MobilePalette.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(MobilePalette.line).frame(height: 0.5)
        }
        .onAppear {
            searchFieldFocused = true
        }
    }
}
