import Foundation

enum LayerMode: String, Codable, CaseIterable {
    case backing
    case sublayer
}

enum SubmitMode: String, Codable {
    case displayLink = "displaylink"
    case directNextDrawable = "direct_nextdrawable"
}

enum RunLoopMode: String, Codable {
    case main
    case bgThread = "bgthread"
}

enum WorkloadKind: String, Codable {
    case warmup
    case continuous
    case idleSingleKeepAlive = "idle_single_keepalive"
    case idleSinglePauseAfter = "idle_single_pause_after"
    case idleBurst = "idle_burst"
    case randomInputContinuous = "random_input_continuous"
    case randomInputOnDemand = "random_input_ondemand"
    case directContinuous = "direct_continuous"
    case directIdleSingle = "direct_idle_single"
    case directIdleBurst = "direct_idle_burst"
    case directRandomInput = "direct_random_input"
    case directRandomInputContinuous = "direct_random_input_continuous"
    case directColdNewWindow = "direct_cold_new_window"
}

struct ProbeConfiguration: Codable, Equatable {
    let id: String
    let layerMode: LayerMode
    let maxDrawableCount: Int
    let preferredFrameLatency: Float
    let submitMode: SubmitMode
    let runLoopMode: RunLoopMode

    static func matrixConfigs() -> [ProbeConfiguration] {
        var configs: [ProbeConfiguration] = []
        for layer in [LayerMode.backing, LayerMode.sublayer] {
            for drawables in [2, 3] {
                for latency in [Float(1.0), Float(2.0)] {
                    let latTag = Int(latency)
                    configs.append(
                        ProbeConfiguration(
                            id: "\(layer.rawValue)_d\(drawables)_l\(latTag)",
                            layerMode: layer,
                            maxDrawableCount: drawables,
                            preferredFrameLatency: latency,
                            submitMode: .displayLink,
                            runLoopMode: .main
                        )
                    )
                }
            }
        }
        return configs
    }

    static func directRefConfigs() -> [ProbeConfiguration] {
        var configs: [ProbeConfiguration] = []
        for layer in [LayerMode.backing, LayerMode.sublayer] {
            for drawables in [2, 3] {
                configs.append(
                    ProbeConfiguration(
                        id: "direct_\(layer.rawValue)_d\(drawables)",
                        layerMode: layer,
                        maxDrawableCount: drawables,
                        preferredFrameLatency: 0,
                        submitMode: .directNextDrawable,
                        runLoopMode: .bgThread
                    )
                )
            }
        }
        return configs
    }
}

struct FrameRecord {
    let configID: String
    let workload: WorkloadKind
    let layerMode: LayerMode
    let maxDrawables: Int
    let preferredLatency: Float
    let submitMode: SubmitMode
    let runLoopMode: RunLoopMode
    let trial: Int
    let frameIndex: Int
    let attemptIndex: Int
    let tokenID: UInt64
    let isInputCarry: Bool
    let pausedImmediatelyAfterSubmit: Bool

    let eventTimeS: Double?
    let callbackS: Double
    let afterAcquireS: Double
    let targetTimestampS: Double?
    let targetPresentationS: Double?
    let commitS: Double

    var completedCbS: Double?
    var gpuStartS: Double?
    var gpuEndS: Double?
    var cmdStatus: String = "pending"

    var presentedCbS: Double?
    var presentedTimeS: Double?

    var screenLockedAtSubmit: Bool
    var windowOccludedAtSubmit: Bool
    var appActiveAtSubmit: Bool
    var keyWindowAtSubmit: Bool

    var isZeroPresented: Bool {
        guard let p = presentedTimeS else { return true }
        return p <= 0.0
    }

    var zeroClassification: String = "pending"

