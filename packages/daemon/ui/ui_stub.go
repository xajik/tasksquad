//go:build !cgo || !darwin

package ui

// Run blocks the main OS thread. No system tray is shown on this platform
// (CGO disabled or non-Darwin OS). Agents continue running in goroutines.
// A wakelock is acquired to prevent idle sleep while pulling is active.
func Run(_ []AgentStatus, _ PullController, _ AuthController, _ AutostartController, _ ShutdownController, _ SkillsSyncer, _ ConveyorSyncer, _ UpdateController, _ string, _ string, _ string, _ int) {
	holdWakelock()
	defer ReleaseWakelock()
	select {}
}

// Quit has no tray to close here; the process ends with its signal or restart.
func Quit() {}
