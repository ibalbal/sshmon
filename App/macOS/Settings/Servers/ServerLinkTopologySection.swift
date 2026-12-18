import SwiftUI
import SSHMonCore

struct ServerLinkTopologySection: View {
    @Environment(\.serverEditorBinding) private var editor
    var model: AppModel
    let draft: ServerDefinition
    var password: String = ""
    var passphrase: String = ""
    var onEditMiddleHop: (() -> Void)? = nil

    @State private var isTesting = false
    @State private var report: AirTTYProbeReport?
    @State private var errorMessage: String?
    @State private var probeTask: Task<Void, Never>?

    var body: some View {
        let liveRTT = model.states[draft.id]?.liveRTTMillis
        let graph = model.buildServerTopology(draft: draft, report: report, isTesting: isTesting, liveRTTMillis: liveRTT)
        return LinkTopologyView(mode: .inlineRoute(
            nodes: graph.nodes, edges: graph.edges, isTesting: isTesting, liveRTTMillis: liveRTT,
            report: report, errorMessage: errorMessage, onRunProbe: runProbe, onCancelProbe: cancelProbe,
            onEditMiddleHop: (draft.jumpChannelID != nil || draft.peerNodeID != nil) ? onEditMiddleHop : nil
        ))
        .onChange(of: draft) { _, _ in resetProbe() }
        .onChange(of: password) { _, _ in resetProbe() }
        .onChange(of: passphrase) { _, _ in resetProbe() }
        .onDisappear { cancelProbe() }
    }

    private func runProbe() {
        resetProbe(); isTesting = true
        let targetDraft = draft; let pw = password.isEmpty ? nil : password
        let pp = passphrase.isEmpty ? nil : passphrase
        probeTask = Task {
            do {
                let res = try await model.testServerConnection(draft: targetDraft, password: pw, passphrase: pp, editor: editor)
                if !Task.isCancelled { report = res; isTesting = false }
            } catch {
                if !Task.isCancelled { errorMessage = SSHOutputSanitizer.clean(error.localizedDescription); isTesting = false }
            }
        }
    }

    private func resetProbe() {
        cancelProbe(); report = nil; errorMessage = nil
    }

    private func cancelProbe() {
        probeTask?.cancel(); probeTask = nil
        isTesting = false
    }
}
