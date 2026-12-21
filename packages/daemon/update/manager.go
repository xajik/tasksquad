package update

import (
	"context"
	"errors"
	"fmt"
	"os"
	"sync"
	"time"

	"github.com/tasksquad/daemon/logger"
)

// State is a step of the update shown in the menu bar and control panel.
type State string

const (
	StateIdle        State = "idle"
	StateChecking    State = "checking"
	StateAvailable   State = "available"
	StateDownloading State = "downloading"
	StateWaiting     State = "waiting" // ready, running tasks must finish first
	StateInstalling  State = "installing"
	StateFailed      State = "failed"
	StateInstalled   State = "installed" // in place, but a restart is up to the user
)

// Status is a snapshot for the UI.
type Status struct {
	State   State  `json:"state"`
	Current string `json:"current"`
	Latest  string `json:"latest,omitempty"`
	PageURL string `json:"page_url,omitempty"`
	Error   string `json:"error,omitempty"`
	Busy    int    `json:"busy,omitempty"` // tasks and portals being waited for
}

// Host is what the manager needs from the running daemon.
type Host struct {
	// Busy counts running tasks and open portals. An update never stops them.
	Busy func() int
	// Hold stops new tasks from starting; the returned function undoes it.
	Hold func() (release func())
	// BeforeRestart frees what would outlive this process.
	BeforeRestart func()
	// Quit ends the process normally, for the app, which is then reopened.
	Quit func()
	// GuardDir keeps the record that rolls back an update that can't run
	// (guard.go). Empty turns the rollback off.
	GuardDir string
}

const (
	firstCheck    = 15 * time.Second
	checkInterval = 6 * time.Hour
)

// Manager checks for updates in the background and installs them on request,
// or by itself when auto is on.
type Manager struct {
	updater *Updater
	host    Host
	auto    bool

	waitPoll time.Duration // how often a ready update looks for an idle moment
	settle   time.Duration // lets a task that was already starting show up
	restart  func() error

	mu      sync.Mutex
	status  Status
	release *Release
	working bool
}

func NewManager(u *Updater, host Host, auto bool) *Manager {
	m := &Manager{updater: u, host: host, auto: auto, waitPoll: 3 * time.Second, settle: time.Second,
		status: Status{State: StateIdle, Current: u.Current}}
	m.restart = m.restartProcess
	return m
}

// Status returns the current step.
func (m *Manager) Status() Status {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.status
}

func (m *Manager) set(change func(*Status)) {
	m.mu.Lock()
	defer m.mu.Unlock()
	change(&m.status)
}

// begin allows one check or install at a time.
func (m *Manager) begin() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.working {
		return false
	}
	m.working = true
	return true
}

func (m *Manager) end() {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.working = false
}

// Run checks shortly after startup and then every few hours until ctx ends.
func (m *Manager) Run(ctx context.Context) {
	timer := time.NewTimer(firstCheck)
	defer timer.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-timer.C:
			m.Check(ctx)
			if m.auto && m.Status().State == StateAvailable {
				m.Install(ctx)
			}
			timer.Reset(checkInterval)
		}
	}
}

