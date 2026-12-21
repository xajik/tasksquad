package update

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"

	"github.com/tasksquad/daemon/logger"
)

// The guard rolls back a self-update that can't run. After the manager
// replaces a plain binary it keeps the previous one beside it and records the
// update here. Every daemon start counts against the record until the first
// heartbeat reaches the server (ConfirmGuard). A version that starts more than
// maxUnconfirmedStarts times without getting there (it crashes, and the
// service manager keeps restarting it) is replaced by the previous binary, and
// that version is not offered again.

const (
	guardFile            = "update-guard.json"
	maxUnconfirmedStarts = 3
)

type guardRecord struct {
	Version    string `json:"version"`  // the version the update installed
	Previous   string `json:"previous"` // the version it replaced
	Backup     string `json:"backup"`   // the previous executable, kept until confirmed
	Target     string `json:"target"`   // where both live
	Starts     int    `json:"starts"`
	RolledBack bool   `json:"rolled_back,omitempty"` // Version failed; it is skipped from now on
}

func readGuard(dir string) (guardRecord, bool) {
	var rec guardRecord
	data, err := os.ReadFile(filepath.Join(dir, guardFile))
	if err != nil || json.Unmarshal(data, &rec) != nil || rec.Version == "" {
		return rec, false
	}
	return rec, true
}

func writeGuard(dir string, rec guardRecord) error {
	data, err := json.Marshal(rec)
	if err != nil {
		return err
	}
	tmp := filepath.Join(dir, guardFile+".tmp")
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, filepath.Join(dir, guardFile))
}

func removeGuard(dir string) { os.Remove(filepath.Join(dir, guardFile)) }

// CheckGuard runs at daemon start. When the running version is an unconfirmed
// update that has already failed to reach the server too often, it puts the
// previous binary back and replaces this process with it; it returns only when
// there is nothing to do or the rollback failed.
func CheckGuard(dir, running string) {
	rollBack(dir, running, replaceProcess)
}

func rollBack(dir, running string, exec func(executable string, args, env []string) error) {
	rec, ok := readGuard(dir)
	if !ok || rec.RolledBack {
		return
	}
	running = trimV(running)
	if rec.Version != running {
		// Replaced by hand or by another updater: nothing of ours to watch.
		os.Remove(rec.Backup)
		removeGuard(dir)
		return
	}
	rec.Starts++
	if rec.Starts <= maxUnconfirmedStarts {
		if err := writeGuard(dir, rec); err != nil {
			logger.Warn(fmt.Sprintf("[update] could not record this start of %s: %v", rec.Version, err))
		}
		return
	}
	logger.Error(fmt.Sprintf("[update] tsq %s started %d times without reaching the server; going back to %s",
		rec.Version, rec.Starts-1, rec.Previous))
	if err := os.Rename(rec.Backup, rec.Target); err != nil {
		logger.Error(fmt.Sprintf("[update] could not restore %s: %v", rec.Previous, err))
		removeGuard(dir)
		return
	}
	rec.RolledBack, rec.Backup = true, ""
	if err := writeGuard(dir, rec); err != nil {
		logger.Warn(fmt.Sprintf("[update] could not record the rollback: %v", err))
	}
	err := exec(rec.Target, append([]string{rec.Target}, os.Args[1:]...), os.Environ())
	logger.Error(fmt.Sprintf("[update] restored %s but could not start it: %v; the next restart runs it", rec.Previous, err))
}

// ConfirmGuard is called once the running version has reached the server: the
// update works, so the previous binary is no longer needed.
func ConfirmGuard(dir, running string) {
	rec, ok := readGuard(dir)
	if !ok || rec.RolledBack || rec.Version != trimV(running) {
		return
	}
	os.Remove(rec.Backup)
	removeGuard(dir)
	logger.Info(fmt.Sprintf("[update] tsq %s is working; removed %s", rec.Version, rec.Previous))
}

// skippedVersion is a version that was rolled back, which is not offered again.
func skippedVersion(dir string) string {
	if rec, ok := readGuard(dir); ok && rec.RolledBack {
		return rec.Version
	}
	return ""
}

func trimV(v string) string {
	if len(v) > 0 && v[0] == 'v' {
		return v[1:]
	}
	return v
}
