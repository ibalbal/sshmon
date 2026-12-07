// Package dispatch provides resource-aware NodeDispatchScore ranking,
// cross-machine DAG run orchestration with fail-closed DecisionGate CAS,
// and safe Git hot-handoff packaging (Master Plan M4).
package dispatch

import (
	"math"
	"sort"
	"strings"
	"sync"
	"time"
)

const (
	// Hard safety gate thresholds preventing node disk/memory/CPU exhaustion.
	MinFreeDiskBytes int64   = 2 * 1024 * 1024 * 1024 // 2 GiB
	MinFreeMemBytes  int64   = 512 * 1024 * 1024      // 512 MiB
	MaxCPULoadRatio  float64 = 0.98

	// Fallback reference totals when callers omit totalMemBytes/totalDiskBytes.
	defaultRefMemBytes  float64 = 16 * 1024 * 1024 * 1024 // 16 GiB
	defaultRefDiskBytes float64 = 50 * 1024 * 1024 * 1024 // 50 GiB
	maxLatencyRTTMs     float64 = 500.0

	// SustainedPressureThresholdSec is the minimum continuous pressure window (30s)
	// before the watchdog emits a non-destructive action recommendation.
	SustainedPressureThresholdSec = 30

	// Warning thresholds for sustained memory/disk/CPU pressure evaluation.
	warnFreeMemBytes  int64   = 1536 * 1024 * 1024     // 1.5 GiB
	warnFreeDiskBytes int64   = 5 * 1024 * 1024 * 1024 // 5 GiB
	warnFreeMemRatio  float64 = 0.20
	critFreeMemRatio  float64 = 0.10
	warnFreeDiskRatio float64 = 0.10
	critFreeDiskRatio float64 = 0.05
	warnCPULoadRatio  float64 = 0.85
	critCPULoadRatio  float64 = 0.95

	// Standard dispatch weights (sum = 1.00).
	weightCPU     = 0.30
	weightMem     = 0.30
	weightDisk    = 0.20
	weightGPU     = 0.10
	weightLatency = 0.10

	// GPU-prioritized dispatch weights when requireGpu == true (sum = 1.00).
	weightGPUReqGPU     = 0.50
	weightGPUReqCPU     = 0.17
	weightGPUReqMem     = 0.17
	weightGPUReqDisk    = 0.11
	weightGPUReqLatency = 0.05

	maxWatchdogNodes = 512
)

// NodeScoreInput carries normalized host telemetry used to score one dispatch target.
type NodeScoreInput struct {
	NodeID               string  `json:"nodeId"`
	Label                string  `json:"label"`
	Tier                 string  `json:"tier"`
	Online               bool    `json:"online"`
	CPULoadRatio         float64 `json:"cpuLoadRatio"`
	FreeMemBytes         int64   `json:"freeMemBytes"`
	TotalMemBytes        int64   `json:"totalMemBytes"`
	FreeDiskBytes        int64   `json:"freeDiskBytes"`
	TotalDiskBytes       int64   `json:"totalDiskBytes"`
	GPUHeadroom          float64 `json:"gpuHeadroom"`
	HasGPU               bool    `json:"hasGpu"`
	RTTMs                float64 `json:"rttMs"`
	ActiveWorktrees      int     `json:"activeWorktrees"`
	SustainedPressureSec int     `json:"sustainedPressureSec"`
}

// NodeScoreBreakdown holds each component's weighted contribution (0..100 scale).
type NodeScoreBreakdown struct {
	CPU     float64 `json:"cpu"`
	Memory  float64 `json:"memory"`
	Disk    float64 `json:"disk"`
	GPU     float64 `json:"gpu"`
	Latency float64 `json:"latency"`
}

// NodePressureWarning describes a non-destructive overload recommendation after >= 30s pressure.
type NodePressureWarning struct {
	Level             string `json:"level"`
	Reason            string `json:"reason"`
	RecommendedAction string `json:"recommendedAction"`
}

// NodeScoreResult is the scored, gate-evaluated output for a candidate node.
type NodeScoreResult struct {
	NodeID          string               `json:"nodeId"`
	Label           string               `json:"label"`
	Tier            string               `json:"tier"`
	Score           float64              `json:"score"`
	Eligible        bool                 `json:"eligible"`
	RejectReasons   []string             `json:"rejectReasons"`
	Breakdown       NodeScoreBreakdown   `json:"breakdown"`
	PressureWarning *NodePressureWarning `json:"pressureWarning,omitempty"`
}

