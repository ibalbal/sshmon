import Foundation

package struct LinuxProcessStat {
    package var pid: Int
    package var name: String
    package var state: String
    package var userTicks: UInt64
    package var systemTicks: UInt64
    package var startTime: UInt64
    package var rssPages: UInt64

    package static func parse(_ line: String) -> Self? {
        guard let opening = line.firstIndex(of: "("), let closing = line.lastIndex(of: ")"), opening < closing,
              let pid = Int(line[..<opening].trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        let fields = line[line.index(after: closing)...].split(whereSeparator: { $0.isWhitespace })
        guard fields.count >= 22, let user = UInt64(fields[11]), let system = UInt64(fields[12]),
              let start = UInt64(fields[19]), let pages = UInt64(fields[21]) else { return nil }
        return .init(pid: pid, name: String(line[line.index(after: opening)..<closing]), state: String(fields[0]),
                     userTicks: user, systemTicks: system, startTime: start, rssPages: pages)
    }
}

package enum LinuxUnitParser {
    package static func bytes(_ input: String) -> UInt64? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = value.split(maxSplits: 1, whereSeparator: { !("0123456789.eE+-".contains($0)) })
        guard let numberPart = parts.first, let number = Double(numberPart), number.isFinite, number >= 0 else { return nil }
        let suffix = value.dropFirst(numberPart.count).trimmingCharacters(in: .whitespaces).lowercased()
        let powers: [String: Double] = ["": 1, "b": 1, "kb": 1e3, "mb": 1e6, "gb": 1e9, "tb": 1e12,
                                       "kib": 1_024, "mib": 1_048_576, "gib": 1_073_741_824, "tib": 1_099_511_627_776]
        guard let multiplier = powers[suffix], number * multiplier < Double(UInt64.max) else { return nil }
        return UInt64(number * multiplier)
    }
    package static func percent(_ input: String) -> Double? {
        let value = Double(input.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces))
        return value.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }
}
