package proto

import "fmt"

const (
	StreamPeerHello     StreamKind = "PEER_HELLO"
	StreamAccessRequest StreamKind = "ACCESS_REQUEST"
)

// StreamOpenRequest is the length-prefixed / newline JSON header sent first on every QUIC stream.
type StreamOpenRequest struct {
	ControlProtocol         string                 `json:"controlProtocol,omitempty"`
	Name                    string                 `json:"name,omitempty"`
	Kind                    StreamKind             `json:"kind"`
	AccessID                AccessID               `json:"accessId,omitempty"`                // ACC 2.0 logical remote access ID
	HostOnlineSessionID     OnlineSessionID        `json:"hostOnlineSessionId,omitempty"`     // ACC 2.0 target host online session ID
	Target                  string                 `json:"target,omitempty"`                  // host:port for SUBNET_TCP
	RemotePort              uint16                 `json:"remotePort,omitempty"`              // loopback port for STREAM_LOCAL_PORT
	Cols                    uint16                 `json:"cols,omitempty"`                    // initial columns for PEER_PTY
	Rows                    uint16                 `json:"rows,omitempty"`                    // initial rows for PEER_PTY
	Term                    string                 `json:"term,omitempty"`                    // legacy; replaced by RemoteTerminalOptions in ACC 2.0
	RemoteTerminalOptions   *RemoteTerminalOptions `json:"remoteTerminalOptions,omitempty"`   // strict allowlist launch options for ACC 2.0 PEER_PTY create
	SessionID               string                 `json:"sessionId,omitempty"`               // required for PEER_PTY attach/observe/takeover; forbidden for ACC 2.0 create
	ExpectedShellGeneration uint64                 `json:"expectedShellGeneration,omitempty"` // optional single-session generation assertion
	Resumable               bool                   `json:"resumable,omitempty"`               // true when client requests framed ResumableStream layer
	ResumeBackendID         BackendID              `json:"resumeBackendId,omitempty"`         // resumable backend handle
	ResumeOffset            uint64                 `json:"resumeOffset,omitempty"`            // byte offset already received by client
	GrantTicket             string                 `json:"grantTicket,omitempty"`             // legacy; forbidden in ACC 2.0
	ClientTime              int64                  `json:"clientTime,omitempty"`              // unix nano for PING_DIAG
	Cwd                     string                 `json:"cwd,omitempty"`                     // optional working directory for PEER_PTY create
	Command                 string                 `json:"command,omitempty"`                 // optional executable to spawn for PEER_PTY create
	Args                    []string               `json:"args,omitempty"`                    // optional argv for Command
	Env                     map[string]string      `json:"env,omitempty"`                     // legacy; forbidden in ACC 2.0
	AttachMode              string                 `json:"attachMode,omitempty"`              // required for PEER_PTY: create | attach | observe | takeover
	ControlLease            string                 `json:"controlLease,omitempty"`            // host-issued opaque lease proving prior controller ownership on resume/reattach
	AckedShellGeneration    uint64                 `json:"ackedShellGeneration,omitempty"`    // client-confirmed writable generation carried across in-stream peer reattach
	ClientInstanceID        string                 `json:"clientInstanceId,omitempty"`        // required for PEER_PTY; stable across replacement legs
	DeviceName              string                 `json:"deviceName,omitempty"`              // legacy human-readable caller device label
	DisplayHintDeviceName   string                 `json:"displayHintDeviceName,omitempty"`   // non-authoritative display hint label in ACC 2.0
	Labels                  map[string]string      `json:"labels,omitempty"`                  // optional metadata labels (projectId, workspaceId, agentKind, ...)
	RingCapacityBytes       int                    `json:"ringCapacityBytes,omitempty"`       // optional replay ring buffer size (clamped server-side)
}

// StreamOpenErrorCode classifies protocol and peer ACC failures on QUIC stream open and ACCESS_REQUEST.
type StreamOpenErrorCode string

