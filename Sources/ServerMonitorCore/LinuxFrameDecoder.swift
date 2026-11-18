import Foundation

public enum LinuxFrameError: Error, Equatable, Sendable {
    case oversizedFrame, invalidFrame, incompleteFrame
}

/// Incremental bounded decoder. SSH bytes are never sanitized before framing.
/// Each JSON record must occupy exactly one line with a fixed SM2 prefix.
struct LinuxFrameDecoder {
    static let maximumFrameBytes = 2 * 1_024 * 1_024
    private var buffer = Data()
    private var ignoredPreamble = 0

    mutating func append(_ data: Data) throws -> [LinuxRawFrame] {
        var frames: [LinuxRawFrame] = []
        // Process chunks before appending so even one huge read is bounded.
        for byte in data {
            if byte == 10 {
                defer { buffer.removeAll(keepingCapacity: true) }
                guard buffer.starts(with: Data("SM2\t".utf8)) else {
                    ignoredPreamble += buffer.count + 1
                    if ignoredPreamble > 8_192 { throw LinuxFrameError.invalidFrame }
                    continue
                }
                // Linux names can contain non-UTF8 bytes; replace invalid UTF8
                // after frame boundaries are established, not with shell commands.
                let text = String(decoding: buffer.dropFirst(4), as: UTF8.self)
                guard let frame = try? JSONDecoder().decode(LinuxRawFrame.self, from: Data(text.utf8)),
                      frame.uptime.isFinite, frame.uptime >= 0, frame.sequence >= 0,
                      !frame.bootID.isEmpty, frame.bootID.utf8.count <= 128,
                      ["basic", "temperatures", "volumes", "processes", "containers"].contains(frame.kind) else {
                    throw LinuxFrameError.invalidFrame
                }
                frames.append(frame)
            } else {
                guard buffer.count < Self.maximumFrameBytes else { throw LinuxFrameError.oversizedFrame }
                buffer.append(byte)
            }
        }
        return frames
    }

    mutating func finish() throws {
        guard buffer.isEmpty else { throw LinuxFrameError.incompleteFrame }
    }
}
