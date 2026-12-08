package netd

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"path/filepath"
	"strings"
	"sync"

	"sshmon/mesh/agent"
	"sshmon/mesh/proto"
)

const (
	maxResumeControlBodyBytes = 64 * 1024

	autonomyDefaultsRoute      = "/v1/agent/autonomy/defaults"
	autonomySessionsPrefix     = "/v1/agent/autonomy/sessions/"
	resumeTasksCollectionRoute = "/v1/agent/resume/tasks"
	resumeTasksItemPrefix      = "/v1/agent/resume/tasks/"
)

var (
	resumeSchedulers sync.Map // map[*Daemon]*agent.ResumeScheduler
	errBodyTooLarge  = errors.New("request body exceeds 64 KiB limit")
)

type autonomySessionPolicyResponse struct {
	Override  *agent.SessionAutonomyPolicy `json:"override,omitempty"`
	Effective agent.EffectiveSessionPolicy `json:"effective"`
}

type autonomySessionDeleteResponse struct {
	Deleted   bool                         `json:"deleted"`
	Effective agent.EffectiveSessionPolicy `json:"effective"`
}

type resumeTasksListResponse struct {
	Tasks []agent.ScheduledResumeTask `json:"tasks"`
}

type resumeTaskActionResponse struct {
	Task          agent.ScheduledResumeTask  `json:"task"`
	Dispatched    bool                       `json:"dispatched,omitempty"`
	DispatchEvent *agent.ResumeDispatchEvent `json:"dispatchEvent,omitempty"`
}

type resumeSwitchEngineRequest struct {
	TargetEngine string `json:"targetEngine"`
}

func (d *Daemon) registerResumeControlRoutes(mux *http.ServeMux) {
	mux.HandleFunc(autonomyDefaultsRoute, d.handleControlAutonomyDefaults)
	mux.HandleFunc(autonomySessionsPrefix, d.handleControlAutonomySessionByID)
	mux.HandleFunc(resumeTasksCollectionRoute, d.handleControlResumeTasks)
	mux.HandleFunc(resumeTasksItemPrefix, d.handleControlResumeTaskAction)
}

func (d *Daemon) resumeStatePath() string {
	if d == nil {
		return ""
	}
	dir := strings.TrimSpace(d.cfg.StateDir)
	if dir == "" {
		return ""
	}
	return filepath.Join(dir, agent.AutonomyStateFileName)
}

func (d *Daemon) ensureResumeScheduler() (*agent.ResumeScheduler, error) {
	if d == nil {
		return nil, errors.New("nil daemon")
	}
	if existing, ok := resumeSchedulers.Load(d); ok {
		return existing.(*agent.ResumeScheduler), nil
	}
	d.agentMu.Lock()
	defer d.agentMu.Unlock()
	if existing, ok := resumeSchedulers.Load(d); ok {
		return existing.(*agent.ResumeScheduler), nil
	}
	if d.agentClosed {
		return nil, agent.ErrSchedulerClosed
	}
	sched, err := agent.NewResumeScheduler(agent.ResumeSchedulerConfig{
		StatePath:    d.resumeStatePath(),
		PollInterval: agent.DefaultResumePollInterval,
		OnDispatch:   d.onResumeTaskDispatched,
		OnComplete:   d.onResumeTaskCompleted,
		OnFail:       d.onResumeTaskFailed,
	})
	if err != nil {
		return nil, err
	}
	resumeSchedulers.Store(d, sched)
	return sched, nil
}

// ResumeScheduler returns the daemon-owned persistent auto-resume scheduler.
func (d *Daemon) ResumeScheduler() (*agent.ResumeScheduler, error) {
	return d.ensureResumeScheduler()
}

func (d *Daemon) closeResumeScheduler() {
	if d == nil {
		return
	}
	if val, ok := resumeSchedulers.LoadAndDelete(d); ok {
		_ = val.(*agent.ResumeScheduler).Close()
	}
}

