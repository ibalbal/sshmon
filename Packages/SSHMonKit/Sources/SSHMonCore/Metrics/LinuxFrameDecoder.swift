import Foundation

public enum LinuxFrameError: Error, Equatable, Sendable {
    case oversizedFrame, invalidFrame, incompleteFrame
}

/// Incremental bounded decoder. SSH bytes are never sanitized before framing.
/// Each JSON record must occupy exactly one line with a fixed SM2 prefix.
public struct LinuxFrameDecoder {
    public init() {}
    public static let maximumFrameBytes = 2 * 1_024 * 1_024
    private static let sm2Prefix = Data("SM2\t".utf8)
    private static let validKinds: Set<String> = ["basic", "temperatures", "volumes", "processes", "containers"]
    private var buffer = Data()
    private var ignoredPreamble = 0
    private let decoder = JSONDecoder()

    public mutating func append(_ data: Data) throws -> [LinuxRawFrame] {
        var frames: [LinuxRawFrame] = []
        var cursor = data.startIndex
        let end = data.endIndex

        while cursor < end {
            if let newline = data[cursor..<end].firstIndex(of: 10) {
                let chunkCount = data.distance(from: cursor, to: newline)
                guard buffer.count + chunkCount <= Self.maximumFrameBytes else {
                    throw LinuxFrameError.oversizedFrame
                }
                if chunkCount > 0 {
                    buffer.append(data[cursor..<newline])
                }
                cursor = data.index(after: newline)

                let releaseBuffer = buffer.count > 262_144
                defer {
                    buffer.removeAll(keepingCapacity: !releaseBuffer)
                }
                guard buffer.starts(with: Self.sm2Prefix) else {
                    ignoredPreamble += buffer.count + 1
                    if ignoredPreamble > 8_192 { throw LinuxFrameError.invalidFrame }
                    continue
                }
                let payload = buffer.dropFirst(4)
                let frame: LinuxRawFrame
                if let direct = try? decoder.decode(LinuxRawFrame.self, from: Data(payload)) {
                    frame = direct
                } else {
                    // Linux process/mount names may occasionally contain non-UTF8 bytes;
                    // repair UTF-8 only on the slow fallback path.
                    let repaired = String(decoding: payload, as: UTF8.self)
                    guard let fallback = try? decoder.decode(LinuxRawFrame.self, from: Data(repaired.utf8)) else {
                        throw LinuxFrameError.invalidFrame
                    }
                    frame = fallback
                }
                guard frame.uptime.isFinite, frame.uptime >= 0, frame.sequence >= 0,
                      !frame.bootID.isEmpty, frame.bootID.utf8.count <= 128,
                      Self.validKinds.contains(frame.kind) else {
                    throw LinuxFrameError.invalidFrame
                }
                frames.append(frame)
            } else {
                let remaining = data.distance(from: cursor, to: end)
                guard buffer.count + remaining <= Self.maximumFrameBytes else {
                    throw LinuxFrameError.oversizedFrame
                }
                buffer.append(data[cursor..<end])
                break
            }
        }
        return frames
    }

    public mutating func finish() throws {
        guard buffer.isEmpty else { throw LinuxFrameError.incompleteFrame }
    }
}
