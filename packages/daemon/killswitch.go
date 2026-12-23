package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/tasksquad/daemon/agent"
	"github.com/tasksquad/daemon/autostart"
	"github.com/tasksquad/daemon/config"
	"github.com/tasksquad/daemon/logger"
	"github.com/tasksquad/daemon/tmux"
	"github.com/tasksquad/daemon/ui"
)

// killMarker stays behind after a kill switch stopped the daemon, so the macOS app
// (which shares this directory) opens without starting its daemon again. The next
// heartbeat that is not told to stop removes it.
func killMarker() string { return filepath.Join(config.DefaultDir(), "killed") }

func clearKillMarker() { os.Remove(killMarker()) }

// engageKillSwitch ends everything this daemon runs and then the daemon itself,
// and removes whatever would start it again. It does not return.
func engageKillSwitch(agents []*agent.Agent) {
	logger.Warn("[kill-switch] Turned on for this agent, project or account — closing all sessions and quitting for good")
	for _, a := range agents {
		a.Pause()
	}
	if err := os.WriteFile(killMarker(), nil, 0o600); err != nil {
		logger.Warn(fmt.Sprintf("[kill-switch] %v", err))
	}
	if err := autostart.Disable(); err != nil {
		logger.Warn(fmt.Sprintf("[kill-switch] could not turn off run-on-boot: %v", err))
	}
	killSessions(agents)
	// A task that was starting when the switch was read may only have its session now.
	time.Sleep(time.Second)
	killSessions(agents)
	ui.ReleaseWakelock()
	// Last: it makes the service manager end this process too.
	stopService(serviceUnit(os.Getpid(), os.Getenv, os.ReadFile))
	logger.Warn("[kill-switch] Daemon stopped. Turn the kill switch off, then start it yourself.")
	os.Exit(0)
}

func killSessions(agents []*agent.Agent) {
	for _, a := range agents {
		for _, slot := range a.Runtimes() {
			slot.KillProcess()
		}
	}
	for _, name := range tmux.KillAllSessions() {
		logger.Info("[kill-switch] closed " + name)
	}
}

type service struct {
	unit string
	user bool
}

// serviceUnit names the systemd unit that runs this process and would restart it.
// systemd sets SYSTEMD_EXEC_PID to the process it started, so a daemon started by hand
// from a terminal that is itself a unit doesn't take that unit for its own.
func serviceUnit(pid int, getenv func(string) string, read func(string) ([]byte, error)) service {
	if getenv("SYSTEMD_EXEC_PID") == strconv.Itoa(pid) {
		data, _ := read("/proc/self/cgroup")
		for _, line := range strings.Split(string(data), "\n") {
			if unit := filepath.Base(strings.TrimSpace(line)); strings.HasSuffix(unit, ".service") {
				return service{unit, strings.Contains(line, "/user@")}
			}
		}
	}
	if getenv("TSQ_SANDBOX_TOKEN_FILE") != "" {
		return service{unit: "tsq.service"}
	}
	return service{}
}

func stopService(s service) {
	if s.unit == "" {
		return
	}
	run := func(args ...string) {
		if s.user {
			args = append([]string{"--user"}, args...)
		}
		if out, err := exec.Command("systemctl", args...).CombinedOutput(); err != nil {
			logger.Warn(fmt.Sprintf("[kill-switch] systemctl %s: %v %s", strings.Join(args, " "), err, strings.TrimSpace(string(out))))
		}
	}
	if os.Getenv("TSQ_SANDBOX_TOKEN_FILE") != "" {
		// Both start tsq again: every minute, and after an update.
		run("disable", "--now", "tsq-keepalive.timer")
		run("stop", "tsq-keepalive.service")
		run("disable", "--now", "tsq-autoupdate.timer")
	}
	run("disable", s.unit)
	// With a stop job queued, Restart= no longer applies.
	run("--no-block", "stop", s.unit)
}
