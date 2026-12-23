package main

import (
	"flag"
	"fmt"
	"os"

	"github.com/tasksquad/daemon/agent"
	"github.com/tasksquad/daemon/agents"
	"github.com/tasksquad/daemon/agentsfile"
	"github.com/tasksquad/daemon/analytics"
	"github.com/tasksquad/daemon/auth"
	"github.com/tasksquad/daemon/autostart"
	attachcmd "github.com/tasksquad/daemon/cmd/attach"
	authcmd "github.com/tasksquad/daemon/cmd/auth"
	customercli "github.com/tasksquad/daemon/cmd/customer"
	hookscmd "github.com/tasksquad/daemon/cmd/hooks"
	kbcmd "github.com/tasksquad/daemon/cmd/kb"
	logscmd "github.com/tasksquad/daemon/cmd/logs"
	memorycmd "github.com/tasksquad/daemon/cmd/memory"
	notecmd "github.com/tasksquad/daemon/cmd/note"
	sandboxcmd "github.com/tasksquad/daemon/cmd/sandbox"
	screenshotcmd "github.com/tasksquad/daemon/cmd/screenshot"
	tagscmd "github.com/tasksquad/daemon/cmd/tags"
	tmuxcmd "github.com/tasksquad/daemon/cmd/tmux"
	updatecmd "github.com/tasksquad/daemon/cmd/update"
	"github.com/tasksquad/daemon/commands"
	"github.com/tasksquad/daemon/config"
	"github.com/tasksquad/daemon/dreamer"
	"github.com/tasksquad/daemon/hooks"
	"github.com/tasksquad/daemon/logger"
	"github.com/tasksquad/daemon/orphan"
	"github.com/tasksquad/daemon/provider"
	"github.com/tasksquad/daemon/skills"
	"github.com/tasksquad/daemon/supervisor"
	"github.com/tasksquad/daemon/ui"
	"github.com/tasksquad/daemon/update"
)

var version = "dev"

func main() {
	prepareAppEnvironment()
	if len(os.Args) > 1 {
		switch os.Args[1] {
		case "projects", "agents", "tasks", "portals", "resources", "doctor":
			os.Exit(customercli.Run(os.Args[1:], version, os.Stdout, os.Stderr))
		case "sandbox":
			os.Exit(sandboxcmd.Run(os.Args[2:], os.Stdout, os.Stderr))
		case "--sandbox-support":
			// self-update-v1: the daemon installs its own updates (update.auto) and
			// rolls back one that can't reach the server, so the sandbox's script
			// can retire. multi-agent-v1: one daemon runs every agent in the
			// sandbox, on one credential. A single write, so `| grep -q` under
			// pipefail can't fail on a closed pipe.
			fmt.Print("agent-token-v1\nself-update-v1\nmulti-agent-v1\n")
			return
		case "init":
			authcmd.RunInit() //nolint:errcheck
			return
		case "login":
			authcmd.RunLogin() //nolint:errcheck
			return
		case "logout":
			authcmd.RunLogout() //nolint:errcheck
			return
		case "sessions":
			tmuxcmd.RunSessions()
			return
		case "attach":
			tmuxcmd.RunAttach(os.Args[2:])
			return
		case "update":
			os.Exit(updatecmd.Run(os.Args[2:], version, os.Stdout, os.Stderr))
		case "logs":
			logscmd.RunLogs(os.Args[2:])
			return
		case "pane":
			tmuxcmd.RunPane(os.Args[2:])
			return
		case "screenshot":
			screenshotcmd.RunScreenshot(os.Args[2:])
			return
		case "send":
			tmuxcmd.RunSend(os.Args[2:])
			return
		case "report":
			if err := hookscmd.RunReport(os.Args[2:]); err != nil {
				fmt.Fprintln(os.Stderr, "error:", err)
				os.Exit(1)
			}
			return
		case "send-image":
			if err := attachcmd.RunAttach(os.Args[2:]); err != nil {
				fmt.Fprintln(os.Stderr, "error:", err)
				os.Exit(1)
			}
			return
		case "skill":
			if err := hookscmd.RunSkill(os.Args[2:]); err != nil {
				fmt.Fprintln(os.Stderr, "error:", err)
				os.Exit(1)
			}
			return
		case "memory":
			memorycmd.RunMemory(os.Args[2:]) //nolint:errcheck
			return
		case "note", "notes":
			notecmd.Run(os.Args[2:])
			return
		case "kb":
			kbcmd.RunKB(os.Args[2:]) //nolint:errcheck
			return
		case "tags":
			tagscmd.RunTags(os.Args[2:]) //nolint:errcheck
			return
		}
	}

	runDaemon()
}