    static let csvHeader = [
        "config_id",
        "workload",
        "layer_mode",
        "max_drawables",
        "preferred_latency",
        "submit_mode",
        "runloop_mode",
        "trial",
        "frame_index",
        "attempt_index",
        "token_id",
        "is_input_carry",
        "paused_after_submit",
        "event_time_s",
        "callback_s",
        "after_acquire_s",
        "target_timestamp_s",
        "target_presentation_s",
        "commit_s",
        "completed_cb_s",
        "gpu_start_s",
        "gpu_end_s",
        "cmd_status",
        "presented_cb_s",
        "presented_time_s",
        "is_zero_presented",
        "zero_classification",
        "screen_locked",
        "window_occluded",
        "app_active",
        "key_window",
        "event_to_cb_ms",
        "acquire_ms",
        "cb_to_commit_ms",
        "gpu_dur_ms",
        "cb_to_target_pres_ms",
        "cb_to_presented_ms",
        "commit_to_presented_ms",
        "gpu_end_to_presented_ms",
        "event_to_presented_ms",
        "presented_minus_target_pres_ms",
        "presented_cb_minus_event_ms"
    ].joined(separator: ",")

    private static func fmtOpt(_ v: Double?, digits: Int = 6) -> String {
        guard let v, v.isFinite else { return "" }
        return String(format: "%.\(digits)f", v)
    }

    private static func fmtDiffMs(_ end: Double?, _ start: Double?) -> String {
        guard let end, let start, end.isFinite, start.isFinite else { return "" }
        return String(format: "%.4f", (end - start) * 1000.0)
    }

    func toCSVRow() -> String {
        let validPresented: Double? = (presentedTimeS ?? 0.0) > 0.0 ? presentedTimeS : nil
        let validGpuStart: Double? = (gpuStartS ?? 0.0) > 0.0 ? gpuStartS : nil
        let validGpuEnd: Double? = (gpuEndS ?? 0.0) > 0.0 ? gpuEndS : nil

        let cols: [String] = [
            configID,
            workload.rawValue,
            layerMode.rawValue,
            "\(maxDrawables)",
            String(format: "%.1f", preferredLatency),
            submitMode.rawValue,
            runLoopMode.rawValue,
            "\(trial)",
            "\(frameIndex)",
            "\(attemptIndex)",
            "\(tokenID)",
            isInputCarry ? "1" : "0",
            pausedImmediatelyAfterSubmit ? "1" : "0",
            Self.fmtOpt(eventTimeS, digits: 6),
            Self.fmtOpt(callbackS, digits: 6),
            Self.fmtOpt(afterAcquireS, digits: 6),
            Self.fmtOpt(targetTimestampS, digits: 6),
            Self.fmtOpt(targetPresentationS, digits: 6),
            Self.fmtOpt(commitS, digits: 6),
            Self.fmtOpt(completedCbS, digits: 6),
            Self.fmtOpt(validGpuStart, digits: 6),
            Self.fmtOpt(validGpuEnd, digits: 6),
            cmdStatus,
            Self.fmtOpt(presentedCbS, digits: 6),
            Self.fmtOpt(presentedTimeS, digits: 6),
            isZeroPresented ? "1" : "0",
            zeroClassification,
            screenLockedAtSubmit ? "1" : "0",
            windowOccludedAtSubmit ? "1" : "0",
            appActiveAtSubmit ? "1" : "0",
            keyWindowAtSubmit ? "1" : "0",
            Self.fmtDiffMs(callbackS, eventTimeS),
            Self.fmtDiffMs(afterAcquireS, callbackS),
            Self.fmtDiffMs(commitS, callbackS),
            Self.fmtDiffMs(validGpuEnd, validGpuStart),
            Self.fmtDiffMs(targetPresentationS, callbackS),
            Self.fmtDiffMs(validPresented, callbackS),
            Self.fmtDiffMs(validPresented, commitS),
            Self.fmtDiffMs(validPresented, validGpuEnd),
            Self.fmtDiffMs(validPresented, eventTimeS),
            Self.fmtDiffMs(validPresented, targetPresentationS),
            Self.fmtDiffMs(presentedCbS, eventTimeS)
        ]
        return cols.joined(separator: ",")
    }
}

