package proto

// RestartReasonBinaryReplaced: the netd executable on disk is not the one running.
const RestartReasonBinaryReplaced = "binaryReplaced"

// PendingRestart reports a netd restart waiting for its LiveSessions PTY
// sessions to end (P2-11 patch F.2).
type PendingRestart struct {
	Reason       string `json:"reason"`
	LiveSessions int    `json:"liveSessions"`
}
