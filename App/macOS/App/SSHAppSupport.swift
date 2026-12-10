import Foundation

enum SSHAppSupport {
    static func netdURL(candidates: [URL]? = nil) -> URL? {
        let fm = FileManager.default
        let searchList: [URL]
        if let candidates {
            searchList = candidates
        } else {
            var urls: [URL] = [
                Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/sshmon-netd"),
                URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("sshmon-netd")
            ]
            let cwd = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
            urls.append(cwd.appendingPathComponent("build/SSH Mon.app/Contents/Helpers/sshmon-netd"))
            urls.append(cwd.appendingPathComponent(".build/mesh/sshmon-netd"))

            var parent = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            for _ in 0..<6 {
                parent = parent.deletingLastPathComponent()
                if fm.fileExists(atPath: parent.appendingPathComponent("SSHMon.xcodeproj").path)
                    || fm.fileExists(atPath: parent.appendingPathComponent("Package.swift").path) {
                    urls.append(parent.appendingPathComponent("build/SSH Mon.app/Contents/Helpers/sshmon-netd"))
                    urls.append(parent.appendingPathComponent(".build/mesh/sshmon-netd"))
                    break
                }
            }
            searchList = urls
        }
        return searchList.first { fm.isExecutableFile(atPath: $0.path) }
    }
}
