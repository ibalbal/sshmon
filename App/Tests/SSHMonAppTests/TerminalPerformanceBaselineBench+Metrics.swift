import AppKit
import Darwin
import Foundation
import MetalKit
import QuartzCore
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac
@testable import SwiftTerm

extension TerminalPerformanceBaselineBench {
    // MARK: - Metrics Math & Darwin Samplers

    struct FrameStats {
        let avgFPS: Double
        let worst1sFPS: Double
        let worstInstantFPS: Double
        let droppedFrames: Int
        let dropRatePercent: Double
        let p95IntervalMs: Double
        let p99IntervalMs: Double
        let maxIntervalMs: Double
    }

    func computeFrameStats(timestamps: [CFTimeInterval], duration: Double, targetFPS: Int) -> FrameStats {
        let count = timestamps.count
        guard count >= 2 else {
            return FrameStats(
                avgFPS: Double(count) / max(0.001, duration),
                worst1sFPS: Double(count),
                worstInstantFPS: 0,
                droppedFrames: max(0, Int(round(duration * Double(targetFPS))) - count),
                dropRatePercent: count == 0 ? 100.0 : 0.0,
                p95IntervalMs: 0,
                p99IntervalMs: 0,
                maxIntervalMs: 0
            )
        }
        let targetPeriod = 1.0 / Double(max(1, targetFPS))
        var deltas: [Double] = []
        deltas.reserveCapacity(count - 1)
        var dropped = 0
        for i in 1..<count {
            let dt = timestamps[i] - timestamps[i - 1]
            deltas.append(dt)
            if dt > targetPeriod * 1.5 {
                dropped += max(1, Int(round(dt / targetPeriod)) - 1)
            }
        }
        let sorted = deltas.sorted()
        let maxDt = sorted.last ?? targetPeriod
        let p95Dt = sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))]
        let p99Dt = sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.99))]

        // 1-second full-window buckets for worst sustained FPS.
        let t0 = timestamps[0]
        let span = max(0.001, timestamps[count - 1] - t0)
        let fullBuckets = max(1, Int(floor(span)))
        var bucketCounts = Array(repeating: 0, count: fullBuckets)
        for ts in timestamps {
            let b = Int(floor(ts - t0))
            if b >= 0 && b < fullBuckets {
                bucketCounts[b] += 1
            }
        }
        let worst1s = Double(bucketCounts.min() ?? 0)
        let totalExpected = Double(count + dropped)
        let dropPct = totalExpected > 0 ? (Double(dropped) / totalExpected) * 100.0 : 0.0

        return FrameStats(
            avgFPS: Double(count - 1) / span,
            worst1sFPS: worst1s,
            worstInstantFPS: maxDt > 0 ? 1.0 / maxDt : 0,
            droppedFrames: dropped,
            dropRatePercent: dropPct,
            p95IntervalMs: p95Dt * 1000.0,
            p99IntervalMs: p99Dt * 1000.0,
            maxIntervalMs: maxDt * 1000.0
        )
    }

    func sampleMemoryMiB() -> (rssMiB: Double, physFootprintMiB: Double) {
        var basicInfo = mach_task_basic_info()
        var basicCount = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let k1 = withUnsafeMutablePointer(to: &basicInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &basicCount)
            }
        }
        let rss = k1 == KERN_SUCCESS ? Double(basicInfo.resident_size) / (1024.0 * 1024.0) : 0

        var vmInfo = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let k2 = withUnsafeMutablePointer(to: &vmInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
            }
        }
        let footprint = k2 == KERN_SUCCESS ? Double(vmInfo.phys_footprint) / (1024.0 * 1024.0) : rss
        return (rss, footprint)
    }

    func sampleProcessCPUTimeSeconds() -> Double {
        var ru = rusage()
        guard getrusage(RUSAGE_SELF, &ru) == 0 else { return 0 }
        let user = Double(ru.ru_utime.tv_sec) + Double(ru.ru_utime.tv_usec) / 1_000_000.0
        let sys = Double(ru.ru_stime.tv_sec) + Double(ru.ru_stime.tv_usec) / 1_000_000.0
        return user + sys
    }

    func average(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / Double(values.count)
    }
}

// MARK: - Probes & Serializable Report Models

@MainActor
final class MetalDrawCounterProxy: NSObject, @preconcurrency MTKViewDelegate {
    weak var target: MTKViewDelegate?
    private(set) var drawTimestamps: [CFTimeInterval] = []

    init(target: MTKViewDelegate?) {
        self.target = target
        super.init()
    }

    func reset() {
        drawTimestamps.removeAll(keepingCapacity: true)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        target?.mtkView(view, drawableSizeWillChange: size)
    }

    func draw(in view: MTKView) {
        drawTimestamps.append(CACurrentMediaTime())
        target?.draw(in: view)
    }
}