func (d *Daemon) setResumeSchedulerForTest(cfg agent.ResumeSchedulerConfig) (*agent.ResumeScheduler, error) {
	if cfg.StatePath == "" {
		cfg.StatePath = d.resumeStatePath()
	}
	userDispatch := cfg.OnDispatch
	cfg.OnDispatch = func(ev agent.ResumeDispatchEvent) {
		d.onResumeTaskDispatched(ev)
		if userDispatch != nil {
			userDispatch(ev)
		}
	}
	userComplete := cfg.OnComplete
	cfg.OnComplete = func(task agent.ScheduledResumeTask) {
		d.onResumeTaskCompleted(task)
		if userComplete != nil {
			userComplete(task)
		}
	}
	userFail := cfg.OnFail
	cfg.OnFail = func(task agent.ScheduledResumeTask) {
		d.onResumeTaskFailed(task)
		if userFail != nil {
			userFail(task)
		}
	}
	sched, err := agent.NewResumeScheduler(cfg)
	if err != nil {
		return nil, err
	}
	d.agentMu.Lock()
	prev, hadPrev := resumeSchedulers.Swap(d, sched)
	d.agentMu.Unlock()
	if hadPrev {
		_ = prev.(*agent.ResumeScheduler).Close()
	}
	return sched, nil
}

func (d *Daemon) onResumeTaskDispatched(ev agent.ResumeDispatchEvent) {
	var summary string
	if ev.Task.FailoverFromEngine != "" {
		summary = fmt.Sprintf("[resume.dispatched trigger=%s task=%s from=%s to=%s attempt=%d/%d] %s",
			ev.Trigger, ev.Task.ID, ev.Task.FailoverFromEngine, ev.Task.Engine,
			ev.Task.AttemptCount, ev.Task.MaxAttempts, ev.Task.TaskGoal)
	} else {
		summary = fmt.Sprintf("[resume.dispatched trigger=%s task=%s engine=%s attempt=%d/%d] %s",
			ev.Trigger, ev.Task.ID, ev.Task.Engine,
			ev.Task.AttemptCount, ev.Task.MaxAttempts, ev.Task.TaskGoal)
	}
	d.publishResumeBrokerEvent(proto.AgentEvent{
		EventID:          fmt.Sprintf("resume-dispatch-%s-%d-%d", ev.Task.ID, ev.Task.AttemptCount, ev.DispatchedAtUnixMs),
		SessionID:        ev.Task.SessionID,
		NodeID:           ev.Task.NodeID,
		Seq:              0,
		Kind:             proto.EventTurnWorking,
		AgentKind:        engineToAgentKind(ev.Task.Engine),
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateThinking,
		SummaryRedacted:  summary,
		OccurredAtUnixMs: ev.DispatchedAtUnixMs,
	})
}

func (d *Daemon) onResumeTaskCompleted(task agent.ScheduledResumeTask) {
	ts := task.UpdatedAtUnixMs
	fileCount := 0
	testsPassed := false
	text := task.TaskGoal
	if task.CompletionSummary != nil {
		if task.CompletionSummary.CompletedAtUnixMs > 0 {
			ts = task.CompletionSummary.CompletedAtUnixMs
		}
		fileCount = len(task.CompletionSummary.ChangedFiles)
		testsPassed = task.CompletionSummary.TestsPassed
		if task.CompletionSummary.Summary != "" {
			text = task.CompletionSummary.Summary
		}
	}
	summary := fmt.Sprintf("[resume.completed task=%s engine=%s testsPassed=%t files=%d] %s",
		task.ID, task.Engine, testsPassed, fileCount, text)
	d.publishResumeBrokerEvent(proto.AgentEvent{
		EventID:          fmt.Sprintf("resume-complete-%s-%d", task.ID, ts),
		SessionID:        task.SessionID,
		NodeID:           task.NodeID,
		Seq:              0,
		Kind:             proto.EventTurnCompleted,
		AgentKind:        engineToAgentKind(task.Engine),
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateTurnDone,
		SummaryRedacted:  summary,
		OccurredAtUnixMs: ts,
	})
}