const (
	StreamOpenUpgradeRequired   StreamOpenErrorCode = "upgradeRequired"
	StreamOpenMaxSessions       StreamOpenErrorCode = "maxSessions"
	StreamOpenInvalidRequest    StreamOpenErrorCode = "invalidRequest"
	StreamOpenSessionNotFound   StreamOpenErrorCode = "sessionNotFound"
	StreamOpenSessionTerminated StreamOpenErrorCode = "sessionTerminated"

	// ACC Peer error codes (ACC-00-interface.md §3.5).
	StreamOpenOffline                  StreamOpenErrorCode = "offline"
	StreamOpenOnlineSessionClosed      StreamOpenErrorCode = "onlineSessionClosed"
	StreamOpenAuthorizationUnavailable StreamOpenErrorCode = "authorizationUnavailable"
	StreamOpenAuthorizationStale       StreamOpenErrorCode = "authorizationStale"
	StreamOpenAccessDenied             StreamOpenErrorCode = "accessDenied"
	StreamOpenAccessRevoked            StreamOpenErrorCode = "accessRevoked"
	StreamOpenGrantExpired             StreamOpenErrorCode = "grantExpired"
	StreamOpenResourceScopeMismatch    StreamOpenErrorCode = "resourceScopeMismatch"
	StreamOpenConfirmationExpired      StreamOpenErrorCode = "confirmationExpired"
	StreamOpenInteractionUnavailable   StreamOpenErrorCode = "interactionUnavailable"
	StreamOpenAccessLimitReached       StreamOpenErrorCode = "accessLimitReached"
	StreamOpenResumeUnavailable        StreamOpenErrorCode = "resumeUnavailable"
	StreamOpenPrivacyModeConflict      StreamOpenErrorCode = "privacyModeConflict"
)

// Valid reports whether c is a frozen peer stream open error code.
func (c StreamOpenErrorCode) Valid() bool {
	switch c {
	case StreamOpenUpgradeRequired, StreamOpenMaxSessions, StreamOpenInvalidRequest,
		StreamOpenSessionNotFound, StreamOpenSessionTerminated,
		StreamOpenOffline, StreamOpenOnlineSessionClosed, StreamOpenAuthorizationUnavailable,
		StreamOpenAuthorizationStale, StreamOpenAccessDenied, StreamOpenAccessRevoked,
		StreamOpenGrantExpired, StreamOpenResourceScopeMismatch, StreamOpenConfirmationExpired,
		StreamOpenInteractionUnavailable, StreamOpenAccessLimitReached, StreamOpenResumeUnavailable,
		StreamOpenPrivacyModeConflict:
		return true
	default:
		return false
	}
}

// UnmarshalJSON strictly decodes StreamOpenErrorCode, rejecting unknown or non-string values.
func (c *StreamOpenErrorCode) UnmarshalJSON(data []byte) error {
	s, err := unmarshalStrictJSONString(data, "streamOpenErrorCode")
	if err != nil {
		return err
	}
	v := StreamOpenErrorCode(s)
	if !v.Valid() {
		return fmt.Errorf("invalid streamOpenErrorCode %q", s)
	}
	*c = v
	return nil
}

type StreamOpenResponse struct {
	Upgrade         *Upgrade            `json:"upgrade,omitempty"`
	ShellGeneration uint64              `json:"shellGeneration,omitempty"`
	OK              bool                `json:"ok"`
	Error           string              `json:"error,omitempty"`
	ErrorCode       StreamOpenErrorCode `json:"errorCode,omitempty"`
	DenyReason      DenyReason          `json:"denyReason,omitempty"`
	DenyDetail
	RouteKind            RouteKind       `json:"routeKind,omitempty"`
	ServerTime           int64           `json:"serverTime,omitempty"`
	Resumable            bool            `json:"resumable,omitempty"`            // true when server accepted framed ResumableStream layer
	Resumed              bool            `json:"resumed,omitempty"`              // true when reattached to an existing live PTY/stream session
	BackendID            BackendID       `json:"backendId,omitempty"`            // host-assigned resumable backend handle
	HostOnlineSessionID  OnlineSessionID `json:"hostOnlineSessionId,omitempty"`  // host online session ID that served this stream
	BaseOffset           uint64          `json:"baseOffset,omitempty"`           // earliest offset available in session replay ring
	CurrentOffset        uint64          `json:"currentOffset,omitempty"`        // latest produced byte offset on remote session
	VisibleFromOffset    *uint64         `json:"visibleFromOffset,omitempty"`    // immutable single-session visibility floor (ACC §2.3, §2.4)
	ServerReadOffset     uint64          `json:"serverReadOffset,omitempty"`     // cumulative client->server bytes already committed on server
	AttachmentID         uint64          `json:"attachmentId,omitempty"`         // server-assigned attachment generation ID for PEER_PTY
	Role                 string          `json:"role,omitempty"`                 // controller | observer
	WriteMode            string          `json:"writeMode,omitempty"`            // exclusive | shared
	ControllerDeviceName string          `json:"controllerDeviceName,omitempty"` // current controller device name, if any
	ControlLease         string          `json:"controlLease,omitempty"`         // host-issued opaque lease when Role == controller; omitted for observer
	AccessScope          PTYAccessScope  `json:"accessScope,omitempty"`          // owner | guest; omitted when undetermined
	RingCapacityBytes    int             `json:"ringCapacityBytes,omitempty"`    // effective session replay ring capacity in bytes
}
