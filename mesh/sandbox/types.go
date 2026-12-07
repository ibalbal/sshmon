// Package sandbox provides opt-in hardened workspace isolation planning,
// devcontainer.json auditing, and backend capability descriptors.
//
// N10 HARD INVARIANT: This package performs zero OS network or proxy mutation
// and never runs privileged container arguments.
package sandbox

import "errors"

const (
	MinCPUs          = 1
	MaxCPUs          = 64
	DefaultCPUs      = 2
	MinMemoryMiB     = 256
	MaxMemoryMiB     = 131072
	DefaultMemoryMiB = 4096
	MinPIDsLimit     = 32
	MaxPIDsLimit     = 4096
	DefaultPIDsLimit = 256

	MaxWorkspacePathBytes = 4096
	MaxImageRefBytes      = 256
	MaxDevcontainerBytes  = 256 * 1024
	DefaultMountTarget    = "/workspace"
)

var (
	ErrUnsupportedBackend  = errors.New("unsupported sandbox backend")
	ErrUnsafeWorkspacePath = errors.New("unsafe workspace path")
	ErrSymlinkForbidden    = errors.New("symlink is forbidden for sandbox config")
	ErrInvalidImage        = errors.New("invalid container image reference")
	ErrInvalidDevcontainer = errors.New("invalid devcontainer configuration")
	ErrDevcontainerTooBig  = errors.New("devcontainer configuration exceeds 256 KiB limit")
	ErrInvalidResource     = errors.New("sandbox resource setting out of allowed bounds")
	ErrInvalidNetworkMode  = errors.New("invalid sandbox network mode (allowed: none, bridge)")
)

// BackendKind identifies an opt-in sandbox isolation backend.
type BackendKind string

const (
	BackendDocker       BackendKind = "docker"
	BackendDevcontainer BackendKind = "devcontainer"
	BackendAppleVZ      BackendKind = "apple_vz"
)

// Valid reports whether k is a supported BackendKind.
func (k BackendKind) Valid() bool {
	switch k {
	case BackendDocker, BackendDevcontainer, BackendAppleVZ:
		return true
	default:
		return false
	}
}

// FindingSeverity classifies a sandbox planner guardrail finding.
type FindingSeverity string

const (
	SeverityInfo  FindingSeverity = "info"
	SeverityWarn  FindingSeverity = "warn"
	SeverityBlock FindingSeverity = "block"
)

// BackendStatus describes host availability of a sandbox backend.
type BackendStatus struct {
	Kind        BackendKind `json:"kind"`
	DisplayName string      `json:"displayName"`
	Available   bool        `json:"available"`
	BinaryPath  string      `json:"binaryPath"`
	Version     string      `json:"version"`
	Reason      string      `json:"reason"`
}

// PlanRequest carries caller-requested parameters for generating a hardened sandbox plan.
type PlanRequest struct {
	Backend       BackendKind `json:"backend"`
	WorkspacePath string      `json:"workspacePath"`
	Image         string      `json:"image"`
	CPUs          int         `json:"cpus"`
	MemoryMiB     int         `json:"memoryMiB"`
	PIDsLimit     int         `json:"pidsLimit"`
	ReadOnlyRoot  bool        `json:"readOnlyRoot"`
	NetworkMode   string      `json:"networkMode"`
}

// GuardrailFinding records a single info/warn/block audit finding from sandbox planning.
type GuardrailFinding struct {
	Severity FindingSeverity `json:"severity"`
	Code     string          `json:"code"`
	Message  string          `json:"message"`
}

// DevcontainerSummary exposes sanitized metadata extracted from devcontainer.json.
// Security invariant: EnvKeys contains key names ONLY — environment variable values
// are NEVER persisted, returned, or logged.
type DevcontainerSummary struct {
	Name            string   `json:"name"`
	Image           string   `json:"image"`
	WorkspaceFolder string   `json:"workspaceFolder"`
	RemoteUser      string   `json:"remoteUser"`
	ForwardPorts    []int    `json:"forwardPorts"`
	EnvKeys         []string `json:"envKeys"`
}

// PlanReport summarizes the result of evaluating a PlanRequest against hardened guardrails.
type PlanReport struct {
	Backend        BackendKind          `json:"backend"`
	Allowed        bool                 `json:"allowed"`
	Image          string               `json:"image"`
	WorkspacePath  string               `json:"workspacePath"`
	WorkspaceMount string               `json:"workspaceMount"`
	HardenedArgs   []string             `json:"hardenedArgs"`
	Devcontainer   *DevcontainerSummary `json:"devcontainer,omitempty"`
	Findings       []GuardrailFinding   `json:"findings"`
}

// InstanceInfo describes a sandbox instance tagged with `airtty.sandbox=true`.
type InstanceInfo struct {
	ID              string      `json:"id"`
	Backend         BackendKind `json:"backend"`
	Name            string      `json:"name"`
	Image           string      `json:"image"`
	WorkspacePath   string      `json:"workspacePath"`
	Status          string      `json:"status"`
	CreatedAtUnixMs int64       `json:"createdAtUnixMs"`
}