func (d *Daemon) onResumeTaskFailed(task agent.ScheduledResumeTask) {
	summary := fmt.Sprintf("[resume.failed task=%s engine=%s] %s", task.ID, task.Engine, task.LastError)
	d.publishResumeBrokerEvent(proto.AgentEvent{
		EventID:          fmt.Sprintf("resume-failed-%s-%d", task.ID, task.UpdatedAtUnixMs),
		SessionID:        task.SessionID,
		NodeID:           task.NodeID,
		Seq:              0,
		Kind:             proto.EventTurnFailed,
		AgentKind:        engineToAgentKind(task.Engine),
		Source:           proto.IntegrationAdapterL1,
		TurnState:        proto.TurnStateError,
		SummaryRedacted:  summary,
		OccurredAtUnixMs: task.UpdatedAtUnixMs,
	})
}

func (d *Daemon) publishResumeBrokerEvent(ev proto.AgentEvent) {
	if d == nil || ev.OccurredAtUnixMs <= 0 {
		return
	}
	d.agentMu.Lock()
	closed := d.agentClosed
	rt := d.agentRT
	d.agentMu.Unlock()
	if closed {
		return
	}
	if rt == nil {
		var err error
		rt, err = d.ensureAgentBroker()
		if err != nil || rt == nil {
			return
		}
	}
	_, _ = rt.broker.IngestEvent(ev)
}

func engineToAgentKind(engine string) proto.AgentKind {
	switch strings.ToLower(strings.TrimSpace(engine)) {
	case agent.EngineClaude:
		return proto.AgentKindClaude
	case agent.EngineCodex:
		return proto.AgentKindCodex
	case agent.EngineGemini:
		return proto.AgentKindGemini
	case agent.EngineAgy:
		return proto.AgentKindAgy
	case agent.EngineOpenCode:
		return proto.AgentKindOpenCode
	default:
		return proto.AgentKindOther
	}
}

func decodeResumeControlJSON(w http.ResponseWriter, r *http.Request, dst any, allowEmpty bool) error {
	if r.Body == nil {
		if allowEmpty {
			return nil
		}
		return errors.New("request body is required")
	}
	limited := http.MaxBytesReader(w, r.Body, maxResumeControlBodyBytes)
	defer limited.Close()
	dec := json.NewDecoder(limited)
	if err := dec.Decode(dst); err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			return errBodyTooLarge
		}
		if allowEmpty && errors.Is(err, io.EOF) {
			return nil
		}
		return fmt.Errorf("invalid json payload: %w", err)
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			return errBodyTooLarge
		}
		return errors.New("unexpected trailing data in json body")
	}
	return nil
}

func writeResumeDecodeError(w http.ResponseWriter, err error) {
	if errors.Is(err, errBodyTooLarge) {
		writeControlError(w, http.StatusRequestEntityTooLarge, err)
		return
	}
	writeControlError(w, http.StatusBadRequest, err)
}

func writeResumeSchedulerError(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, agent.ErrResumeTaskNotFound):
		writeControlError(w, http.StatusNotFound, err)
	case errors.Is(err, agent.ErrInvalidTaskTransition):
		writeControlError(w, http.StatusConflict, err)
	case errors.Is(err, agent.ErrQueueFull):
		writeControlError(w, http.StatusTooManyRequests, err)
	case errors.Is(err, agent.ErrSchedulerClosed):
		writeControlError(w, http.StatusServiceUnavailable, err)
	case errors.Is(err, agent.ErrInvalidAutonomyInput):
		writeControlError(w, http.StatusBadRequest, err)
	default:
		writeControlError(w, http.StatusInternalServerError, err)
	}
}