// ScoreNodesRequest is the wire request for POST /v1/nodes/score.
type ScoreNodesRequest struct {
	RequireGPU bool             `json:"requireGpu,omitempty"`
	Candidates []NodeScoreInput `json:"candidates"`
}

// ScoreNodesResponse is the wire response for GET/POST /v1/nodes/score.
type ScoreNodesResponse struct {
	RequireGPU bool              `json:"requireGpu"`
	Ranked     []NodeScoreResult `json:"ranked"`
}

// clampCPULoad fails closed to 1.0 on NaN/+Inf so corrupt telemetry never bypasses CPU saturation gates.
func clampCPULoad(v float64) float64 {
	if math.IsNaN(v) || math.IsInf(v, 1) {
		return 1.0
	}
	if math.IsInf(v, -1) || v < 0 {
		return 0.0
	}
	if v > 1.0 {
		return 1.0
	}
	return v
}

// clampUnit clamps a headroom/ratio signal to [0, 1], treating NaN/-Inf as 0 and +Inf as 1.
func clampUnit(v float64) float64 {
	if math.IsNaN(v) || math.IsInf(v, -1) || v < 0 {
		return 0.0
	}
	if math.IsInf(v, 1) || v > 1.0 {
		return 1.0
	}
	return v
}

// sanitizeRTTMs treats NaN/+Inf as maxLatencyRTTMs (worst score) and negative/-Inf as 0.
func sanitizeRTTMs(v float64) float64 {
	if math.IsNaN(v) || math.IsInf(v, 1) {
		return maxLatencyRTTMs
	}
	if math.IsInf(v, -1) || v < 0 {
		return 0.0
	}
	return v
}

func computeFreeRatio(freeBytes, totalBytes int64, fallbackRef float64) float64 {
	if freeBytes <= 0 {
		return 0.0
	}
	if totalBytes > 0 {
		return clampUnit(float64(freeBytes) / float64(totalBytes))
	}
	return clampUnit(float64(freeBytes) / fallbackRef)
}

func roundScore(v float64) float64 {
	if math.IsNaN(v) || math.IsInf(v, 0) {
		return 0
	}
	r := math.Round(v*10000) / 10000
	if r < 0 {
		return 0
	}
	if r > 100 {
		return 100
	}
	return r
}

// EvaluatePressureWarning inspects whether a node has suffered >= 30s of sustained memory,
// disk, or CPU pressure and returns a non-destructive recommendation when triggered.
func EvaluatePressureWarning(in NodeScoreInput) *NodePressureWarning {
	if in.SustainedPressureSec < SustainedPressureThresholdSec {
		return nil
	}
	cpu := clampCPULoad(in.CPULoadRatio)
	memRatio := computeFreeRatio(in.FreeMemBytes, in.TotalMemBytes, defaultRefMemBytes)
	diskRatio := computeFreeRatio(in.FreeDiskBytes, in.TotalDiskBytes, defaultRefDiskBytes)

	var reasons []string
	critical := false

	if in.FreeMemBytes < MinFreeMemBytes || memRatio < critFreeMemRatio {
		critical = true
		reasons = append(reasons, "memory pressure critical")
	} else if in.FreeMemBytes < warnFreeMemBytes || memRatio < warnFreeMemRatio {
		reasons = append(reasons, "low free memory")
	}

	if in.FreeDiskBytes < MinFreeDiskBytes || diskRatio < critFreeDiskRatio {
		critical = true
		reasons = append(reasons, "disk space critical")
	} else if in.FreeDiskBytes < warnFreeDiskBytes || diskRatio < warnFreeDiskRatio {
		reasons = append(reasons, "low free disk")
	}

	if cpu >= critCPULoadRatio {
		critical = true
		reasons = append(reasons, "cpu load critical")
	} else if cpu >= warnCPULoadRatio {
		reasons = append(reasons, "high cpu load")
	}

	if len(reasons) == 0 {
		return nil
	}

	level := "warning"
	if critical {
		level = "critical"
	}
	action := "pause_next_dag_wave"
	if in.ActiveWorktrees > 1 {
		action = "sleep_oldest_idle_worktree"
	}
	return &NodePressureWarning{
		Level:             level,
		Reason:            strings.Join(reasons, "; "),
		RecommendedAction: action,
	}
}

