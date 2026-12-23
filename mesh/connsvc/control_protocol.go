package connsvc

import (
	"crypto/rand"
	"net/http"
	"slices"
	"strings"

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
	if err := s.declareClient(r); err != nil {
		writeError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, s.ControlHello())
}

// A hello binds the caller's instance, not its provider registration, to
// one reuse domain for the life of this service epoch.
func (s *Service) declareClient(r *http.Request) error {
	client := strings.TrimSpace(r.Header.Get(proto.ControlClientHeader))
	instance := strings.TrimSpace(r.Header.Get(proto.ControlInstanceHeader))
	if len(r.Header.Values(proto.ControlClientHeader)) != 1 || strings.Contains(client, ",") ||
		len(r.Header.Values(proto.ControlInstanceHeader)) > 1 || strings.Contains(instance, ",") {
		return invalidRequest("ambiguous client identity")
	}
	kind, _, _ := strings.Cut(client, "/")
	switch kind {
	case "macos", "ios", "app":
		kind = "app"
	case "cli":
	default:
		return invalidRequest("invalid client kind")
	}
	if instance == "" {
		return nil
	}
	registry := &s.businesses
	registry.mu.Lock()
	defer registry.mu.Unlock()
	if registry.clients == nil {
		registry.clients = make(map[string]string)
	}
	if prior := registry.clients[instance]; prior != "" && prior != kind {
		return invalidRequest("client instance kind changed")
	}
	registry.clients[instance] = kind
	return nil
}

func (s *Service) reuseDomain(instance string) string {
	if instance == "" {
		return "cli:" + rand.Text()
	}
	registry := &s.businesses
	registry.mu.Lock()
	kind := registry.clients[instance]
	registry.mu.Unlock()
	switch kind {
	case "cli":
		return "cli:" + instance
	case "app":
		return "app"
	default:
		return ""
	}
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
		if r.URL.EscapedPath() != proto.ControlHelloPath {
			instance := strings.TrimSpace(r.Header.Get(proto.ControlInstanceHeader))
			if len(r.Header.Values(proto.ControlInstanceHeader)) > 1 {
				writeError(w, invalidRequest("ambiguous client instance"))
				return
			}
			if instance != "" && s.reuseDomain(instance) == "" {
				// The handler has not run: the client may hello again and replay.
				writeError(w, conn.APIError{Code: conn.ErrCodeHelloRequired, Stage: conn.StageChannel, Message: "unknown client instance; send hello first"})
				return
			}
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
