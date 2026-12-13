package connsvc

import (
	"net/http"
	"slices"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/proto"
)

// ControlInstanceID is the SSE epoch, also available before authentication.
func (s *Service) ControlInstanceID() string { return s.events.epoch }

// ControlHello describes protocol support, independent of the caller's
// permissions, login state or availability of a particular local shell.
func (s *Service) ControlHello() proto.ControlHello {
	caps := proto.ControlCapabilities()
	if agent := s.hooks.AgentCapabilities; agent != nil {
		for _, name := range agent() {
			if !slices.Contains(caps, name) {
				caps = append(caps, name)
			}
		}
	}
	return proto.ControlHello{
		Protocol:   proto.ControlProtocolHandshake("netd", s.hooks.ClientVersion, caps...),
		InstanceID: s.ControlInstanceID(),
	}
}

func (s *Service) handleHello(w http.ResponseWriter, r *http.Request) {
	if _, ok := query(w, r); !ok || !requireNoBody(w, r) {
		return
	}
	writeJSON(w, http.StatusOK, s.ControlHello())
}

// ControlMiddleware runs after the host's token check. Both the embedded
// connection service and the daemon's other control routes use this boundary.
func (s *Service) ControlMiddleware(next http.Handler) http.Handler {
	local := proto.ControlProtocolHandshake("netd", s.hooks.ClientVersion)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.EscapedPath() {
		case openssh.InternalAskpassPath, openssh.InternalDialPath:
			next.ServeHTTP(w, r)
			return
		}
		w.Header().Set(proto.ControlInstanceHeader, s.ControlInstanceID())
		if err := checkControlProtocol(local, r.Header.Values(proto.ControlProtocolHeader)); err != nil {
			writeError(w, err)
			return
		}
		next.ServeHTTP(w, r)
	})
}

func checkControlProtocol(local proto.ProtocolHandshake, values []string) error {
	target, required := "app", local.MinProtocolVersion
	if len(values) != 0 {
		order, err := proto.CompareProtocolVersions(values[0], local.ProtocolVersion)
		if err != nil || len(values) != 1 {
			return conn.APIError{
				Code: conn.ErrCodeInvalidRequest, Stage: conn.StageChannel,
				Message: "expected one AirTTY-Protocol version", Reason: "malformedProtocolHeader",
			}
		}
		remote := proto.ProtocolHandshake{
			ProtocolVersion: values[0], MinProtocolVersion: local.MinProtocolVersion,
		}
		if proto.EvaluateHandshake(local, remote) != proto.UpgradeRequired {
			return nil
		}
		if order >= 0 {
			target, required = "localNetd", values[0]
		}
	}
	return conn.APIError{
		Code: conn.ErrCodeUpgradeRequired, Stage: conn.StageChannel,
		Message: "control protocol upgrade required",
		Upgrade: &proto.Upgrade{Target: target, RequiredVersion: required},
	}
}
