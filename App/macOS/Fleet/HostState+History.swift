import Foundation
import SSHMonCore

extension HostState {
    func selectNetwork(_ name: String?, userInitiated: Bool = true) {
        if userInitiated {
            userSelectedNetwork = (name != nil)
        }
        guard name != networkName else { return }
        networkName = name
        uploadHistory = []; downloadHistory = []; lastNetworkAt = nil
    }

    static func preferredNetworkName(in networks: [LinuxNetworkInterface]) -> String? {
        let totalTraffic: (LinuxNetworkInterface) -> UInt64 = { net in
            net.receivedBytes > UInt64.max - net.transmittedBytes ? UInt64.max : net.receivedBytes + net.transmittedBytes
        }
        let nonVirtual = networks.filter { !$0.isVirtual && $0.name != "lo" }
        let activeNonVirtual = nonVirtual.filter { totalTraffic($0) > 0 }
        if !activeNonVirtual.isEmpty {
            let best = activeNonVirtual.max { lhs, rhs in
                let lhsHasAddr = !lhs.addresses.isEmpty
                let rhsHasAddr = !rhs.addresses.isEmpty
                if lhsHasAddr != rhsHasAddr { return !lhsHasAddr && rhsHasAddr }
                let lhsBytes = totalTraffic(lhs)
                let rhsBytes = totalTraffic(rhs)
                if lhsBytes != rhsBytes { return lhsBytes < rhsBytes }
                let lhsIsEn0 = lhs.name == "en0"
                let rhsIsEn0 = rhs.name == "en0"
                if lhsIsEn0 != rhsIsEn0 { return !lhsIsEn0 && rhsIsEn0 }
                return lhs.name > rhs.name
            }
            return best?.name
        }
        if let firstNonVirtual = nonVirtual.first(where: { $0.name == "en0" }) ?? nonVirtual.first {
            return firstNonVirtual.name
        }
        return networks.first(where: { $0.name != "lo" && $0.name != "lo0" })?.name
            ?? networks.first(where: { $0.name != "lo" })?.name
    }

    func selectDisk(_ id: String?) {
        guard id != diskID else { return }
        diskID = id
        diskReadHistory = []; diskWriteHistory = []; lastDiskAt = nil
    }

    nonisolated static func demoSparklinePoints(
        _ values: [Double],
        endingAt end: Date = Date(),
        stepSeconds: TimeInterval = 4
    ) -> [MetricPoint] {
        guard !values.isEmpty else { return [] }
        let total = values.count
        return values.enumerated().map { idx, val in
            let offset = TimeInterval(total - 1 - idx) * stepSeconds
            return MetricPoint(date: end.addingTimeInterval(-offset), value: val)
        }
    }

    func refreshStoredHistory() {
        historyQueryTask?.cancel()
        historyQueryGeneration = UUID()
        let generation = historyQueryGeneration, period = historyPeriod
        lastHistoryRefresh = Date()
        guard !isDemo, let requestHistory else {
            storedHistory = []
            historyMessage = isDemo ? "DEMO 不读取或写入真实历史。" : "历史存储尚未就绪。"
            return
        }
        loadingHistory = true
        historyQueryTask = Task { [weak self] in
            do {
                let points = try await requestHistory(period)
                guard !Task.isCancelled, let self, historyQueryGeneration == generation else { return }
                storedHistory = points; loadingHistory = false
                historyMessage = points.isEmpty ? "所选范围暂无已保存数据。" : "\(period.rawValue) · 仅连接期间采样 · 断线留空"
            } catch {
                guard !Task.isCancelled, let self, historyQueryGeneration == generation else { return }
                loadingHistory = false; historyMessage = "历史读取失败：\(cleanLabel(error.localizedDescription))"
            }
        }
    }

    func updatedHistory(_ existing: [MetricPoint], adding value: Double?, at date: Date) -> [MetricPoint] {
        var next = existing
        next.append(MetricPoint(date: date, value: value.flatMap { $0.isFinite ? $0 : nil }))
        if let firstValid = next.firstIndex(where: { date.timeIntervalSince($0.date) <= 60 }) {
            if firstValid > 0 { next.removeFirst(firstValid) }
        } else {
            next.removeAll()
        }
        if next.count > 120 { next.removeFirst(next.count - 120) }
        return next
    }
}
