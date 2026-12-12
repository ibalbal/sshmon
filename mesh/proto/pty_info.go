package proto

import "time"

type PTYAttachedDevice struct {
	DeviceName   string `json:"deviceName"`
	IsController bool   `json:"isController"`
}

type PTYSessionInfo struct {
	ShellGeneration uint64              `json:"shellGeneration"`
	PTYSessionID    string              `json:"ptySessionId"`
	Name            string              `json:"name"`          // 会话名：主标识，见下文「命名」
	NameIsDefault   bool                `json:"nameIsDefault"` // true 表示仍是自动生成的名字
	Opener          PTYSessionOpener    `json:"opener"`        // 谁开的（次要信息）
	Route           RouteInfo           `json:"route"`         // local / direct / jump / …，含 engine
	ServerID        string              `json:"serverId,omitempty"`
	Labels          map[string]string   `json:"labels,omitempty"`
	Attachments     []PTYAttachedDevice `json:"attachments"` // 当前连着的设备（设备名、是否控制方）
	Cols            uint16              `json:"cols"`
	Rows            uint16              `json:"rows"`
	BaseOffset      uint64              `json:"baseOffset"`
	CurrentOffset   uint64              `json:"currentOffset"`
	Exited          bool                `json:"exited"`
	ExitCode        *int                `json:"exitCode,omitempty"`
	CreatedAt       time.Time           `json:"createdAt"`
	LastActivityAt  time.Time           `json:"lastActivityAt"` // 最后一次输出或输入
	DetachedAt      *time.Time          `json:"detachedAt,omitempty"`
}
type PTYSessionOpener struct {
	Kind           string     `json:"kind"`                     // thisDevice | ownDevice | share
	DeviceName     string     `json:"deviceName"`               // 发起设备名，例如「Y 的 iPhone」
	ShareID        string     `json:"shareId,omitempty"`        // kind=share 时：通过哪份共享
	ShareLabel     string     `json:"shareLabel,omitempty"`     // 共享的显示名（主人创建共享时填写的）
	ShareExpiresAt *time.Time `json:"shareExpiresAt,omitempty"` // 共享到期时间；永久共享为空
}

// Actions on PEER_PTY_CTRL.
const (
	PTYCtrlListInfo         = "list_info"
	PTYCtrlRenameSession    = "rename_session"
	PTYCtrlListSessions     = "list_sessions"
	PTYCtrlInspectSession   = "inspect_session"
	PTYCtrlCreateSession    = "create_session"
	PTYCtrlTerminateSession = "terminate_session"
)

const (
	PTYControlShellReplaced = "shellReplaced"
	PTYControlInputDropped  = "inputDropped"
)
