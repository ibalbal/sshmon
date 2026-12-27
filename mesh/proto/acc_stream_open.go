package proto

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"path"
	"strconv"
	"strings"
)

// ACCPeerProtocolVersion is the ACC 2.0 peer stream control protocol version (§3.1, §3.3).
const ACCPeerProtocolVersion = "2.0"

type accStreamFieldSpec struct {
	required []string
	allowed  map[string]struct{}
}

func makeFieldSpec(req []string, opt []string) accStreamFieldSpec {
	allowed := make(map[string]struct{}, len(req)+len(opt))
	for _, k := range req {
		allowed[k] = struct{}{}
	}
	for _, k := range opt {
		allowed[k] = struct{}{}
	}
	return accStreamFieldSpec{required: req, allowed: allowed}
}

var (
	accHelloSpec  = makeFieldSpec([]string{"controlProtocol", "kind"}, nil)
	accPingSpec   = makeFieldSpec([]string{"controlProtocol", "kind"}, []string{"clientTime"})
	accAccessSpec = makeFieldSpec([]string{"controlProtocol", "kind"}, nil)
	accPTYCreate  = makeFieldSpec(
		[]string{"controlProtocol", "kind", "accessId", "hostOnlineSessionId", "attachMode", "clientInstanceId", "cols", "rows"},
		[]string{"remoteTerminalOptions", "command", "args", "cwd", "labels", "ringCapacityBytes", "resumable", "displayHintDeviceName"},
	)
	accPTYAttach = makeFieldSpec(
		[]string{"controlProtocol", "kind", "accessId", "hostOnlineSessionId", "attachMode", "clientInstanceId", "sessionId"},
		[]string{"cols", "rows", "resumable", "resumeOffset", "resumeBackendId", "controlLease", "ackedShellGeneration", "expectedShellGeneration", "displayHintDeviceName"},
	)
	accPTYObserve = makeFieldSpec(
		[]string{"controlProtocol", "kind", "accessId", "hostOnlineSessionId", "attachMode", "clientInstanceId", "sessionId"},
		[]string{"resumable", "resumeOffset", "resumeBackendId", "expectedShellGeneration", "displayHintDeviceName"},
	)
	accNonPTYBase = makeFieldSpec(
		[]string{"controlProtocol", "kind", "accessId", "hostOnlineSessionId"},
		[]string{"resumable", "resumeBackendId", "resumeOffset", "displayHintDeviceName"},
	)
	accSubnetSpec = makeFieldSpec(
		[]string{"controlProtocol", "kind", "accessId", "hostOnlineSessionId", "target"},
		[]string{"resumable", "resumeBackendId", "resumeOffset", "displayHintDeviceName"},
	)
	accLocalPortSpec = makeFieldSpec(
		[]string{"controlProtocol", "kind", "accessId", "hostOnlineSessionId", "remotePort"},
		[]string{"resumable", "resumeBackendId", "resumeOffset", "displayHintDeviceName"},
	)
	knownStreamOpenKeys = map[string]struct{}{
		"controlProtocol": {}, "name": {}, "kind": {}, "accessId": {}, "hostOnlineSessionId": {},
		"target": {}, "remotePort": {}, "cols": {}, "rows": {}, "term": {}, "remoteTerminalOptions": {},
		"sessionId": {}, "expectedShellGeneration": {}, "resumable": {}, "resumeBackendId": {},
		"resumeOffset": {}, "grantTicket": {}, "clientTime": {}, "cwd": {}, "command": {}, "args": {},
		"env": {}, "attachMode": {}, "controlLease": {}, "ackedShellGeneration": {},
		"clientInstanceId": {}, "deviceName": {}, "displayHintDeviceName": {}, "labels": {},
		"ringCapacityBytes": {},
	}
)