func runDaemon() {
	cfgPath := flag.String("config", config.DefaultPath(), "path to config.toml")
	apiURL := flag.String("api-url", "", "override API URL from config")
	ver := flag.Bool("version", false, "print version and exit")
	flag.Parse()

	if *ver {
		fmt.Println("tsq " + version)
		return
	}
	if started, err := startAppSetup(*cfgPath); started || err != nil {
		if err != nil {
			startupError(err)
			os.Exit(1)
		}
		return
	}
	releaseLock, err := acquireDaemonLock(config.DefaultDir())
	if err != nil {
		startupError(err)
		os.Exit(1)
	}
	defer releaseLock()
	// Counted first, before anything that can fail: a self-update that keeps
	// failing before it reaches the server is rolled back here, and the first
	// heartbeat confirms one that works.
	update.CheckGuard(config.DefaultDir(), version)
	agent.OnHeartbeat(func() { update.ConfirmGuard(config.DefaultDir(), version) })

	if err := logger.Init(); err != nil {
		fmt.Fprintf(os.Stderr, "logger init error: %v\n", err)
		os.Exit(1)
	}

	cfg, err := config.Load(*cfgPath)
	if err != nil {
		startupError(fmt.Errorf("error loading config: %w", err))
		os.Exit(1)
	}
	if *apiURL != "" {
		cfg.Server.URL = *apiURL
	}

	analytics.Init(
		analytics.Config{
			APIKey:  cfg.Analytics.APIKey,
			Enabled: cfg.Analytics.Enabled,
		},
		config.DeviceID(),
		version,
	)
	analytics.Track("daemon_start", map[string]interface{}{
		"version": version,
	})

	if os.Getenv("TSQ_SANDBOX_TOKEN_FILE") != "" {
		if _, err := auth.GetToken(cfg.Firebase.APIKey, cfg.Server.URL); err != nil {
			startupError(err)
			os.Exit(1)
		}
	} else if !auth.IsLoggedIn() {
		fmt.Println("Not logged in — starting login flow...")
		dashURL := dashboardURL(cfg.Server.URL)
		email, err := auth.Login(dashURL, cfg.Server.URL)
		if err != nil {
			fmt.Fprintf(os.Stderr, "login failed: %v\n", err)
			os.Exit(1)
		}
		fmt.Printf("Logged in as %s\n\n", email)
		analytics.Track("user_login", map[string]interface{}{
			"email": email,
		})
		analytics.SetUserID(email)
	} else {
		analytics.SetUserID(auth.GetEmail())
	}

	logger.Info("TaskSquad daemon starting — tsq " + version)
	logger.Info(fmt.Sprintf("API: %s", cfg.Server.URL))
	logger.Info(fmt.Sprintf("Poll interval: %ds", cfg.Server.PollInterval))
	logger.Info(fmt.Sprintf("Hooks port: %d", cfg.Hooks.Port))
	logger.Info(fmt.Sprintf("User: %s", auth.GetEmail()))

	rawAgents := make([]*agent.Agent, 0, len(cfg.Agents))
	agentList := make([]hooks.Agent, 0, len(cfg.Agents))
	uiAgents := make([]ui.AgentStatus, 0, len(cfg.Agents))

	for _, ac := range cfg.Agents {
		p := provider.Detect(ac.Command, ac.Provider)
		logger.Info(fmt.Sprintf("  - %s  id=%s  command=%s  dir=%s  provider=%s", ac.Name, ac.ID, ac.Command, ac.WorkDir, p.Name()))
		a := agent.New(ac)
		rawAgents = append(rawAgents, a)
		agentList = append(agentList, a)
		uiAgents = append(uiAgents, a)
	}

	sup := supervisor.New(cfg)
	batchCtrl := agent.NewBatchController()
	if err := hooks.StartHookServer(cfg, agentList, sup, batchCtrl); err != nil {
		logger.Error(fmt.Sprintf("Cannot start hook server: %v", err))
		os.Exit(1)
	}

	// Before the first poll, so a new agent's first task already sees AGENTS.md.
	agentsfile.EnsureAll(cfg.Agents)

	go agent.RunBatch(cfg, rawAgents, batchCtrl, func() { engageKillSwitch(rawAgents) }, clearKillMarker)

	// Start orphan cleanup (runs on startup + hourly)
	token, err := auth.GetToken(cfg.Firebase.APIKey, cfg.Server.URL)
	if err == nil && token != "" {
		orphanCtrl := orphan.New(cfg, token).WithTracked(func(name string) bool {
			for _, a := range rawAgents {
				for _, slot := range a.Runtimes() {
					if slot.TmuxSession() == name {
						return true
					}
				}
			}
			return false
		})
		go orphanCtrl.Run()
	} else {
		logger.Warn("[orphan] skipped: no auth token")
	}

	go sup.Monitor(nil, func() []supervisor.MonitoredAgent {
		var result []supervisor.MonitoredAgent
		for _, a := range rawAgents {
			for _, slot := range a.Runtimes() {
				result = append(result, slot)
			}
		}
		return result
	})

	dreamAgents := make([]dreamer.DreamAgent, len(rawAgents))
	for i, a := range rawAgents {
		dreamAgents[i] = a
	}
	if token != "" {
		d := dreamer.New(cfg)
		go d.Monitor(dreamAgents, token)
	} else {
		logger.Warn("[dreamer] skipped: no auth token")
	}

	skillAgents := make([]skills.AgentRef, len(rawAgents))
	for i, a := range rawAgents {
		skillAgents[i] = a
	}
	skillsSyncer := skills.NewSyncer()
	go skills.StartSync(cfg, skillAgents, skillsSyncer)

	agentRefs := make([]agents.AgentRef, len(rawAgents))
	for i, a := range rawAgents {
		agentRefs[i] = a
	}
	agentsSyncer := agents.NewSyncer()
	go agents.StartSync(cfg, agentRefs, agentsSyncer)

	commandRefs := make([]commands.AgentRef, len(rawAgents))
	for i, a := range rawAgents {
		commandRefs[i] = a
	}
	commandsSyncer := commands.NewSyncer()
	go commands.StartSync(cfg, commandRefs, commandsSyncer)

	logger.Info("Running — waiting for tasks...")

	execPath, _ := os.Executable()
	markerPath := config.DefaultPath() + ".autostart-set"
	if _, err := os.Stat(markerPath); os.IsNotExist(err) && os.Getenv("TSQ_SANDBOX_TOKEN_FILE") == "" {
		if err := autostart.Enable(execPath); err != nil {
			logger.Warn(fmt.Sprintf("[autostart] first-run enable failed: %v", err))
		} else {
			logger.Info("[autostart] Enabled run-on-boot (first run)")
			os.WriteFile(markerPath, []byte{}, 0600)
		}
	}

	agentCtrl := &agentController{agents: rawAgents}
	authCtrl := &mainAuthController{}
	autostartCtrl := &mainAutostartController{execPath: execPath}
	logger.Info(fmt.Sprintf("UI port: %d", cfg.UI.Port))
	ui.Run(uiAgents, agentCtrl, authCtrl, autostartCtrl, agentCtrl, skillsSyncer, batchCtrl, startUpdates(cfg, agentCtrl), dashboardURL(cfg.Server.URL), *cfgPath, version, cfg.UI.Port)
}

func dashboardURL(cfgServerURL string) string {
	if u := os.Getenv("TSQ_DASHBOARD_URL"); u != "" {
		return u
	}
	if hasSuffix(cfgServerURL, ".api.tasksquad.ai") ||
		cfgServerURL == "https://api.tasksquad.ai" {
		return "https://tasksquad.ai"
	}
	return trimSuffix(cfgServerURL, "/api")
}

func trimSuffix(s, suffix string) string {
	if len(s) >= len(suffix) && s[len(s)-len(suffix):] == suffix {
		return s[:len(s)-len(suffix)]
	}
	return s
}

func hasSuffix(s, suffix string) bool {
	return len(s) >= len(suffix) && s[len(s)-len(suffix):] == suffix
}
