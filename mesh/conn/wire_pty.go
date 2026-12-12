package conn

import "sshmon/mesh/proto"

// PTYControlTypeError marks a terminal control frame on the App's PTY stream.
const PTYControlTypeError = "error"

// PTYErrorControlMessage carries the reason the PTY stream ended without a process exit.
type PTYErrorControlMessage struct {
	Type  string   `json:"type"`
	Error APIError `json:"error"`
}

const (
	PTYControlTypeShellReplaced = proto.PTYControlShellReplaced
	PTYControlTypeInputDropped  = proto.PTYControlInputDropped
)

type PTYSessionInfo = proto.PTYSessionInfo
type PTYSessionList struct {
	Sessions []PTYSessionInfo `json:"sessions"`
}
type PTYSessionRename struct {
	Name string `json:"name"`
}
type PTYSessionRemoved struct {
	PTYSessionID string `json:"ptySessionId"`
}