// DecodeACCStreamOpenRequest strictly decodes and validates an ACC 2.0 StreamOpenRequest from raw JSON (§2.5, §3.3).
// Unlike struct-only checks, it rejects forbidden, unknown, duplicate, or null fields even when zero-valued
// (e.g. create with "sessionId":"" or "resumeOffset":0, observe with "cols":0 or "labels":{}, or legacy "env":{}).
func DecodeACCStreamOpenRequest(data []byte) (StreamOpenRequest, error) {
	fields, err := parseStrictJSONObjectFields(data)
	if err != nil {
		return StreamOpenRequest{}, err
	}
	kindRaw, ok := fields["kind"]
	if !ok {
		return StreamOpenRequest{}, errors.New("ACC 2.0 StreamOpenRequest missing required field \"kind\"")
	}
	kindStr, err := unmarshalStrictJSONString(kindRaw, "kind")
	if err != nil {
		return StreamOpenRequest{}, err
	}
	var spec accStreamFieldSpec
	switch StreamKind(kindStr) {
	case StreamPeerHello:
		spec = accHelloSpec
	case StreamPingDiag:
		spec = accPingSpec
	case StreamAccessRequest:
		spec = accAccessSpec
	case StreamPeerPTY:
		modeRaw, hasMode := fields["attachMode"]
		if !hasMode {
			return StreamOpenRequest{}, errors.New("PEER_PTY missing required field \"attachMode\"")
		}
		modeStr, err := unmarshalStrictJSONString(modeRaw, "attachMode")
		if err != nil {
			return StreamOpenRequest{}, err
		}
		switch modeStr {
		case PTYAttachCreate:
			spec = accPTYCreate
		case PTYAttachAttach, PTYAttachTakeover:
			spec = accPTYAttach
		case PTYAttachObserve:
			spec = accPTYObserve
		default:
			return StreamOpenRequest{}, fmt.Errorf("invalid PEER_PTY attachMode %q", modeStr)
		}
	case StreamSubnetTCP:
		spec = accSubnetSpec
	case StreamLocalPort:
		spec = accLocalPortSpec
	case StreamPeerSFTP, StreamHostSSH, StreamPeerMetrics, StreamPeerPTYCtrl:
		spec = accNonPTYBase
	default:
		return StreamOpenRequest{}, fmt.Errorf("unsupported stream kind %q", kindStr)
	}

	for key, rawVal := range fields {
		if _, known := knownStreamOpenKeys[key]; !known {
			return StreamOpenRequest{}, fmt.Errorf("json: unknown field %q", key)
		}
		if _, ok := spec.allowed[key]; !ok {
			return StreamOpenRequest{}, fmt.Errorf("forbidden field %q for ACC 2.0 %s", key, kindStr)
		}
		if bytes.Equal(bytes.TrimSpace(rawVal), []byte("null")) {
			return StreamOpenRequest{}, fmt.Errorf("field %q must not be null in ACC 2.0 %s", key, kindStr)
		}
	}
	for _, reqKey := range spec.required {
		if _, ok := fields[reqKey]; !ok {
			return StreamOpenRequest{}, fmt.Errorf("missing required field %q for ACC 2.0 %s", reqKey, kindStr)
		}
	}

	var req StreamOpenRequest
	if err := decodeStrictPTYJSON(data, &req); err != nil {
		return StreamOpenRequest{}, err
	}
	if err := validateACCStreamPresentFields(fields, req); err != nil {
		return StreamOpenRequest{}, err
	}
	if err := ValidateACCStreamOpenRequest(req); err != nil {
		return StreamOpenRequest{}, err
	}
	return req, nil
}

