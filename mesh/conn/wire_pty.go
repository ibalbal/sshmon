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
	PTYControlTypeShellReplaced      = proto.PTYControlShellReplaced
	PTYControlTypeInputDropped       = proto.PTYControlInputDropped
	PTYControlTypeReplayBoundary     = proto.PTYControlReplayBoundary
	PTYControlTypeOutputGeneration   = proto.PTYControlOutputGeneration
	PTYControlTypeOutputSize         = proto.PTYControlOutputSize
	PTYControlTypeAckShellGeneration = proto.PTYControlAckShellGeneration
	PTYControlTypeCloseDenied        = proto.PTYControlCloseDenied
)

type PTYControlState = proto.PTYControlState
type PTYAccessScope = proto.PTYAccessScope
type PTYReplayBoundaryControlMessage = proto.PTYReplayBoundaryPayload
type PTYOutputGenerationControlMessage = proto.PTYOutputGenerationPayload
type PTYOutputSizeControlMessage = proto.PTYOutputSizePayload
type PTYAckShellGenerationControlMessage = proto.PTYAckShellGenerationPayload
type PTYCloseRequestPayload = proto.PTYCloseRequestPayload
type PTYCloseDeniedControlMessage = proto.PTYCloseDeniedPayload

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
