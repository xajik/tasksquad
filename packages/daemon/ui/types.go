package ui

import (
	"time"

	"github.com/tasksquad/daemon/update"
)

// AgentStatus is the interface main passes to expose per-agent state.
type AgentStatus interface {
	// Name returns the agent's display name from config.
	Name() string
	// GetMode returns the current mode string: "idle" | "running" | "waiting_input".
	GetMode() string
	// LastPullTime returns the time of the last successful heartbeat, or zero time if none yet.
	LastPullTime() time.Time
	// LastLogPath returns the path to the current per-task run log file, or "" if none.
	LastLogPath() string
	// TmuxSession returns the active tmux session name, or "" if not running in tmux.
	TmuxSession() string
	// GetTaskID returns the current task ID being executed, or "" if idle.
	GetTaskID() string
	// AgentID returns the server-assigned agent ID from config.
	AgentID() string
	// WorkDir returns the agent's configured working directory.
	WorkDir() string
	// Command returns the CLI command used to run the agent.
	Command() string
	// Provider returns the detected or configured hook provider name.
	Provider() string
	// CloseSteps returns the pending and executed steps of the active close sequence.
	CloseSteps() (pending []string, executed []string)
}

// PullController lets the UI pause and resume all agents' heartbeat polling.
type PullController interface {
	Pause()
	Resume()
	IsPaused() bool
}

// AuthController lets the UI display auth status and trigger logout.
type AuthController interface {
	// Email returns the currently logged-in user's email, or "" if not logged in.
	Email() string
	// Logout removes stored credentials and exits so the user can re-login.
	Logout() error
}

// SkillsSyncer allows triggering an immediate skills sync from the UI.
type SkillsSyncer interface {
	ForceSync()
}

// ConveyorSyncer allows triggering an immediate task-poll from the UI.
type ConveyorSyncer interface {
	ForcePoll()
}

// UpdateController checks for and installs new releases. It is nil when this
// build can't be updated (development builds and sandboxes).
type UpdateController interface {
	Status() update.Status
	// Check and Install return immediately; Status shows their progress.
	Check()
	Install()
}

// ShutdownController lets the UI close any active portal sessions cleanly
// before the process exits. Without this, quitting kills the daemon process
// out from under a running portal: its tmux session is orphaned (no defer
// runs to kill it) and the browser's live-terminal relay connection is
// abandoned mid-stream with nothing to reconnect it.
type ShutdownController interface {
	// CloseActivePortals asks every agent with a running portal to close it
	// and blocks until they do, or timeout elapses per agent.
	CloseActivePortals(timeout time.Duration)
}

// AutostartController manages OS-boot registration for the daemon.
type AutostartController interface {
	// IsEnabled returns true if the daemon is registered to start on OS boot.
	IsEnabled() bool
	// Enable registers the daemon to start on OS boot.
	Enable() error
	// Disable removes the daemon's OS-boot registration.
	Disable() error
}