func validateACCStreamPresentFields(fields map[string]json.RawMessage, req StreamOpenRequest) error {
	has := func(key string) bool {
		_, ok := fields[key]
		return ok
	}
	if has("displayHintDeviceName") && strings.TrimSpace(req.DisplayHintDeviceName) == "" {
		return errors.New("displayHintDeviceName must be non-empty when present")
	}
	if (has("resumeOffset") || has("resumeBackendId")) && !req.Resumable {
		return errors.New("resumeOffset and resumeBackendId require resumable=true")
	}
	if req.Kind != StreamPeerPTY {
		return nil
	}
	switch req.AttachMode {
	case PTYAttachCreate:
		if has("cwd") && !validNormalizedAbsCwd(req.Cwd) {
			return fmt.Errorf("cwd must be a normalized absolute path when present, got %q", req.Cwd)
		}
		if has("command") && strings.TrimSpace(req.Command) == "" {
			return errors.New("command must be non-empty when present")
		}
		if has("args") && strings.TrimSpace(req.Command) == "" {
			return errors.New("args requires non-empty command")
		}
		if has("ringCapacityBytes") && req.RingCapacityBytes <= 0 {
			return errors.New("ringCapacityBytes must be > 0 when present")
		}
	case PTYAttachAttach, PTYAttachTakeover:
		if has("cols") || has("rows") {
			if !has("cols") || !has("rows") || req.Cols < 2 || req.Rows < 1 {
				return fmt.Errorf("PEER_PTY %s explicit size requires both cols >= 2 and rows >= 1", req.AttachMode)
			}
		}
		if has("controlLease") && strings.TrimSpace(req.ControlLease) == "" {
			return errors.New("controlLease must be non-empty when present")
		}
		if has("ackedShellGeneration") && req.AckedShellGeneration == 0 {
			return errors.New("ackedShellGeneration must be > 0 when present")
		}
		if has("expectedShellGeneration") && req.ExpectedShellGeneration == 0 {
			return errors.New("expectedShellGeneration must be > 0 when present")
		}
	case PTYAttachObserve:
		if has("expectedShellGeneration") && req.ExpectedShellGeneration == 0 {
			return errors.New("expectedShellGeneration must be > 0 when present")
		}
	}
	return nil
}

// ValidateACCStreamOpenRequest enforces the ACC 2.0 StreamOpenRequest 4-mode matrix on an in-memory struct (§2.3, §2.5, §3.3).
// For wire JSON input, callers must use DecodeACCStreamOpenRequest to also catch zero-valued forbidden fields.
func ValidateACCStreamOpenRequest(req StreamOpenRequest) error {
	if req.GrantTicket != "" || len(req.Env) > 0 || req.Term != "" || req.DeviceName != "" || req.Name != "" {
		return errors.New("legacy grantTicket, env, term, deviceName, and name fields are forbidden in ACC 2.0")
	}
	if req.ControlProtocol != ACCPeerProtocolVersion {
		return fmt.Errorf("ACC 2.0 stream requires controlProtocol %q, got %q", ACCPeerProtocolVersion, req.ControlProtocol)
	}
	switch req.Kind {
	case StreamPeerHello:
		return validateACCTransportControlOpen(req, false)
	case StreamPingDiag:
		return validateACCTransportControlOpen(req, true)
	case StreamAccessRequest:
		return validateACCTransportControlOpen(req, false)
	case StreamPeerPTY:
		return validateACCPeerPTYOpen(req)
	case StreamPeerSFTP, StreamHostSSH, StreamSubnetTCP, StreamLocalPort, StreamPeerMetrics, StreamPeerPTYCtrl:
		return validateACCNonPTYBusinessOpen(req)
	default:
		return fmt.Errorf("unsupported stream kind %q", req.Kind)
	}
}

func validateACCTransportControlOpen(req StreamOpenRequest, allowClientTime bool) error {
	if !allowClientTime && req.ClientTime != 0 {
		return fmt.Errorf("%s must not set clientTime", req.Kind)
	}
	if req.AccessID != "" || req.HostOnlineSessionID != "" || req.Target != "" || req.RemotePort != 0 ||
		req.SessionID != "" || req.AttachMode != "" || req.Cols != 0 || req.Rows != 0 ||
		req.RemoteTerminalOptions != nil || req.Command != "" || len(req.Args) > 0 || req.Cwd != "" ||
		len(req.Labels) > 0 || req.RingCapacityBytes != 0 || req.ControlLease != "" ||
		req.AckedShellGeneration != 0 || req.ExpectedShellGeneration != 0 || req.Resumable ||
		req.ResumeBackendID != "" || req.ResumeOffset != 0 || req.ClientInstanceID != "" ||
		req.DisplayHintDeviceName != "" {
		return fmt.Errorf("%s must not carry business or PTY fields", req.Kind)
	}
	return nil
}