struct InputEventRecord {
    let configID: String
    let workload: WorkloadKind
    let trial: Int
    let tokenID: UInt64
    let eventTimeS: Double
    var firstEncodedFrameIndex: Int?
    var firstEncodedCallbackS: Double?
    var firstNonZeroFrameIndex: Int?
    var firstNonZeroPresentedS: Double?
    var firstNonZeroPresentedCbS: Double?
    var droppedCarryingFrames: Int = 0
    var timedOut: Bool = false

    static let csvHeader = [
        "config_id",
        "workload",
        "trial",
        "token_id",
        "event_time_s",
        "first_encoded_frame_index",
        "first_encoded_callback_s",
        "first_nonzero_frame_index",
        "first_nonzero_presented_s",
        "first_nonzero_presented_cb_s",
        "dropped_carrying_frames",
        "timed_out",
        "event_to_first_cb_ms",
        "event_to_presented_ms"
    ].joined(separator: ",")

    func toCSVRow() -> String {
        let fmt6: (Double?) -> String = { v in
            guard let v, v.isFinite else { return "" }
            return String(format: "%.6f", v)
        }
        let fmtDiff: (Double?, Double?) -> String = { a, b in
            guard let a, let b, a.isFinite, b.isFinite else { return "" }
            return String(format: "%.4f", (a - b) * 1000.0)
        }
        return [
            configID,
            workload.rawValue,
            "\(trial)",
            "\(tokenID)",
            fmt6(eventTimeS),
            firstEncodedFrameIndex.map(String.init) ?? "",
            fmt6(firstEncodedCallbackS),
            firstNonZeroFrameIndex.map(String.init) ?? "",
            fmt6(firstNonZeroPresentedS),
            fmt6(firstNonZeroPresentedCbS),
            "\(droppedCarryingFrames)",
            timedOut ? "1" : "0",
            fmtDiff(firstEncodedCallbackS, eventTimeS),
            fmtDiff(firstNonZeroPresentedS, eventTimeS)
        ].joined(separator: ",")
    }
}

struct ColdWindowTrialRecord {
    let configID: String
    let trial: Int
    let tokenID: UInt64
    let t0S: Double
    let windowCreatedS: Double
    let firstCbS: Double?
    let winningCommitS: Double?
    let firstNonZeroPresentedS: Double?
    let firstNonZeroPresentedCbS: Double?
    let attempts: Int
    let droppedFrames: Int
    let nilDrawables: Int
    let watchdogTriggers: Int
    let timedOut: Bool
    let appActive: Bool
    let keyWindow: Bool
    let windowOccluded: Bool
    let screenLocked: Bool
    let appActiveAtPresent: Bool
    let keyWindowAtPresent: Bool
    let windowOccludedAtPresent: Bool

    static let csvHeader = [
        "config_id",
        "trial",
        "token_id",
        "t0_s",
        "window_created_s",
        "first_cb_s",
        "winning_commit_s",
        "first_nonzero_presented_s",
        "first_nonzero_presented_cb_s",
        "attempts",
        "dropped_frames",
        "nil_drawables",
        "watchdog_triggers",
        "timed_out",
        "app_active",
        "key_window",
        "window_occluded",
        "screen_locked",
        "app_active_at_present",
        "key_window_at_present",
        "window_occluded_at_present",
        "host_nswindow_ms",
        "after_window_to_presented_ms",
        "commit_to_presented_ms",
        "cold_first_frame_ms"
    ].joined(separator: ",")

    func toCSVRow() -> String {
        let fmt6: (Double?) -> String = { v in
            guard let v, v.isFinite else { return "" }
            return String(format: "%.6f", v)
        }
        let fmtDiff: (Double?, Double?) -> String = { a, b in
            guard let a, let b, a.isFinite, b.isFinite else { return "" }
            return String(format: "%.4f", (a - b) * 1000.0)
        }
        return [
            configID,
            "\(trial)",
            "\(tokenID)",
            fmt6(t0S),
            fmt6(windowCreatedS),
            fmt6(firstCbS),
            fmt6(winningCommitS),
            fmt6(firstNonZeroPresentedS),
            fmt6(firstNonZeroPresentedCbS),
            "\(attempts)",
            "\(droppedFrames)",
            "\(nilDrawables)",
            "\(watchdogTriggers)",
            timedOut ? "1" : "0",
            appActive ? "1" : "0",
            keyWindow ? "1" : "0",
            windowOccluded ? "1" : "0",
            screenLocked ? "1" : "0",
            appActiveAtPresent ? "1" : "0",
            keyWindowAtPresent ? "1" : "0",
            windowOccludedAtPresent ? "1" : "0",
            fmtDiff(windowCreatedS, t0S),
            fmtDiff(firstNonZeroPresentedS, windowCreatedS),
            fmtDiff(firstNonZeroPresentedS, winningCommitS),
            fmtDiff(firstNonZeroPresentedS, t0S)
        ].joined(separator: ",")
    }
}

