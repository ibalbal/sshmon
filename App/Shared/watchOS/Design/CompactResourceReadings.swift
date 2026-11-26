import SwiftUI
import SSHMonShared

struct CompactResourceReadings: View {
    let host: HostSnapshot?
    var stale = false
    var firstIndex = 0
    var body: some View {
        let values = [("C", host?.cpuPercent), ("M", host?.memoryPercent), ("D", host?.diskPercent)]
        let ordered = [values[firstIndex]] + values.enumerated().filter { $0.offset != firstIndex }.map(\.element)
        return VStack(spacing: 0) {
            ForEach(ordered, id: \.0) { label, value in
                HStack(spacing: 1) {
                    Text(label).frame(width: 6, alignment: .leading)
                    Text(value.flatMap { $0.isFinite ? String(format: "%.0f", $0) : nil } ?? "—")
                        .fixedSize(horizontal: true, vertical: false).frame(width: 21, alignment: .trailing)
                }.font(.system(size: 9, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundStyle(WatchPalette.resource(value, primary: label == "C", stale: stale))
            }
        }
    }
}