@MainActor
final class VSyncProbe: NSObject {
    private weak var window: NSWindow?
    private let fallbackFPS: Int
    private var link: CADisplayLink?
    private var timer: DispatchSourceTimer?
    private(set) var timestamps: [CFTimeInterval] = []
    var onTick: ((CFTimeInterval) -> Void)?
    private(set) var targetFPS: Int
    private(set) var isTimerFallback: Bool = false

    init(window: NSWindow, fallbackFPS: Int = 120) {
        self.window = window
        self.fallbackFPS = max(60, fallbackFPS)
        self.targetFPS = max(60, (window.screen ?? NSScreen.main)?.maximumFramesPerSecond ?? self.fallbackFPS)
        super.init()
    }

    /// Starts `CADisplayLink` first; if fewer than 2 ticks arrive within 200ms
    /// (headless / sleeping / locked virtual display), falls back to a strict main-thread
    /// `DispatchSourceTimer` at `fallbackFPS` (default 120 Hz).
    func startAndVerify() async {
        stop()
        timestamps.removeAll(keepingCapacity: true)
        if let window, let screen = window.screen ?? NSScreen.main {
            let maxFPS = max(60, screen.maximumFramesPerSecond)
            self.targetFPS = maxFPS
            let l = window.displayLink(target: self, selector: #selector(handleTick(_:)))
            let fps = Float(maxFPS)
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: fps, preferred: fps)
            l.add(to: .main, forMode: .common)
            self.link = l
            try? await Task.sleep(for: .milliseconds(200))
            if timestamps.count >= 2 {
                self.isTimerFallback = false
                timestamps.removeAll(keepingCapacity: true)
                return
            }
            l.isPaused = true
            l.remove(from: .main, forMode: .common)
            self.link = nil
        }
        self.isTimerFallback = true
        self.targetFPS = fallbackFPS
        timestamps.removeAll(keepingCapacity: true)
        let intervalNs = Int(1_000_000_000.0 / Double(fallbackFPS))
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        t.schedule(deadline: .now(), repeating: .nanoseconds(intervalNs), leeway: .microseconds(500))
        t.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = CACurrentMediaTime()
                self.timestamps.append(now)
                self.onTick?(now)
            }
        }
        self.timer = t
        t.resume()
    }

    func reset() {
        timestamps.removeAll(keepingCapacity: true)
    }

    func stop() {
        link?.isPaused = true
        link?.remove(from: .main, forMode: .common)
        link = nil
        timer?.setEventHandler {}
        timer?.cancel()
        timer = nil
        onTick = nil
    }

    @objc private func handleTick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        timestamps.append(now)
        onTick?(now)
    }
}

struct BenchReport: Codable {
    let timestampISO8601: String
    let pid: Int32
    let hasLiveDisplay: Bool
    let displayMode: String
    let screenMaxFPS: Int
    let screenBackingScale: Double
    let metalHardwareSupported: Bool
    let payloadBytes: Int64
    let scrollLinesTarget: Int
    let scrollSecondsTarget: Double
    let concurrentSessionsTarget: Int
    let concurrentSecondsTarget: Double
    let streamLinesPerSecPerSession: Int
    let modes: [String: BenchModeResult]
    let notes: [String]
}

struct BenchModeResult: Codable {
    let modeLabel: String
    let usingMetalRenderer: Bool
    let terminalCols: Int
    let terminalRows: Int
    let cat50MB: CatBenchResult
    let scroll100k: ScrollBenchResult
    let concurrent5: ConcurrentBenchResult
}

struct CatBenchResult: Codable {
    let elapsedSeconds: Double
    let throughputMiBPerSec: Double
    let targetFPS: Int
    let vsyncTicksDelivered: Int
    let vsyncDroppedFrames: Int
    let vsyncDropRatePercent: Double
    let maxFrameIntervalMs: Double
    let p95FrameIntervalMs: Double
    let metalFramesDrawn: Int
}

struct ScrollBenchResult: Codable {
    let fillElapsedSeconds: Double
    let scrollbackLinesActual: Int
    let scrollDurationSeconds: Double
    let scrollStepsApplied: Int
    let targetFPS: Int
    let vsyncAvgFPS: Double
    let vsyncWorst1sFPS: Double
    let vsyncWorstInstantFPS: Double
    let vsyncDroppedFrames: Int
    let vsyncP95IntervalMs: Double
    let vsyncP99IntervalMs: Double
    let vsyncMaxIntervalMs: Double
    let metalFramesDrawn: Int
    let metalAvgFPS: Double
    let metalWorst1sFPS: Double
    let metalMaxIntervalMs: Double
}

struct ConcurrentBenchResult: Codable {
    let sessionCount: Int
    let sampleDurationSeconds: Double
    let sampleCount: Int
    let targetLinesPerSecPerSession: Int
    let baselineRSSMiB: Double
    let avgRSSMiB: Double
    let peakRSSMiB: Double
    let baselineFootprintMiB: Double
    let avgFootprintMiB: Double
    let peakFootprintMiB: Double
    let avgCPUPercent: Double
    let peakCPUPercent: Double
}