// ScoreNode evaluates hard safety gates, exact weighted score (0..100), component breakdown,
// and sustained pressure watchdog warning for a single candidate node.
func ScoreNode(in NodeScoreInput, requireGPU bool) NodeScoreResult {
	cpu := clampCPULoad(in.CPULoadRatio)
	memRatio := computeFreeRatio(in.FreeMemBytes, in.TotalMemBytes, defaultRefMemBytes)
	diskScore := computeFreeRatio(in.FreeDiskBytes, in.TotalDiskBytes, defaultRefDiskBytes)
	gpuScore := 0.0
	if in.HasGPU {
		gpuScore = clampUnit(in.GPUHeadroom)
	}
	rtt := sanitizeRTTMs(in.RTTMs)
	latScore := clampUnit(1.0 - rtt/maxLatencyRTTMs)

	wCPU, wMem, wDisk, wGPU, wLat := weightCPU, weightMem, weightDisk, weightGPU, weightLatency
	if requireGPU {
		wCPU, wMem, wDisk, wGPU, wLat = weightGPUReqCPU, weightGPUReqMem, weightGPUReqDisk, weightGPUReqGPU, weightGPUReqLatency
	}

	cpuPts := roundScore(wCPU * (1.0 - cpu) * 100.0)
	memPts := roundScore(wMem * memRatio * 100.0)
	diskPts := roundScore(wDisk * diskScore * 100.0)
	gpuPts := roundScore(wGPU * gpuScore * 100.0)
	latPts := roundScore(wLat * latScore * 100.0)

	rawTotal := (wCPU*(1.0-cpu) + wMem*memRatio + wDisk*diskScore + wGPU*gpuScore + wLat*latScore) * 100.0

	reasons := make([]string, 0, 5)
	if !in.Online {
		reasons = append(reasons, "offline")
	}
	if in.FreeDiskBytes < MinFreeDiskBytes {
		reasons = append(reasons, "free_disk_below_2gib")
	}
	if in.FreeMemBytes < MinFreeMemBytes {
		reasons = append(reasons, "free_mem_below_512mib")
	}
	if cpu >= MaxCPULoadRatio {
		reasons = append(reasons, "cpu_load_saturated")
	}
	if requireGPU && !in.HasGPU {
		reasons = append(reasons, "gpu_required")
	}

	eligible := len(reasons) == 0
	score := 0.0
	if eligible {
		score = roundScore(rawTotal)
	}

	return NodeScoreResult{
		NodeID:        strings.TrimSpace(in.NodeID),
		Label:         strings.TrimSpace(in.Label),
		Tier:          strings.TrimSpace(in.Tier),
		Score:         score,
		Eligible:      eligible,
		RejectReasons: reasons,
		Breakdown: NodeScoreBreakdown{
			CPU:     cpuPts,
			Memory:  memPts,
			Disk:    diskPts,
			GPU:     gpuPts,
			Latency: latPts,
		},
		PressureWarning: EvaluatePressureWarning(in),
	}
}

// RankNodes scores and deterministically ranks candidate nodes:
// eligible desc, score desc, rttMs asc, nodeId asc.
func RankNodes(candidates []NodeScoreInput, requireGPU bool) []NodeScoreResult {
	type pair struct {
		res NodeScoreResult
		rtt float64
	}
	pairs := make([]pair, 0, len(candidates))
	for _, c := range candidates {
		pairs = append(pairs, pair{
			res: ScoreNode(c, requireGPU),
			rtt: sanitizeRTTMs(c.RTTMs),
		})
	}
	sort.Slice(pairs, func(i, j int) bool {
		if pairs[i].res.Eligible != pairs[j].res.Eligible {
			return pairs[i].res.Eligible
		}
		if pairs[i].res.Score != pairs[j].res.Score {
			return pairs[i].res.Score > pairs[j].res.Score
		}
		if pairs[i].rtt != pairs[j].rtt {
			return pairs[i].rtt < pairs[j].rtt
		}
		return pairs[i].res.NodeID < pairs[j].res.NodeID
	})
	out := make([]NodeScoreResult, len(pairs))
	for i := range pairs {
		out[i] = pairs[i].res
	}
	return out
}

