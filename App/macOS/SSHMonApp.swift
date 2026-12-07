import AppKit
import SSHMonShared
import SwiftUI

@main
struct SSHMonMacApp: App {
    @NSApplicationDelegateAdaptor(ApplicationDelegate.self) private var appDelegate

    static var demoMode: Bool {
        CommandLine.arguments.contains("--demo") || Bundle.main.bundleIdentifier == BrandConstants.macDemoBundleID
    }

    init() {
        SSHMonCLIRenderer.runAndExitIfRequested(demoMode: Self.demoMode)
    }

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}
