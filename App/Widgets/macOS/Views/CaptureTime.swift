import SSHMonShared
import SwiftUI

struct CaptureTime: View {
    let host: HostSnapshot
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 3) {
            if !compact {
                Text("采样于")
            }
            if let date = host.sampledAt {
                Text(date, style: .time)
            } else {
                Text("—")
            }
        }
        .font(.system(size: compact ? 10 : 10.5, weight: .medium, design: .rounded))
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }
}
