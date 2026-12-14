import SwiftUI

/// Pure, chrome-free local `This Mac` terminal stage hosting the shared 120Hz Metal `SSHShellView`.
/// Shares the exact same `38pt` top bar and `26pt` bottom status bar owned by `WorkbenchRootView`
/// so switching between `This Mac` and remote SSH nodes produces zero vertical chrome jump.
struct WorkbenchLocalTerminalPane: View, Equatable {
    let activeSession: LocalPTYSession
    let isRunning: Bool
    let isScaffoldOnly: Bool
    let colorTheme: TerminalColorTheme
    let onRestartSession: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    init(
        activeSession: LocalPTYSession,
        onRestartSession: @escaping () -> Void
    ) {
        self.activeSession = activeSession
        self.isRunning = activeSession.isRunning
        self.isScaffoldOnly = activeSession.isScaffoldOnly
        self.colorTheme = activeSession.colorTheme
        self.onRestartSession = onRestartSession
    }

    nonisolated static func == (lhs: WorkbenchLocalTerminalPane, rhs: WorkbenchLocalTerminalPane) -> Bool {
        lhs.activeSession === rhs.activeSession
            && lhs.isRunning == rhs.isRunning
            && lhs.isScaffoldOnly == rhs.isScaffoldOnly
            && lhs.colorTheme == rhs.colorTheme
    }

    private var canvasColor: Color {
        let isDark = (colorScheme == .dark)
        let resolvedTheme = SSHTerminalAppearance.resolvedTheme(
            from: activeSession.appearanceStore,
            isDark: isDark
        )
        return Color(nsColor: SSHTerminalAppearance.swiftUICanvasColor(
            theme: resolvedTheme,
            appIsDark: isDark
        ))
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            canvasColor
            TerminalEmulatorSurface(sessionID: activeSession.id, view: activeSession.terminal)
                .equatable()
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if !isRunning && !isScaffoldOnly {
                Button(action: onRestartSession) {
                    Label("重新启动终端", systemImage: "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                }
                .buttonStyle(WorkbenchPressableStyle(cornerRadius: 999, minHeight: 28))
                .modifier(WorkbenchGlassSurface(cornerRadius: 999))
                .padding(14)
                .help("重新启动本机终端进程")
            }
        }
        .onChange(of: colorScheme) { _, next in
            activeSession.refreshAppearance(isDark: next == .dark)
        }
        .onAppear {
            activeSession.refreshAppearance(isDark: colorScheme == .dark)
        }
    }
}
