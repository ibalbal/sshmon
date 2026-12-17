import SwiftUI

extension ServerEditorSheet {
    private var activeInspectorTab: InspectorTab {
        guard editingExisting else { return .connection }
        if model.settingsRoute == .hostPanel { return .panel }
        return connectionSubTab == .security ? .security : .connection
    }

    var inspectorTabBinding: Binding<InspectorTab> {
        Binding(
            get: { activeInspectorTab },
            set: { next in
                switch next {
                case .connection: connectionSubTab = .auth; model.settingsRoute = .connection
                case .panel: model.settingsRoute = .hostPanel
                case .security: connectionSubTab = .security; model.settingsRoute = .connection
                }
            }
        )
    }

    func ensureConnectionTab() {
        connectionSubTab = .auth
        if model.settingsRoute == .hostPanel { model.settingsRoute = .connection }
    }
}
