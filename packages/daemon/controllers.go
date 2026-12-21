package main

import (
	"context"
	"sync"
	"time"

	"github.com/tasksquad/daemon/agent"
	"github.com/tasksquad/daemon/auth"
	"github.com/tasksquad/daemon/autostart"
	"github.com/tasksquad/daemon/config"
	"github.com/tasksquad/daemon/ui"
	"github.com/tasksquad/daemon/update"
)

// agentController implements the ui.AgentController interface.
// It fans Pause/Resume/IsPaused calls out to all configured agents.
type agentController struct {
	agents []*agent.Agent
}

func (c *agentController) Pause() {
	for _, a := range c.agents {
		a.Pause()
	}
}

func (c *agentController) Resume() {
	for _, a := range c.agents {
		a.Resume()
	}
}

func (c *agentController) IsPaused() bool {
	if len(c.agents) == 0 {
		return false
	}
	return c.agents[0].IsPaused()
}

// activeWork counts unfinished tasks and open portals across all agents.
func (c *agentController) activeWork() int {
	n := 0
	for _, a := range c.agents {
		n += a.ActiveWork()
	}
	return n
}

// hold pauses pulling for an update and returns how to undo exactly that,
// leaving agents alone that the user had already paused.
func (c *agentController) hold() func() {
	var paused []*agent.Agent
	for _, a := range c.agents {
		if !a.IsPaused() {
			a.Pause()
			paused = append(paused, a)
		}
	}
	return func() {
		for _, a := range paused {
			a.Resume()
		}
	}
}

// CloseActivePortals implements ui.ShutdownController — fans out to every
// agent in parallel so the wait is bounded by timeout, not by the number of
// agents with an active portal (there's normally at most one anyway).
func (c *agentController) CloseActivePortals(timeout time.Duration) {
	var wg sync.WaitGroup
	for _, a := range c.agents {
		wg.Add(1)
		go func(a *agent.Agent) {
			defer wg.Done()
			a.CloseActivePortal(timeout)
		}(a)
	}
	wg.Wait()
}

// updateController implements ui.UpdateController on the update manager.
type updateController struct{ *update.Manager }

func (c updateController) Check()   { go c.Manager.Check(context.Background()) }
func (c updateController) Install() { go c.Manager.Install(context.Background()) }

// startUpdates begins background checks. It returns nil when this build or
// setup does not update itself.
func startUpdates(cfg *config.Config, agents *agentController) ui.UpdateController {
	// Sandboxes too: their setup turns on update.auto and retires its own
	// hourly script once tsq reports self-update-v1 (--sandbox-support).
	updater, err := update.New(version)
	if err != nil || !updater.Updatable() {
		return nil
	}
	manager := update.NewManager(updater, update.Host{
		Busy:          agents.activeWork,
		Hold:          agents.hold,
		BeforeRestart: ui.ReleaseWakelock,
		Quit:          ui.Quit,
		GuardDir:      config.DefaultDir(),
	}, cfg.Update.Auto)
	if cfg.Update.Check || cfg.Update.Auto {
		go manager.Run(context.Background())
	}
	return updateController{manager}
}

// mainAuthController implements the ui.AuthController interface.
type mainAuthController struct{}

func (c *mainAuthController) Email() string { return auth.GetEmail() }
func (c *mainAuthController) Logout() error { return auth.Logout() }

// mainAutostartController implements the ui.AutostartController interface.
type mainAutostartController struct{ execPath string }

func (c *mainAutostartController) IsEnabled() bool { return autostart.IsEnabled() }
func (c *mainAutostartController) Enable() error   { return autostart.Enable(c.execPath) }
func (c *mainAutostartController) Disable() error  { return autostart.Disable() }