// Check looks for a newer release and returns when done.
func (m *Manager) Check(ctx context.Context) {
	if !m.begin() {
		return
	}
	defer m.end()
	if m.Status().State == StateInstalled {
		return
	}
	m.set(func(s *Status) { s.State, s.Error = StateChecking, "" })
	release, err := m.updater.Check(ctx)
	if err != nil {
		logger.Warn(fmt.Sprintf("[update] check failed: %v", err))
		m.set(func(s *Status) {
			s.State, s.Error = StateIdle, err.Error()
			if m.release != nil { // still installable from the last check
				s.State = StateAvailable
			}
		})
		return
	}
	if release != nil && m.host.GuardDir != "" && release.Version == skippedVersion(m.host.GuardDir) {
		// It was installed and could not run; wait for the next release.
		logger.Debug(fmt.Sprintf("[update] skipping tsq %s, which was rolled back", release.Version))
		release = nil
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	known := m.status.Latest
	m.release = release
	m.status = Status{State: StateIdle, Current: m.updater.Current}
	if release != nil {
		m.status.State, m.status.Latest = StateAvailable, release.Version
		if SafePageURL(release.PageURL) {
			m.status.PageURL = release.PageURL
		}
		if known != release.Version {
			next := "Run: tsq update"
			if m.auto {
				next = "It installs once no task or Portal is open."
			}
			logger.Info(fmt.Sprintf("[update] tsq %s is available (running %s). %s", release.Version, m.updater.Current, next))
		}
	}
}

// Install downloads the release found by Check, waits until no task is running,
// replaces this install and restarts. It returns only if that fails or ctx ends.
func (m *Manager) Install(ctx context.Context) {
	if !m.begin() {
		return
	}
	defer m.end()
	m.mu.Lock()
	release := m.release
	installed := m.status.State == StateInstalled
	m.mu.Unlock()
	if release == nil || installed {
		return
	}
	if err := m.install(ctx, release); err != nil {
		logger.Error(fmt.Sprintf("[update] %s was not installed: %v", release.Version, err))
		m.set(func(s *Status) { s.State, s.Error, s.Busy = StateFailed, err.Error(), 0 })
	}
}

func (m *Manager) install(ctx context.Context, release *Release) error {
	logger.Info("[update] downloading tsq " + release.Version)
	m.set(func(s *Status) { s.State, s.Error = StateDownloading, "" })
	staged, err := m.updater.Stage(ctx, release)
	if err != nil {
		return err
	}
	defer staged.Discard()
	letTasksStart, err := m.waitForIdle(ctx)
	if err != nil {
		return err
	}
	m.set(func(s *Status) { s.State, s.Busy = StateInstalling, 0 })
	staged.KeepPrevious = m.host.GuardDir != ""
	if err := staged.Install(ctx); err != nil {
		letTasksStart()
		return err
	}
	if staged.Previous != "" {
		rec := guardRecord{Version: release.Version, Previous: m.updater.Current, Backup: staged.Previous, Target: m.updater.Target}
		if err := writeGuard(m.host.GuardDir, rec); err != nil {
			logger.Warn(fmt.Sprintf("[update] could not record the update, so it can't be rolled back: %v", err))
			os.Remove(staged.Previous)
		}
	}
	logger.Info("[update] installed tsq " + release.Version + ", restarting")
	if err := m.restart(); err != nil {
		// The new version is in place; keep working until the user restarts.
		letTasksStart()
		logger.Warn(fmt.Sprintf("[update] could not restart: %v", err))
		m.set(func(s *Status) { s.State, s.Error = StateInstalled, err.Error() })
	}
	return nil
}

// waitForIdle returns once no task is running and none can start. New tasks keep
// being accepted while waiting, so one that waits for a reply for days does not
// stop the others.
func (m *Manager) waitForIdle(ctx context.Context) (release func(), err error) {
	for {
		if busy := m.host.Busy(); busy > 0 {
			m.set(func(s *Status) { s.State, s.Busy = StateWaiting, busy })
		} else {
			release := m.host.Hold()
			if err := sleep(ctx, m.settle); err != nil {
				release()
				return nil, err
			}
			if m.host.Busy() == 0 {
				return release, nil
			}
			release()
		}
		if err := sleep(ctx, m.waitPoll); err != nil {
			return nil, err
		}
	}
}

func sleep(ctx context.Context, d time.Duration) error {
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(d):
		return nil
	}
}

func (m *Manager) restartProcess() error {
	if m.updater.Kind == KindApp {
		if m.host.Quit == nil {
			return errors.New("reopen TaskSquad to run it")
		}
		if err := relaunchApp(m.updater.Target); err != nil {
			return err
		}
		m.host.Quit()
		return nil
	}
	if m.host.BeforeRestart != nil {
		m.host.BeforeRestart()
	}
	return replaceProcess(m.updater.Executable, append([]string{m.updater.Executable}, os.Args[1:]...), os.Environ())
}
