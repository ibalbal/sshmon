package conn

// PTYControlTypeError marks a terminal control frame on the App's PTY stream.
const PTYControlTypeError = "error"

// PTYErrorControlMessage carries the reason the PTY stream ended without a process exit.
type PTYErrorControlMessage struct {
	Type  string   `json:"type"`
	Error APIError `json:"error"`
}
