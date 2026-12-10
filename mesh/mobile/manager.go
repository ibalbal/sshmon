package mobile

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"
)

type meshCallEnvelope struct {
	Action         string             `json:"action"`
	ServerURL      string             `json:"serverUrl,omitempty"`
	Username       string             `json:"username,omitempty"`
	Password       string             `json:"password,omitempty"`
	TOTPCode       string             `json:"totpCode,omitempty"`
	DeviceName     string             `json:"deviceName,omitempty"`
	MachineID      string             `json:"machineId,omitempty"`
	Bundle         *AuthSessionBundle `json:"bundle,omitempty"`
	PeerID         string             `json:"peerId,omitempty"`
	NodeID         string             `json:"nodeId,omitempty"`
	Code           string             `json:"code,omitempty"`
	TimeoutSeconds int                `json:"timeoutSeconds,omitempty"`
	PreferCached   bool               `json:"preferCached,omitempty"`
	MaxAgeMs       int64              `json:"maxAgeMs,omitempty"`
	Method         string             `json:"method,omitempty"`
	Path           string             `json:"path,omitempty"`
	Body           json.RawMessage    `json:"body,omitempty"`
	ID             string             `json:"id,omitempty"`
	ForwardID      string             `json:"forwardId,omitempty"`
	RemotePort     int                `json:"remotePort,omitempty"`
	LocalPort      int                `json:"localPort,omitempty"`
}

// MeshCall handles the Mesh control plane exposed to the app.
func (r *Runtime) MeshCall(reqJSON string) string {
	if r.closing.Load() {
		return jsonErrorString(errRuntimeClosed)
	}
	var req meshCallEnvelope
	if err := json.Unmarshal([]byte(reqJSON), &req); err != nil {
		return jsonErrorString(fmt.Errorf("解析请求失败: %w", err))
	}

	e := r.engine
	if req.Action == "meshControl" {
		return e.meshControlCall(req)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	switch req.Action {
	case "login", "register", "restoreSession", "refreshToken", "logout":
		return e.meshAccountCall(ctx, req)
	case "startMeshForward", "stopMeshForward", "listMeshForwards":
		return e.meshForwardCall(ctx, req)
	case "setDeviceMachineId":
		hash, detNodeID, err := e.SetDeviceMachineID(req.MachineID)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{
			"machineIdHash":       hash,
			"deterministicNodeId": detNodeID,
		})

	default:
		return e.meshNodeCall(ctx, req)
	}
}

func (e *MeshMobileEngine) meshAccountCall(ctx context.Context, req meshCallEnvelope) string {
	switch req.Action {
	case "login":
		b, err := e.LoginWithTOTP(ctx, req.ServerURL, req.Username, req.Password, req.TOTPCode, req.DeviceName)
		if err != nil {
			var apiErr *ServerAPIError
			if errors.As(err, &apiErr) && apiErr != nil && apiErr.TOTPRequired {
				msg := apiErr.Message
				if msg == "" {
					msg = err.Error()
				}
				raw, _ := json.Marshal(map[string]any{
					"ok":           false,
					"error":        msg,
					"totpRequired": true,
				})
				return string(raw)
			}
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{"bundle": b})

	case "register":
		b, err := e.RegisterWithTOTP(ctx, req.ServerURL, req.Username, req.Password, req.TOTPCode, req.DeviceName)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{"bundle": b})

	case "restoreSession":
		if req.Bundle == nil {
			return jsonErrorString(errors.New("missing session bundle"))
		}
		b, err := e.RestoreSession(ctx, *req.Bundle)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{"bundle": b})

	case "refreshToken":
		b, err := e.RefreshToken(ctx)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{"bundle": b})

	case "logout":
		st, err := e.Logout()
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{"status": st})

	default:
		return jsonErrorString(fmt.Errorf("未知操作 %q", req.Action))
	}
}

func (e *MeshMobileEngine) meshNodeCall(ctx context.Context, req meshCallEnvelope) string {
	switch req.Action {
	case "status":
		return jsonOKString(map[string]any{"status": e.Status()})

	case "refreshPeers":
		st, err := e.RefreshPeers(ctx)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{"status": st})

	case "pingPeer":
		peerID := firstNonEmpty(req.PeerID, req.NodeID)
		maxAge := time.Duration(req.MaxAgeMs) * time.Millisecond
		ps, err := e.PingPeerWithOptions(ctx, peerID, req.PreferCached, maxAge)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{"peerStatus": ps})

	case "redeemShare":
		g, err := e.RedeemShare(ctx, req.ServerURL, req.Code)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{"grant": g})

	case "hibernate":
		st := e.Hibernate()
		return jsonOKString(map[string]any{
			"hibernated": true,
			"status":     st,
		})

	case "wake", "wakeOnDemand":
		st, err := e.WakeOnDemand(ctx)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{
			"hibernated": false,
			"status":     st,
		})

	case "networkChanged":
		st := e.NotifyNetworkChanged(ctx)
		return jsonOKString(map[string]any{
			"hibernated": st.Hibernated,
			"status":     st,
		})

	default:
		return jsonErrorString(fmt.Errorf("未知操作 %q", req.Action))
	}
}