// PressureSample captures one instantaneous telemetry sample for the 30s runtime pressure watchdog.
type PressureSample struct {
	NodeID          string
	CPULoadRatio    float64
	FreeMemBytes    int64
	TotalMemBytes   int64
	SwapUsedRatio   float64
	FreeDiskBytes   int64
	TotalDiskBytes  int64
	ActiveWorktrees int
}

type nodePressureState struct {
	since time.Time
	last  time.Time
}

// PressureWatchdog tracks continuous memory, swap, disk, or CPU pressure per node
// and emits a NodePressureWarning once pressure persists for >= window (default 30s).
type PressureWatchdog struct {
	mu     sync.Mutex
	window time.Duration
	state  map[string]nodePressureState
}

// NewPressureWatchdog creates a PressureWatchdog with the given sustained duration (defaults to 30s).
func NewPressureWatchdog(window time.Duration) *PressureWatchdog {
	if window <= 0 {
		window = SustainedPressureThresholdSec * time.Second
	}
	return &PressureWatchdog{
		window: window,
		state:  make(map[string]nodePressureState),
	}
}

// Observe records sample at timestamp now and returns a warning once continuous pressure
// reaches or exceeds the configured window (default 30s).
func (w *PressureWatchdog) Observe(sample PressureSample, now time.Time) *NodePressureWarning {
	if w == nil {
		return nil
	}
	nodeID := strings.TrimSpace(sample.NodeID)
	if nodeID == "" {
		return nil
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}

	probe := NodeScoreInput{
		NodeID:               nodeID,
		CPULoadRatio:         sample.CPULoadRatio,
		FreeMemBytes:         sample.FreeMemBytes,
		TotalMemBytes:        sample.TotalMemBytes,
		FreeDiskBytes:        sample.FreeDiskBytes,
		TotalDiskBytes:       sample.TotalDiskBytes,
		ActiveWorktrees:      sample.ActiveWorktrees,
		SustainedPressureSec: SustainedPressureThresholdSec,
	}
	swapRatio := clampUnit(sample.SwapUsedRatio)
	instant := EvaluatePressureWarning(probe)
	if swapRatio >= 0.75 {
		swapLevel := "warning"
		swapReason := "swap surge"
		if swapRatio >= 0.90 {
			swapLevel = "critical"
			swapReason = "swap pressure critical"
		}
		if instant == nil {
			action := "pause_next_dag_wave"
			if sample.ActiveWorktrees > 1 {
				action = "sleep_oldest_idle_worktree"
			}
			instant = &NodePressureWarning{
				Level:             swapLevel,
				Reason:            swapReason,
				RecommendedAction: action,
			}
		} else {
			if swapLevel == "critical" {
				instant.Level = "critical"
			}
			instant.Reason = instant.Reason + "; " + swapReason
		}
	}

	w.mu.Lock()
	defer w.mu.Unlock()

	if instant == nil {
		delete(w.state, nodeID)
		return nil
	}

	st, ok := w.state[nodeID]
	if !ok || now.Before(st.since) {
		if len(w.state) >= maxWatchdogNodes {
			w.evictOldestLocked()
		}
		w.state[nodeID] = nodePressureState{since: now, last: now}
		return nil
	}
	st.last = now
	w.state[nodeID] = st
	if now.Sub(st.since) < w.window {
		return nil
	}
	return instant
}

// Clear resets tracked pressure state for nodeID.
func (w *PressureWatchdog) Clear(nodeID string) {
	if w == nil {
		return
	}
	w.mu.Lock()
	delete(w.state, strings.TrimSpace(nodeID))
	w.mu.Unlock()
}

func (w *PressureWatchdog) evictOldestLocked() {
	var oldestKey string
	var oldest time.Time
	first := true
	for k, v := range w.state {
		if first || v.last.Before(oldest) {
			oldestKey = k
			oldest = v.last
			first = false
		}
	}
	if !first {
		delete(w.state, oldestKey)
	}
}
