import AppKit
import SwiftUI

@main
struct SSHMonMacApp: App {
    @NSApplicationDelegateAdaptor(ApplicationDelegate.self) private var appDelegate

    static var demoMode: Bool {
        CommandLine.arguments.contains("--demo") || Bundle.main.bundleIdentifier == "com.sshmon.mac.demo"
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
