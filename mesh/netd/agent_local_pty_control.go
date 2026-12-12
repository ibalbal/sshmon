package netd

import (
	"errors"
	"net/http"
	"os"
	"strings"

	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

type agentCreateLocalPTYRequest struct {
	SessionID         string            `json:"sessionId,omitempty"`
	Cwd               string            `json:"cwd,omitempty"`
	Command           string            `json:"command,omitempty"`
	Args              []string          `json:"args,omitempty"`
	Env               map[string]string `json:"env,omitempty"`
	Term              string            `json:"term,omitempty"`
	Cols              uint16            `json:"cols,omitempty"`
	Rows              uint16            `json:"rows,omitempty"`
	WriteMode         string            `json:"writeMode,omitempty"`
	Labels            map[string]string `json:"labels,omitempty"`
	RingCapacityBytes int               `json:"ringCapacityBytes,omitempty"`
	InjectHookEnv     *bool             `json:"injectHookEnv,omitempty"`
}

type agentLocalPTYCreateResponse struct {
	Session *proto.ManagedPTYSessionInfo `json:"session"`
}

func (d *Daemon) localPTYCallerIdentity() ptyhost.Caller {
	var uid, nodeID, devName string
	d.stateMu.RLock()
	if d.session != nil {
		if d.session.User != nil {
			uid = strings.TrimSpace(d.session.User.ID)
		}
		devName = strings.TrimSpace(d.session.DeviceName)
	}
	if d.identity != nil {
		nodeID = strings.TrimSpace(d.identity.NodeID)
	}
	d.stateMu.RUnlock()
	if devName == "" {
		if name, err := os.Hostname(); err == nil && name != "" {
			devName = name
		} else {
			devName = "This Mac"
		}
	}
	return ptyhost.Caller{
		Local:          true,
		Pub:            d.SelfPublicKey(),
		UserID:         uid,
		NodeID:         nodeID,
		DeviceName:     devName,
		HostDeviceName: devName,
	}
}

func (d *Daemon) handleControlAgentLocalPTY(w http.ResponseWriter, r *http.Request) {
	if !d.agentHookAllowed() {
		writeControlError(w, http.StatusForbidden, errors.New("local host PTY is disabled in sandbox mode"))
		return
	}
	if d.ptyManager == nil {
		writeControlError(w, http.StatusServiceUnavailable, errors.New("pty manager unavailable"))
		return
	}
	var req agentCreateLocalPTYRequest
	if err := decodeAgentControlJSON(w, r, &req, true); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	cwd := strings.TrimSpace(req.Cwd)
	if cwd != "" {
		cwd = ExpandPath(cwd)
	}
	sid := strings.TrimSpace(req.SessionID)
	if sid == "" {
		sid = ptyhost.GenerateSessionID()
	} else {
		sid = ptyhost.SanitizeSessionID(sid)
		if sid == "" {
			writeControlError(w, http.StatusBadRequest, errors.New("invalid sessionId"))
			return
		}
	}

	var envCopy map[string]string
	if len(req.Env) > 0 {
		envCopy = make(map[string]string, len(req.Env)+4)
		for k, v := range req.Env {
			envCopy[k] = v
		}
	}
	wantHookEnv := req.InjectHookEnv != nil && *req.InjectHookEnv
	if wantHookEnv {
		rt, err := d.ensureAgentBroker()
		if err != nil {
			writeControlError(w, http.StatusServiceUnavailable, err)
			return
		}
		if envCopy == nil {
			envCopy = make(map[string]string, 4)
		}
		envCopy[envAirTTYHookToken] = rt.hookToken
		envCopy[envAirTTYSessionID] = sid
		envCopy[envAirTTYProtocolVersion] = proto.AgentProtocolVersion
		if ep := rt.endpoint(); ep != "" {
			envCopy[envAirTTYHookEndpoint] = ep
		} else {
			delete(envCopy, envAirTTYHookEndpoint)
		}
	}

	resp := d.ptyManager.HandleCtrlRequest(d.localPTYCallerIdentity(), proto.PTYCtrlRequest{
		Action:            proto.PTYCtrlCreateSession,
		SessionID:         sid,
		Cwd:               cwd,
		Command:           req.Command,
		Args:              req.Args,
		Env:               envCopy,
		Term:              req.Term,
		Cols:              req.Cols,
		Rows:              req.Rows,
		WriteMode:         req.WriteMode,
		Labels:            req.Labels,
		RingCapacityBytes: req.RingCapacityBytes,
	})
	if !resp.OK {
		code := http.StatusBadRequest
		if strings.Contains(resp.Error, "already exists") {
			code = http.StatusConflict
		}
		writeControlError(w, code, errors.New(resp.Error))
		return
	}
	writeControlJSON(w, http.StatusCreated, agentLocalPTYCreateResponse{Session: resp.Session})
}
