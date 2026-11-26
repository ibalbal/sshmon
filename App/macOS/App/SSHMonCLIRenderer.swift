import AppKit
import Foundation
import SSHMonCore
import SwiftUI

@MainActor
enum SSHMonCLIRenderer {
    static func runAndExitIfRequested(demoMode: Bool) {
        if CommandLine.arguments.contains("--render-view"),
           let index = CommandLine.arguments.firstIndex(of: "--snapshot"),
           index + 1 < CommandLine.arguments.count {
            renderPanelSnapshot(
                to: URL(fileURLWithPath: CommandLine.arguments[index + 1]),
                demoMode: demoMode
            )
            exit(0)
        }
        if CommandLine.arguments.contains("--render-settings"),
           let index = CommandLine.arguments.firstIndex(of: "--output"),
           index + 1 < CommandLine.arguments.count {
            renderSettingsGallery(
                to: URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true)
            )
            exit(0)
        }
    }

    static func renderPanelSnapshot(to outputURL: URL, demoMode: Bool) {
        _ = NSApplication.shared
        AppAppearanceStore.shared.apply()
        let state = HostState(server: ServerDefinition(name: "production-01", host: "demo.invalid"), isDemo: demoMode)
        let content = PanelView(model: state)
            .frame(width: 320, height: 660)
            .preferredColorScheme(AppAppearanceStore.shared.colorScheme)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let data = rep.representation(using: .png, properties: [:]) else {
            fputs("SSHMonCLIRenderer: failed to render panel snapshot\n", stderr)
            exit(1)
        }
        do {
            try FileManager.default.createDirectory(
                at: outputURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: outputURL, options: .atomic)
        } catch {
            fputs("SSHMonCLIRenderer: failed to write panel snapshot to \(outputURL.path): \(error)\n", stderr)
            exit(1)
        }
    }

    static func renderSettingsGallery(to directory: URL) {
        _ = NSApplication.shared
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let model = AppModel(isDemo: true)
        let rect = NSRect(x: 0, y: 0, width: 860, height: 660)
        let window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false

        let pages: [(String, ColorScheme, () -> Void)] = [
            ("01-fleet-dark", .dark, { model.selectServer(model.servers.first?.id) }),
            ("02-fleet-light", .light, { model.selectServer(model.servers.first?.id) }),
            ("03-add-server-dark", .dark, { model.selectServer(nil) }),
            ("04-host-panel-dark", .dark, { if let id = model.servers.first?.id { model.showPanelSettings(for: id) } }),
            ("05-mesh-dark", .dark, { model.settingsRoute = .mesh }),
            ("06-mesh-light", .light, { model.settingsRoute = .mesh }),
            ("07-channels-dark", .dark, { model.settingsRoute = .channels }),
            ("08-workspace-panels-dark", .dark, { model.showGlobalSettings(page: .panels) }),
            ("08b-workspace-panels-light", .light, { model.showGlobalSettings(page: .panels) }),
            ("09-workspace-dock-dark", .dark, { model.showGlobalSettings(page: .strip) }),
            ("10-alerts-history-dark", .dark, { model.showGlobalSettings(page: .monitoring) }),
            ("11-system-watch-dark", .dark, { model.showGlobalSettings(page: .watch) })
        ]
        for (name, scheme, configure) in pages {
            model.updateAppAppearance(scheme == .dark ? .dark : .light)
            configure()
            let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            window.appearance = appearance
            let hosting = NSHostingView(
                rootView: SettingsView(model: model)
                    .ignoresSafeArea(.container, edges: .top)
                    .environment(\.colorScheme, scheme)
            )
            hosting.safeAreaRegions = []
            hosting.appearance = appearance
            hosting.frame = rect
            window.contentView = hosting
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            hosting.layoutSubtreeIfNeeded()
            if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: directory.appendingPathComponent("\(name).png"))
                }
            }
        }
    }
}
