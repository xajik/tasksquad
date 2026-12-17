package ui

import "sync"

var (
	heldMu sync.Mutex
	held   *wakelock
)

// holdWakelock keeps the machine awake until ReleaseWakelock.
func holdWakelock() {
	heldMu.Lock()
	defer heldMu.Unlock()
	if held == nil {
		held = acquireWakelock()
	}
}

// ReleaseWakelock lets the machine sleep again. It is also needed before this
// process is replaced by a new version, which would leave the helper running.
func ReleaseWakelock() {
	heldMu.Lock()
	defer heldMu.Unlock()
	if held != nil {
		held.Release()
		held = nil
	}
}