func (e *MeshMobileEngine) meshForwardCall(ctx context.Context, req meshCallEnvelope) string {
	switch req.Action {
	case "startMeshForward":
		peerID := firstNonEmpty(req.PeerID, req.NodeID)
		fwd, fwds, err := e.StartLocalForward(ctx, peerID, req.RemotePort, req.LocalPort)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{
			"forward":  fwd,
			"forwards": fwds,
		})

	case "stopMeshForward":
		fid := firstNonEmpty(req.ForwardID, req.ID)
		fwds, err := e.StopLocalForward(fid, req.LocalPort)
		if err != nil {
			return jsonErrorString(err)
		}
		return jsonOKString(map[string]any{
			"forwards": fwds,
		})

	case "listMeshForwards":
		peerID := firstNonEmpty(req.PeerID, req.NodeID)
		return jsonOKString(map[string]any{
			"forwards": e.ListLocalForwards(peerID),
		})

	default:
		return jsonErrorString(fmt.Errorf("未知操作 %q", req.Action))
	}
}

func (e *MeshMobileEngine) meshControlCall(req meshCallEnvelope) string {
	timeout := 20 * time.Second
	if req.TimeoutSeconds > 0 {
		timeout = meshControlTimeout(req.TimeoutSeconds)
	}
	cctx, ccancel := context.WithTimeout(context.Background(), timeout)
	defer ccancel()
	reqBodyBytes := bytes.TrimSpace(req.Body)
	if len(reqBodyBytes) > 0 && reqBodyBytes[0] == '"' {
		var unwrapped string
		if uerr := json.Unmarshal(reqBodyBytes, &unwrapped); uerr == nil {
			reqBodyBytes = []byte(unwrapped)
		}
	} else if bytes.Equal(reqBodyBytes, []byte("null")) {
		reqBodyBytes = nil
	}
	code, respBody, err := e.DispatchControlHTTP(cctx, req.Method, req.Path, reqBodyBytes)
	if err != nil {
		return jsonErrorString(err)
	}
	ok := code >= 200 && code < 300
	errMsg := ""
	totpRequired := false
	if !ok {
		var errEnv struct {
			Error        string `json:"error"`
			TOTPRequired bool   `json:"totpRequired"`
		}
		if json.Unmarshal(respBody, &errEnv) == nil {
			totpRequired = errEnv.TOTPRequired
			if errEnv.Error != "" {
				errMsg = errEnv.Error
			} else {
				errMsg = strings.TrimSpace(string(respBody))
			}
		} else {
			errMsg = strings.TrimSpace(string(respBody))
		}
	}
	var bodyVal any
	if len(bytes.TrimSpace(respBody)) > 0 && json.Valid(respBody) {
		bodyVal = json.RawMessage(respBody)
	} else {
		bodyVal = string(respBody)
	}
	outEnv := map[string]any{
		"ok":         ok,
		"statusCode": code,
		"body":       bodyVal,
		"error":      errMsg,
	}
	if totpRequired {
		outEnv["totpRequired"] = true
	}
	raw, _ := json.Marshal(outEnv)
	return string(raw)
}

func meshControlTimeout(seconds int) time.Duration {
	if seconds < 5 {
		return 15 * time.Second
	}
	return time.Duration(min(seconds, 300)) * time.Second
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if t := strings.TrimSpace(v); t != "" {
			return t
		}
	}
	return ""
}

func jsonErrorString(err error) string {
	msg := "unknown error"
	if err != nil && err.Error() != "" {
		msg = err.Error()
	}
	raw, _ := json.Marshal(map[string]any{
		"ok":    false,
		"error": msg,
	})
	return string(raw)
}

func jsonOKString(payload map[string]any) string {
	if payload == nil {
		payload = map[string]any{}
	}
	payload["ok"] = true
	raw, _ := json.Marshal(payload)
	return string(raw)
}
