import SwiftUI
import UIKit

/// Full-screen terminal view: depends strictly on `TerminalStore` ONLY (never reads `FleetStore` or `MobileAppModel`)
/// so 3s/15s fleet snapshot polls trigger 0 body re-evaluations here.
struct MobileFullScreenTerminalView: View {
    @Environment(TerminalStore.self) private var terminalStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dismiss) private var dismiss
    @State private var showingNewConnectionSheet = false
    var previewShowFontHUD: Bool = false

    private var activeSession: MobileTerminalSessionController? {
        terminalStore.primarySession
    }

    private var stripFocusedSession: MobileTerminalSessionController? {
        if horizontalSizeClass == .regular,
           terminalStore.splitMode == .sideBySideTerminals,
           terminalStore.focusedSplitPane == .secondary,
           let sec = terminalStore.secondarySession {
            return sec
        }
        return activeSession
    }

    private var selectionBinding: Binding<UUID> {
        Binding(
            get: { activeSession?.id ?? UUID() },
            set: { newID in
                if horizontalSizeClass == .regular,
                   terminalStore.splitMode == .sideBySideTerminals,
                   terminalStore.focusedSplitPane == .secondary,
                   newID != terminalStore.selectedSessionID {
                    terminalStore.secondarySessionID = newID
                    if let next = terminalStore.sessions.first(where: { $0.id == newID }) {
                        DispatchQueue.main.async { _ = next.terminalView.becomeFirstResponder() }
                    }
                    return
                }
                guard terminalStore.selectedSessionID != newID else { return }
                let hadKeyboard = activeSession?.terminalView.isFirstResponder == true
                terminalStore.selectedSessionID = newID
                if hadKeyboard, let next = terminalStore.sessions.first(where: { $0.id == newID }) {
                    DispatchQueue.main.async {
                        _ = next.terminalView.becomeFirstResponder()
                    }
                }
            }
        )
    }

    var body: some View {
        #if DEBUG
        let _ = { TerminalRenderDiagnostics.fullScreenBodyEvaluations += 1 }()
        #endif
        Group {
            if let session = activeSession, let topSession = stripFocusedSession {
                VStack(spacing: 0) {
                    TerminalTopStrip(
                        sessions: terminalStore.sessions,
                        activeSession: topSession,
                        onDismissCover: {
                            _ = topSession.terminalView.resignFirstResponder()
                            terminalStore.isPresentingWorkspace = false
                            dismiss()
                        },
                        onSelectSession: { selectionBinding.wrappedValue = $0 },
                        onNewSession: { showingNewConnectionSheet = true },
                        onCloseSession: { terminalStore.closeSession(id: $0) }
                    )

                    MobileShareReadOnlyLockBanner(session: topSession)

                    if horizontalSizeClass == .regular && terminalStore.splitMode != .single {
                        TerminalSplitWorkspaceView(
                            primarySession: session,
                            previewShowFontHUD: previewShowFontHUD
                        )
                    } else {
                        TabView(selection: selectionBinding) {
                            ForEach(terminalStore.sessions) { item in
                                TerminalSessionPage(
                                    session: item,
                                    isActive: item.id == session.id,
                                    previewShowFontHUD: previewShowFontHUD && item.id == session.id
                                )
                                .tag(item.id)
                            }
                        }
                        .tabViewStyle(.page(indexDisplayMode: .never))

                        if terminalStore.sessions.count > 1 {
                            sessionPageIndicators(activeID: session.id)
                        }
                    }
                }
                .background(MobilePalette.terminalBackground.ignoresSafeArea())
            } else {
                Color.clear.onAppear {
                    terminalStore.isPresentingWorkspace = false
                    dismiss()
                }
            }
        }
        .onAppear {
            terminalStore.onRequestNewSessionSheet = {
                showingNewConnectionSheet = true
            }
        }
        .onDisappear {
            terminalStore.onRequestNewSessionSheet = nil
        }
        .sheet(isPresented: $showingNewConnectionSheet) {
            NewTerminalSessionSheet(hostedInsideCover: true, onConnected: nil)
        }
        .background { MobileEcosystemTerminalSheetHost() }
    }

    private func sessionPageIndicators(activeID: UUID) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                ForEach(terminalStore.sessions) { item in
                    let isCurrent = item.id == activeID
                    Capsule()
                        .fill(isCurrent ? MobilePalette.text : MobilePalette.line)
                        .frame(width: isCurrent ? 18 : 5, height: 5)
                        .motionAware(MobileMotion.select, value: isCurrent)
                }
            }
            Text("顶部标签切换会话 · 终端内横滑选词 · 双指捏合调字号")
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.muted)
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(MobilePalette.terminalBackground)
    }
}