func validateACCPeerPTYOpen(req StreamOpenRequest) error {
	if !req.AccessID.Valid() {
		return fmt.Errorf("PEER_PTY requires valid accessId, got %q", req.AccessID)
	}
	if !req.HostOnlineSessionID.Valid() {
		return fmt.Errorf("PEER_PTY requires valid hostOnlineSessionId, got %q", req.HostOnlineSessionID)
	}
	if strings.TrimSpace(req.ClientInstanceID) == "" {
		return errors.New("PEER_PTY requires clientInstanceId")
	}
	if req.Target != "" || req.RemotePort != 0 || req.ClientTime != 0 {
		return errors.New("PEER_PTY must not set target, remotePort, or clientTime")
	}
	switch req.AttachMode {
	case PTYAttachCreate:
		if req.Cols < 2 || req.Rows < 1 {
			return fmt.Errorf("PEER_PTY create requires cols >= 2 and rows >= 1, got %dx%d", req.Cols, req.Rows)
		}
		if req.SessionID != "" || req.ResumeOffset != 0 || req.ResumeBackendID != "" ||
			req.ControlLease != "" || req.AckedShellGeneration != 0 || req.ExpectedShellGeneration != 0 {
			return errors.New("PEER_PTY create forbids sessionId, resumeOffset, resumeBackendId, controlLease, ackedShellGeneration, and expectedShellGeneration")
		}
		if req.RemoteTerminalOptions != nil {
			if err := req.RemoteTerminalOptions.Validate(); err != nil {
				return err
			}
		}
		return validateRemoteLaunchFields(req.Command, req.Args, req.Cwd, req.RingCapacityBytes)
	case PTYAttachAttach, PTYAttachTakeover:
		if strings.TrimSpace(req.SessionID) == "" {
			return fmt.Errorf("PEER_PTY %s requires sessionId", req.AttachMode)
		}
		if hasForbiddenLaunchFields(req) {
			return fmt.Errorf("PEER_PTY %s forbids remoteTerminalOptions, command, args, cwd, labels, and ringCapacityBytes", req.AttachMode)
		}
		if (req.Cols != 0 || req.Rows != 0) && (req.Cols < 2 || req.Rows < 1) {
			return fmt.Errorf("PEER_PTY %s optional size requires cols >= 2 and rows >= 1", req.AttachMode)
		}
		return validateResumeFields(req)
	case PTYAttachObserve:
		if strings.TrimSpace(req.SessionID) == "" {
			return errors.New("PEER_PTY observe requires sessionId")
		}
		if hasForbiddenLaunchFields(req) {
			return errors.New("PEER_PTY observe forbids remoteTerminalOptions, command, args, cwd, labels, and ringCapacityBytes")
		}
		if req.Cols != 0 || req.Rows != 0 || req.ControlLease != "" || req.AckedShellGeneration != 0 {
			return errors.New("PEER_PTY observe forbids cols, rows, controlLease, and ackedShellGeneration")
		}
		return validateResumeFields(req)
	default:
		return fmt.Errorf("invalid PEER_PTY attachMode %q", req.AttachMode)
	}
}