func decodeStrictPathSegment(rawEscaped, field string) (string, error) {
	if rawEscaped == "" || strings.Contains(rawEscaped, "/") {
		return "", fmt.Errorf("invalid %s", field)
	}
	upper := strings.ToUpper(rawEscaped)
	if strings.Contains(upper, "%2F") || strings.Contains(upper, "%5C") || strings.Contains(upper, "%00") {
		return "", fmt.Errorf("invalid %s: forbidden encoded path character", field)
	}
	decoded, err := url.PathUnescape(rawEscaped)
	if err != nil {
		return "", fmt.Errorf("invalid %s: malformed percent encoding", field)
	}
	if decoded == "" || len(decoded) > agent.MaxAutonomyIDBytes || decoded != strings.TrimSpace(decoded) ||
		decoded == "." || decoded == ".." || strings.Contains(decoded, "..") || strings.ContainsAny(decoded, "/\\") {
		return "", fmt.Errorf("invalid %s", field)
	}
	for _, r := range decoded {
		if r < 0x20 || r == 0x7F || (r >= 0x80 && r <= 0x9F) || r == 0x2028 || r == 0x2029 {
			return "", fmt.Errorf("invalid %s: control character rejected", field)
		}
	}
	return decoded, nil
}

// --- Handlers ---

func (d *Daemon) handleControlAutonomyDefaults(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		sched, err := d.ensureResumeScheduler()
		if err != nil {
			writeResumeSchedulerError(w, err)
			return
		}
		writeControlJSON(w, http.StatusOK, sched.GlobalDefaults())

	case http.MethodPut:
		var in agent.GlobalAutonomyDefaultsInput
		if err := decodeResumeControlJSON(w, r, &in, false); err != nil {
			writeResumeDecodeError(w, err)
			return
		}
		sched, err := d.ensureResumeScheduler()
		if err != nil {
			writeResumeSchedulerError(w, err)
			return
		}
		saved, err := sched.SetGlobalDefaultsInput(in)
		if err != nil {
			writeResumeSchedulerError(w, err)
			return
		}
		writeControlJSON(w, http.StatusOK, saved)

	default:
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
	}
}

func (d *Daemon) handleControlAutonomySessionByID(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet, http.MethodPut, http.MethodDelete:
	default:
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}

	escaped := strings.TrimPrefix(r.URL.EscapedPath(), autonomySessionsPrefix)
	sessionID, err := decodeStrictPathSegment(escaped, "sessionId")
	if err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}

	sched, err := d.ensureResumeScheduler()
	if err != nil {
		writeResumeSchedulerError(w, err)
		return
	}

	switch r.Method {
	case http.MethodGet:
		override, eff, err := sched.SessionPolicy(sessionID)
		if err != nil {
			writeResumeSchedulerError(w, err)
			return
		}
		writeControlJSON(w, http.StatusOK, autonomySessionPolicyResponse{
			Override:  override,
			Effective: eff,
		})

	case http.MethodPut:
		var pol agent.SessionAutonomyPolicy
		if err := decodeResumeControlJSON(w, r, &pol, false); err != nil {
			writeResumeDecodeError(w, err)
			return
		}
		if bodySID := strings.TrimSpace(pol.SessionID); bodySID != "" && bodySID != sessionID {
			writeControlError(w, http.StatusBadRequest, errors.New("body sessionId does not match path sessionId"))
			return
		}
		pol.SessionID = sessionID
		saved, eff, err := sched.SetSessionPolicy(pol)
		if err != nil {
			writeResumeSchedulerError(w, err)
			return
		}
		writeControlJSON(w, http.StatusOK, autonomySessionPolicyResponse{
			Override:  &saved,
			Effective: eff,
		})

	case http.MethodDelete:
		deleted, eff, err := sched.DeleteSessionPolicy(sessionID)
		if err != nil {
			writeResumeSchedulerError(w, err)
			return
		}
		writeControlJSON(w, http.StatusOK, autonomySessionDeleteResponse{
			Deleted:   deleted,
			Effective: eff,
		})
	}
}

