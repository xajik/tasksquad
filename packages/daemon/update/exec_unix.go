//go:build !windows

package update

import "syscall"

// replaceProcess keeps the PID, terminal and launchd job. Go opens files
// close-on-exec, so the daemon lock and ports are free for the new process.
func replaceProcess(executable string, args, env []string) error {
	return syscall.Exec(executable, args, env)
}
