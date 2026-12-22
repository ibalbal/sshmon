import SSHMonCore
import SwiftUI

struct TerminalSessionManagementHistoryReadOnlyView: View {
    @Bindable var store: TerminalSessionManagementStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            readOnlyStatusStrip
            searchPreviewBar
            TerminalSessionManagementTerminalPreview(
                lines: [
                    "deploy@198.51.100.10:~$ systemctl status nginx --no-pager",
                    "● nginx.service - A high performance web server",
                    "     Loaded: loaded (/lib/systemd/system/nginx.service; enabled)",
                    "     Active: active (running) since Mon 19:02 UTC",
                    "deploy@198.51.100.10:~$ grep -n 'upstream' /etc/nginx/conf.d/app.conf",
                    "14: upstream api_backend { server 127.0.0.1:8080; }",
                    "29: proxy_pass http://api_backend;",
                    "deploy@198.51.100.10:~$ ss -tlnp | grep 443",
                    "LISTEN 0 511 0.0.0.0:443 0.0.0.0:*",
                ],
                statusTitle: "test-server 上次画面",
                activePrompt: nil
            )
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()
            bottomActionBar
        }
        .background(TerminalSessionManagementStyle.windowBackground)
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Label("终端", systemImage: "chevron.left")
                .airttyConnectionPromptFont(.callout, weight: .medium)
                .foregroundStyle(TerminalSessionManagementStyle.actionForeground(colorScheme))
                .frame(minHeight: TerminalSessionManagementStyle.minTarget)
            Spacer(minLength: 4)
            VStack(spacing: 1) {
                Text(verbatim: "test-server")
                    .airttyConnectionPromptFont(.headline, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: "直连 SSH")
                    .airttyConnectionPromptFont(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button {
                store.activeConfirmation = .forgetHistory(
                    itemID: UUID(uuidString: "00000000-0000-4000-8000-000000000304")!,
                    name: "test-server"
                )
            } label: {
                Image(systemName: "trash")
                    .frame(minWidth: TerminalSessionManagementStyle.minTarget, minHeight: TerminalSessionManagementStyle.minTarget)
            }
            .foregroundStyle(TerminalSessionManagementStyle.destructiveForeground(colorScheme))
            .accessibilityLabel("忘记历史画面")
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }

    private var readOnlyStatusStrip: some View {
        HStack(spacing: 6) {
            Image(systemName: "clock.arrow.circlepath")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(verbatim: "上次画面 · 昨天 21:09")
                .airttyConnectionPromptFont(.caption, weight: .medium)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.primary.opacity(0.04))
    }

    private var searchPreviewBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(verbatim: "nginx")
                .airttyConnectionPromptFont(.callout, design: .monospaced)
            Spacer(minLength: 4)
            Text(verbatim: "1 / 2")
                .airttyConnectionPromptFont(.caption, design: .monospaced)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(TerminalSessionManagementStyle.surfaceBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.14), lineWidth: 1)
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
    }

    private var bottomActionBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: "重新连接将开启新会话")
                .airttyConnectionPromptFont(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    bottomButtons
                }
                VStack(alignment: .leading, spacing: 8) {
                    bottomButtons
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 22)
        .background(TerminalSessionManagementStyle.surfaceBackground)
    }

    @ViewBuilder
    private var bottomButtons: some View {
        Button {
            store.lastActionBanner = "已复制选区"
        } label: {
            Label("复制选区", systemImage: "doc.on.doc")
                .airttyConnectionPromptFont(.callout, weight: .medium)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, minHeight: TerminalSessionManagementStyle.minTarget)
        }
        .buttonStyle(.bordered)

        Button {
            store.lastActionBanner = "正在建立新会话"
        } label: {
            Label("重新连接", systemImage: "arrow.clockwise")
                .airttyConnectionPromptFont(.callout, weight: .semibold)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: TerminalSessionManagementStyle.minTarget)
        }
        .buttonStyle(.borderedProminent)
        .tint(TerminalSessionManagementStyle.actionFill)
    }
}