enum ZeroClassifier {
    static func classify(records: inout [FrameRecord]) {
        // Group indices by (configID, workload, trial) to classify trailing/leading/superseded zeros accurately.
        var groups: [String: [Int]] = [:]
        for idx in records.indices {
            let r = records[idx]
            let key = "\(r.configID)|\(r.workload.rawValue)|\(r.trial)"
            groups[key, default: []].append(idx)
        }
        for (_, indices) in groups {
            let sorted = indices.sorted { records[$0].frameIndex < records[$1].frameIndex }
            let lastIdx = sorted.last
            var sawNonZero = false
            for (pos, idx) in sorted.enumerated() {
                var rec = records[idx]
                if let p = rec.presentedTimeS, p > 0.0 {
                    rec.zeroClassification = "ok"
                    sawNonZero = true
                    records[idx] = rec
                    continue
                }
                if rec.cmdStatus == "nil_drawable" {
                    rec.zeroClassification = "next_drawable_nil"
                } else if rec.cmdStatus == "watchdog_missing_presented" {
                    rec.zeroClassification = "watchdog_missing_presented_handler"
                } else if rec.presentedTimeS == nil {
                    rec.zeroClassification = "handler_timeout_missing"
                } else if rec.screenLockedAtSubmit {
                    rec.zeroClassification = "screen_locked"
                } else if rec.workload == .directColdNewWindow && rec.appActiveAtSubmit && rec.keyWindowAtSubmit {
                    rec.zeroClassification = "cold_window_unmapped_drop"
                } else if rec.windowOccludedAtSubmit {
                    rec.zeroClassification = "window_occluded"
                } else if rec.cmdStatus == "error" {
                    rec.zeroClassification = "gpu_command_error"
                } else if rec.pausedImmediatelyAfterSubmit {
                    rec.zeroClassification = "post_pause_immediate_drop"
                } else if rec.workload == .directColdNewWindow {
                    rec.zeroClassification = "cold_window_unmapped_drop"
                } else if rec.submitMode == .directNextDrawable {
                    rec.zeroClassification = "direct_submit_zero"
                } else if !sawNonZero && (rec.workload == .idleBurst || rec.workload == .continuous || rec.workload == .idleSingleKeepAlive || rec.workload == .idleSinglePauseAfter) {
                    if rec.workload == .idleSingleKeepAlive && rec.attemptIndex == 0 {
                        rec.zeroClassification = "unpause_single_submit_drop"
                    } else {
                        rec.zeroClassification = "unpause_leading_drop"
                    }
                } else if idx == lastIdx && (rec.workload == .idleBurst || rec.workload == .continuous) {
                    rec.zeroClassification = "trailing_pause_boundary_drop"
                } else if pos + 1 < sorted.count {
                    let nextRec = records[sorted[pos + 1]]
                    if let pCb = rec.presentedCbS, let nextPres = nextRec.presentedTimeS, nextPres > 0.0,
                       let nextCommit = nextRec.commitS as Double?, nextCommit <= pCb {
                        rec.zeroClassification = "superseded_before_scanout"
                    } else if rec.workload == .randomInputOnDemand {
                        rec.zeroClassification = "ondemand_active_drop"
                    } else {
                        rec.zeroClassification = "steady_state_drop"
                    }
                } else {
                    rec.zeroClassification = "unknown_zero"
                }
                records[idx] = rec
            }
        }
    }
}
