package proto

// RestartReasonBinaryReplaced: the netd executable on disk is not the one running.
const RestartReasonBinaryReplaced = "binaryReplaced"

// PendingRestart reports a netd restart waiting for its LiveSessions PTY
// sessions to end (P2-11 patch F.2). Sessions are their IDs, sorted: a
// confirmed restart (POST /v1/restart, patch F.3) names exactly these.
type PendingRestart struct {
	Reason       string   `json:"reason"`
	LiveSessions int      `json:"liveSessions"`
	Sessions     []string `json:"sessions"`
}
