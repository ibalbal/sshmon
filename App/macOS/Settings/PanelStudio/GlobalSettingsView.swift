import SwiftUI
import SSHMonCore

struct GlobalSettingsView: View {
    var model: AppModel

    var body: some View {
        switch model.globalSettingsPage {
        case .panels, .strip:
            WorkspaceStudioView(model: model)
        case .autonomy:
            AutonomyAndQuotaSettingsView(model: model, meshController: model.meshController)
        case .monitoring:
            AlertsAndHistoryPageView(services: model.services, options: model.services.options)
        case .system:
            SystemAndCrossDevicePageView(
                model: model,
                meshController: model.meshController,
                options: model.services.options
            )
        }
    }
}
