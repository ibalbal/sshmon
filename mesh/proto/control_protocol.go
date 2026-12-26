package proto

import (
	"errors"
	"net/http"
	"slices"
	"strings"
)

const (
	// The authenticated mesh stream is versioned independently of the local API.
	PeerControlProtocolVersion = "1.0"

	ControlProtocolVersion       = "2.0"
	ControlMinProtocolVersion    = "2.0"
	ControlProtocolHeader        = "AirTTY-Protocol"
	ControlInstanceHeader        = "AirTTY-Instance"
	ControlClientHeader          = "AirTTY-Client"
	ControlHelloPath             = "/v1/conn/hello"
	CapabilityCredentialSplit    = "conn.credentialSplit"
	CapabilityCredentialProvider = "conn.credentialProvider"
)

func ControlProtocolHandshake(clientKind, clientVersion string, capabilities ...string) ProtocolHandshake {
	return ProtocolHandshake{
		ProtocolVersion: ControlProtocolVersion, MinProtocolVersion: ControlMinProtocolVersion,
		ClientKind: strings.TrimSpace(clientKind), ClientVersion: strings.TrimSpace(clientVersion),
		Capabilities: append([]string(nil), capabilities...),
	}
}

func PeerControlProtocolHandshake(clientKind, clientVersion string, capabilities ...string) ProtocolHandshake {
	p := ControlProtocolHandshake(clientKind, clientVersion, capabilities...)
	p.ProtocolVersion, p.MinProtocolVersion = PeerControlProtocolVersion, PeerControlProtocolVersion
	return p
}

func SetControlRequestHeaders(header http.Header, clientKind, clientVersion string) {
	header.Set(ControlProtocolHeader, ControlProtocolVersion)
	kind := strings.TrimSpace(clientKind)
	version := strings.TrimSpace(clientVersion)
	if kind != "" && version != "" {
		header.Set(ControlClientHeader, kind+"/"+version)
	}
}

func ValidateControlHello(local ProtocolHandshake, hello ControlHello, instanceHeader string) (*Upgrade, error) {
	if EvaluateHandshake(local, hello.Protocol) == UpgradeRequired {
		return &Upgrade{
			Target:          "localNetd",
			RequiredVersion: local.MinProtocolVersion,
		}, nil
	}
	var missing []string
	for _, cap := range ControlCapabilities() {
		if !slices.Contains(hello.Protocol.Capabilities, cap) {
			missing = append(missing, cap)
		}
	}
	if len(missing) > 0 {
		return &Upgrade{
			Target:              "localNetd",
			RequiredVersion:     local.ProtocolVersion,
			MissingCapabilities: missing,
		}, nil
	}
	if instanceHeader == "" || instanceHeader != hello.InstanceID {
		return nil, errors.New("invalid control hello instance")
	}
	return nil, nil
}

func CompareProtocolVersions(a, b string) (int, error) {
	x, err := parseProtoVersion(a)
	if err != nil {
		return 0, err
	}
	y, err := parseProtoVersion(b)
	if err != nil {
		return 0, err
	}
	return compareProtoVersion(x, y), nil
}

type ControlHello struct {
	Protocol   ProtocolHandshake `json:"protocol"`
	InstanceID string            `json:"instanceId"`
}

type Upgrade struct {
	Target              string   `json:"target"`
	RequiredVersion     string   `json:"requiredVersion"`
	MissingCapabilities []string `json:"missingCapabilities,omitempty"`
}

func ControlCapabilities() []string {
	return append(PeerControlCapabilities(), CapabilityCredentialProvider)
}

func PeerControlCapabilities() []string {
	return []string{
		"pty.hosted", "pty.sessions", "pty.shellGeneration", "pty.inputDropped",
		"pty.replayFrom", "events.ptySession", "pty.replayUntil", "pty.outputGeneration",
		"pty.outputSize", "pty.resumeIntent", "pty.closeRequest", CapabilityCredentialSplit,
	}
}