func validateACCNonPTYBusinessOpen(req StreamOpenRequest) error {
	if !req.AccessID.Valid() {
		return fmt.Errorf("%s requires valid accessId, got %q", req.Kind, req.AccessID)
	}
	if !req.HostOnlineSessionID.Valid() {
		return fmt.Errorf("%s requires valid hostOnlineSessionId, got %q", req.Kind, req.HostOnlineSessionID)
	}
	if hasForbiddenLaunchFields(req) || req.AttachMode != "" || req.Cols != 0 || req.Rows != 0 ||
		req.SessionID != "" || req.ControlLease != "" || req.AckedShellGeneration != 0 ||
		req.ExpectedShellGeneration != 0 || req.ClientInstanceID != "" || req.ClientTime != 0 {
		return fmt.Errorf("%s forbids PTY fields", req.Kind)
	}
	switch req.Kind {
	case StreamSubnetTCP:
		if req.RemotePort != 0 {
			return errors.New("SUBNET_TCP forbids remotePort")
		}
		if err := validateHostPortTarget(req.Target); err != nil {
			return err
		}
	case StreamLocalPort:
		if req.Target != "" {
			return errors.New("STREAM_LOCAL_PORT forbids target")
		}
		if req.RemotePort == 0 {
			return errors.New("STREAM_LOCAL_PORT requires remotePort > 0")
		}
	default:
		if req.Target != "" || req.RemotePort != 0 {
			return fmt.Errorf("%s forbids target and remotePort", req.Kind)
		}
	}
	return validateResumeFields(req)
}

func hasForbiddenLaunchFields(req StreamOpenRequest) bool {
	return req.RemoteTerminalOptions != nil || req.Command != "" || len(req.Args) > 0 ||
		req.Cwd != "" || len(req.Labels) > 0 || req.RingCapacityBytes != 0
}

func validateResumeFields(req StreamOpenRequest) error {
	if !req.Resumable && (req.ResumeBackendID != "" || req.ResumeOffset != 0) {
		return errors.New("resumeBackendId and resumeOffset require resumable=true")
	}
	if req.ResumeBackendID != "" && !req.ResumeBackendID.Valid() {
		return fmt.Errorf("invalid resumeBackendId %q", req.ResumeBackendID)
	}
	return nil
}

func validateRemoteLaunchFields(command string, args []string, cwd string, ringCap int) error {
	if ringCap < 0 {
		return errors.New("ringCapacityBytes must be >= 0")
	}
	if strings.ContainsRune(command, 0) {
		return errors.New("command must not contain NUL byte")
	}
	if len(args) > 0 && command == "" {
		return errors.New("args requires non-empty command")
	}
	for i, arg := range args {
		if strings.ContainsRune(arg, 0) {
			return fmt.Errorf("args[%d] must not contain NUL byte", i)
		}
	}
	if cwd != "" && !validNormalizedAbsCwd(cwd) {
		return fmt.Errorf("cwd must be a normalized absolute path without NUL bytes, got %q", cwd)
	}
	return nil
}

func validNormalizedAbsCwd(cwd string) bool {
	if strings.ContainsRune(cwd, 0) {
		return false
	}
	if strings.HasPrefix(cwd, "/") {
		return path.Clean(cwd) == cwd
	}
	if len(cwd) >= 3 && ((cwd[0] >= 'A' && cwd[0] <= 'Z') || (cwd[0] >= 'a' && cwd[0] <= 'z')) && cwd[1] == ':' && cwd[2] == '\\' {
		rest := cwd[3:]
		if rest == "" {
			return true
		}
		if strings.HasSuffix(rest, "\\") || strings.Contains(rest, "/") || strings.Contains(rest, "\\\\") {
			return false
		}
		for _, seg := range strings.Split(rest, "\\") {
			if seg == "" || seg == "." || seg == ".." {
				return false
			}
		}
		return true
	}
	return false
}

func validateHostPortTarget(target string) error {
	host, portStr, err := net.SplitHostPort(target)
	if err != nil || strings.TrimSpace(host) == "" {
		return fmt.Errorf("SUBNET_TCP requires host:port target, got %q", target)
	}
	p, err := strconv.Atoi(portStr)
	if err != nil || p < 1 || p > 65535 {
		return fmt.Errorf("SUBNET_TCP target port must be 1..65535, got %q", portStr)
	}
	return nil
}
