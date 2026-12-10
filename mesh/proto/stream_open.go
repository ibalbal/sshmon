package proto

// StreamOpenRequest is the length-prefixed / newline JSON header sent first on every QUIC stream.
type StreamOpenRequest struct {
	Kind              StreamKind        `json:"kind"`
	Target            string            `json:"target,omitempty"`            // host:port for SUBNET_TCP
	RemotePort        uint16            `json:"remotePort,omitempty"`        // loopback port for STREAM_LOCAL_PORT
	Cols              uint16            `json:"cols,omitempty"`              // initial columns for PEER_PTY
	Rows              uint16            `json:"rows,omitempty"`              // initial rows for PEER_PTY
	Term              string            `json:"term,omitempty"`              // e.g. xterm-256color
	SessionID         string            `json:"sessionId,omitempty"`         // optional persistent resumable PTY/stream session ID
	Resumable         bool              `json:"resumable,omitempty"`         // true when client requests framed ResumableStream layer
	ResumeOffset      uint64            `json:"resumeOffset,omitempty"`      // byte offset already received by client
	GrantTicket       string            `json:"grantTicket,omitempty"`       // required if cross-account
	ClientTime        int64             `json:"clientTime,omitempty"`        // unix nano for PING_DIAG
	Cwd               string            `json:"cwd,omitempty"`               // optional working directory for PEER_PTY
	Command           string            `json:"command,omitempty"`           // optional executable to spawn for PEER_PTY
	Args              []string          `json:"args,omitempty"`              // optional argv for Command
	Env               map[string]string `json:"env,omitempty"`               // optional sanitized env overrides for PEER_PTY
	AttachMode        string            `json:"attachMode,omitempty"`        // create | attach | observe | takeover
	ClientInstanceID  string            `json:"clientInstanceId,omitempty"`  // unique per-client-instance ID for hot-migration leg replacement
	DeviceName        string            `json:"deviceName,omitempty"`        // human-readable caller device label
	Labels            map[string]string `json:"labels,omitempty"`            // optional metadata labels (projectId, workspaceId, agentKind, ...)
	RingCapacityBytes int               `json:"ringCapacityBytes,omitempty"` // optional replay ring buffer size (clamped server-side)
}

type StreamOpenResponse struct {
	OK         bool       `json:"ok"`
	Error      string     `json:"error,omitempty"`
	DenyReason DenyReason `json:"denyReason,omitempty"`
	DenyDetail
	LinkType             LinkType `json:"linkType,omitempty"`
	ServerTime           int64    `json:"serverTime,omitempty"`
	Resumable            bool     `json:"resumable,omitempty"`            // true when server accepted framed ResumableStream layer
	Resumed              bool     `json:"resumed,omitempty"`              // true when reattached to an existing live PTY/stream session
	BaseOffset           uint64   `json:"baseOffset,omitempty"`           // earliest offset available in session replay ring
	CurrentOffset        uint64   `json:"currentOffset,omitempty"`        // latest produced byte offset on remote session
	ServerReadOffset     uint64   `json:"serverReadOffset,omitempty"`     // cumulative client->server bytes already committed on server
	AttachmentID         uint64   `json:"attachmentId,omitempty"`         // server-assigned attachment generation ID for PEER_PTY
	Role                 string   `json:"role,omitempty"`                 // controller | observer
	WriteMode            string   `json:"writeMode,omitempty"`            // exclusive | shared
	ControllerDeviceName string   `json:"controllerDeviceName,omitempty"` // current controller device name, if any
	RingCapacityBytes    int      `json:"ringCapacityBytes,omitempty"`    // effective session replay ring capacity in bytes
}
