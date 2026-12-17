// A manual UI fixture using the real tray and control panel with no live agents.
package main

import (
	"os"
	"os/signal"
	"path/filepath"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/tasksquad/daemon/ui"
	"github.com/tasksquad/daemon/update"
)

type controls struct {
	paused atomic.Bool
	boot   atomic.Bool
	dir    string
}

func (c *controls) IsPaused() bool                   { return c.paused.Load() }
func (c *controls) Pause()                           { c.paused.Store(true) }
func (c *controls) Resume()                          { c.paused.Store(false) }
func (c *controls) IsEnabled() bool                  { return c.boot.Load() }
func (c *controls) Enable() error                    { c.boot.Store(true); return nil }
func (c *controls) Disable() error                   { c.boot.Store(false); return nil }
func (*controls) Email() string                      { return "smoke-test@example.invalid" }
func (*controls) Logout() error                      { return nil }
func (c *controls) CloseActivePortals(time.Duration) { os.RemoveAll(c.dir) }
func (*controls) ForceSync()                         {}
func (*controls) ForcePoll()                         {}

// updates offers a pretend version and steps through installing it.
type updates struct {
	mu     sync.Mutex
	status update.Status
}

func (u *updates) Status() update.Status {
	u.mu.Lock()
	defer u.mu.Unlock()
	return u.status
}

func (u *updates) show(s update.Status) {
	u.mu.Lock()
	defer u.mu.Unlock()
	s.Current, s.PageURL = "1.0.0", "https://github.com/xajik/tasksquad/releases"
	u.status = s
}

func (u *updates) Check() { u.show(update.Status{State: update.StateAvailable, Latest: "1.1.0"}) }

func (u *updates) Install() {
	go func() {
		u.show(update.Status{State: update.StateDownloading, Latest: "1.1.0"})
		time.Sleep(3 * time.Second)
		u.show(update.Status{State: update.StateWaiting, Latest: "1.1.0", Busy: 2})
		time.Sleep(3 * time.Second)
		u.show(update.Status{State: update.StateFailed, Latest: "1.1.0", Error: "this is only a test"})
	}()
}

func main() {
	dir, err := os.MkdirTemp("", "tasksquad-ui-smoke-")
	if err != nil {
		panic(err)
	}
	configPath := filepath.Join(dir, "config.toml")
	if err := os.WriteFile(configPath, []byte("# TaskSquad UI smoke fixture\n"), 0600); err != nil {
		panic(err)
	}
	defer os.RemoveAll(dir)
	c := &controls{dir: dir}
	c.paused.Store(true)
	u := &updates{}
	u.Check()
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, os.Interrupt, syscall.SIGTERM)
	go func() {
		<-signals
		os.RemoveAll(dir)
		os.Exit(0)
	}()
	ui.Run(nil, c, c, c, c, c, c, u, "http://127.0.0.1", configPath, "SMOKE TEST", 0)
}
