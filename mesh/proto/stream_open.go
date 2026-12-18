package proto

const StreamPeerHello StreamKind = "PEER_HELLO"

// StreamOpenRequest is the length-prefixed / newline JSON header sent first on every QUIC stream.
type StreamOpenRequest struct {
	ControlProtocol      string            `json:"controlProtocol,omitempty"`
	Name                 string            `json:"name,omitempty"`
	Kind                 StreamKind        `json:"kind"`
	Target               string            `json:"target,omitempty"`               // host:port for SUBNET_TCP
	RemotePort           uint16            `json:"remotePort,omitempty"`           // loopback port for STREAM_LOCAL_PORT
	Cols                 uint16            `json:"cols,omitempty"`                 // initial columns for PEER_PTY
	Rows                 uint16            `json:"rows,omitempty"`                 // initial rows for PEER_PTY
	Term                 string            `json:"term,omitempty"`                 // e.g. xterm-256color
	SessionID            string            `json:"sessionId,omitempty"`            // required for PEER_PTY; optional for other resumable streams
	Resumable            bool              `json:"resumable,omitempty"`            // true when client requests framed ResumableStream layer
	ResumeOffset         uint64            `json:"resumeOffset,omitempty"`         // byte offset already received by client
	GrantTicket          string            `json:"grantTicket,omitempty"`          // required if cross-account
	ClientTime           int64             `json:"clientTime,omitempty"`           // unix nano for PING_DIAG
	Cwd                  string            `json:"cwd,omitempty"`                  // optional working directory for PEER_PTY
	Command              string            `json:"command,omitempty"`              // optional executable to spawn for PEER_PTY
	Args                 []string          `json:"args,omitempty"`                 // optional argv for Command
	Env                  map[string]string `json:"env,omitempty"`                  // optional sanitized env overrides for PEER_PTY
	AttachMode           string            `json:"attachMode,omitempty"`           // required for PEER_PTY: create | attach | observe | takeover
	ControlLease         string            `json:"controlLease,omitempty"`         // host-issued opaque lease proving prior controller ownership on resume/reattach
	AckedShellGeneration uint64            `json:"ackedShellGeneration,omitempty"` // client-confirmed writable generation carried across in-stream peer reattach
	ClientInstanceID     string            `json:"clientInstanceId,omitempty"`     // required for PEER_PTY; stable across replacement legs
	DeviceName           string            `json:"deviceName,omitempty"`           // human-readable caller device label
	Labels               map[string]string `json:"labels,omitempty"`               // optional metadata labels (projectId, workspaceId, agentKind, ...)
	RingCapacityBytes    int               `json:"ringCapacityBytes,omitempty"`    // optional replay ring buffer size (clamped server-side)
}

// StreamOpenErrorCode classifies protocol failures separate from access denials.
type StreamOpenErrorCode string

const (
	StreamOpenUpgradeRequired   StreamOpenErrorCode = "upgradeRequired"
	StreamOpenMaxSessions       StreamOpenErrorCode = "maxSessions"
	StreamOpenInvalidRequest    StreamOpenErrorCode = "invalidRequest"
	StreamOpenSessionNotFound   StreamOpenErrorCode = "sessionNotFound"
	StreamOpenSessionTerminated StreamOpenErrorCode = "sessionTerminated"
)

type StreamOpenResponse struct {
	Upgrade         *Upgrade            `json:"upgrade,omitempty"`
	ShellGeneration uint64              `json:"shellGeneration,omitempty"`
	OK              bool                `json:"ok"`
	Error           string              `json:"error,omitempty"`
	ErrorCode       StreamOpenErrorCode `json:"errorCode,omitempty"`
	DenyReason      DenyReason          `json:"denyReason,omitempty"`
	DenyDetail
	RouteKind            RouteKind      `json:"routeKind,omitempty"`
	ServerTime           int64          `json:"serverTime,omitempty"`
	Resumable            bool           `json:"resumable,omitempty"`            // true when server accepted framed ResumableStream layer
	Resumed              bool           `json:"resumed,omitempty"`              // true when reattached to an existing live PTY/stream session
	BaseOffset           uint64         `json:"baseOffset,omitempty"`           // earliest offset available in session replay ring
	CurrentOffset        uint64         `json:"currentOffset,omitempty"`        // latest produced byte offset on remote session
	ServerReadOffset     uint64         `json:"serverReadOffset,omitempty"`     // cumulative client->server bytes already committed on server
	AttachmentID         uint64         `json:"attachmentId,omitempty"`         // server-assigned attachment generation ID for PEER_PTY
	Role                 string         `json:"role,omitempty"`                 // controller | observer
	WriteMode            string         `json:"writeMode,omitempty"`            // exclusive | shared
	ControllerDeviceName string         `json:"controllerDeviceName,omitempty"` // current controller device name, if any
	ControlLease         string         `json:"controlLease,omitempty"`         // host-issued opaque lease when Role == controller; omitted for observer
	AccessScope          PTYAccessScope `json:"accessScope,omitempty"`          // owner | guest; omitted when undetermined
	RingCapacityBytes    int            `json:"ringCapacityBytes,omitempty"`    // effective session replay ring capacity in bytes
}