func (d *Daemon) handleControlResumeTasks(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		q := r.URL.Query()
		filter := agent.ResumeTaskFilter{
			SessionID: strings.TrimSpace(q.Get("sessionId")),
		}
		if rawStatus := strings.TrimSpace(q.Get("status")); rawStatus != "" {
			st := agent.ResumeTaskStatus(strings.ToLower(rawStatus))
			if !st.Valid() {
				writeControlError(w, http.StatusBadRequest, fmt.Errorf("invalid status filter %q", rawStatus))
				return
			}
			filter.Status = st
		}
		if rawActive := strings.TrimSpace(q.Get("activeOnly")); rawActive != "" {
			switch strings.ToLower(rawActive) {
			case "true", "1":
				filter.ActiveOnly = true
			case "false", "0":
				filter.ActiveOnly = false
			default:
				writeControlError(w, http.StatusBadRequest, fmt.Errorf("invalid activeOnly flag %q", rawActive))
				return
			}
		}
		sched, err := d.ensureResumeScheduler()
		if err != nil {
			writeResumeSchedulerError(w, err)
			return
		}
		tasks := sched.ListTasks(filter)
		if tasks == nil {
			tasks = []agent.ScheduledResumeTask{}
		}
		writeControlJSON(w, http.StatusOK, resumeTasksListResponse{Tasks: tasks})

	case http.MethodPost:
		var req agent.QuotaExhaustedRequest
		if err := decodeResumeControlJSON(w, r, &req, false); err != nil {
			writeResumeDecodeError(w, err)
			return
		}
		sched, err := d.ensureResumeScheduler()
		if err != nil {
			writeResumeSchedulerError(w, err)
			return
		}
		task, ev, err := sched.RecordQuotaExhausted(req, req.HealthyEngines)
		if err != nil {
			writeResumeSchedulerError(w, err)
			return
		}
		code := http.StatusCreated
		if task.UpdatedAtUnixMs > task.CreatedAtUnixMs {
			code = http.StatusOK
		}
		writeControlJSON(w, code, resumeTaskActionResponse{
			Task:          task,
			Dispatched:    ev != nil,
			DispatchEvent: ev,
		})

	default:
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
	}
}

func (d *Daemon) handleControlResumeTaskAction(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	rest := strings.TrimPrefix(r.URL.EscapedPath(), resumeTasksItemPrefix)
	parts := strings.Split(rest, "/")
	if len(parts) != 2 {
		writeControlError(w, http.StatusNotFound, errors.New("unknown resume task endpoint"))
		return
	}
	taskID, err := decodeStrictPathSegment(parts[0], "taskId")
	if err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	action := parts[1]

	sched, err := d.ensureResumeScheduler()
	if err != nil {
		writeResumeSchedulerError(w, err)
		return
	}

	switch action {
	case "trigger":
		task, ev, err := sched.TriggerNow(taskID)
		if err != nil {
			writeResumeSchedulerError(w, err)
			return
		}
		writeControlJSON(w, http.StatusOK, resumeTaskActionResponse{
			Task:          task,
			Dispatched:    true,
			DispatchEvent: &ev,
		})

	case "switch-engine":
		var req resumeSwitchEngineRequest
		if err := decodeResumeControlJSON(w, r, &req, false); err != nil {
			writeResumeDecodeError(w, err)
			return
		}
		task, ev, err := sched.SwitchEngineNow(taskID, req.TargetEngine)
		if err != nil {
			writeResumeSchedulerError(w, err)
			return
		}
		writeControlJSON(w, http.StatusOK, resumeTaskActionResponse{
			Task:          task,
			Dispatched:    true,
			DispatchEvent: &ev,
		})

	case "cancel":
		task, err := sched.CancelTask(taskID)
		if err != nil {
			writeResumeSchedulerError(w, err)
			return
		}
		writeControlJSON(w, http.StatusOK, resumeTaskActionResponse{Task: task})

	case "complete":
		var summary agent.TaskCompletionSummary
		if err := decodeResumeControlJSON(w, r, &summary, true); err != nil {
			writeResumeDecodeError(w, err)
			return
		}
		task, err := sched.CompleteTask(taskID, summary)
		if err != nil {
			writeResumeSchedulerError(w, err)
			return
		}
		writeControlJSON(w, http.StatusOK, resumeTaskActionResponse{Task: task})

	default:
		writeControlError(w, http.StatusNotFound, fmt.Errorf("unknown resume task action %q", action))
	}
}
