package config

import (
	"bytes"
	_ "embed"
	"fmt"
	"os"
	"path/filepath"

	"github.com/BurntSushi/toml"
	"github.com/fsnotify/fsnotify"
	"github.com/google/uuid"
)

//go:embed defaults.toml
var defaultsTOML []byte

type ServerConfig struct {
	CleanupTimeoutSeconds int    `toml:"cleanup_timeout_seconds" json:"CleanupTimeoutSeconds,omitempty"`
	URL                   string `toml:"url"`
	PollInterval          int    `toml:"poll_interval"`
}

// AgentConfig holds per-agent settings. The ID is the server-side agent ID
// (resolved during tsq init) and uniquely identifies the agent.
type AgentConfig struct {
	ID      string `toml:"id"`
	Name    string `toml:"name"`
	Command string `toml:"command"`
	WorkDir string `toml:"work_dir"`
	// Provider selects the hook integration for the CLI tool.
	// Valid values: "claude-code", "opencode", "codex", "stdout".
	// Auto-detected from the command binary name when empty.
	Provider string `toml:"provider"`
}

// SupervisorConfig holds the optional [supervisor] section.
// If absent from config.toml, Supervisor will be nil and the feature is disabled.
type SupervisorConfig struct {
	Command string `toml:"command"`
}

// DreamerConfig holds the optional [dreamer] section, which controls the
// nightly Dreaming background job (see packages/daemon/dreamer). If absent
// from config.toml, Dreamer will be nil; Command then falls back to
// [supervisor]'s command (Dreaming runs via Supervisor's CLI by default) and
// WindowStart/WindowEnd fall back to their documented defaults.
type DreamerConfig struct {
	Command     string `toml:"command"`      // optional; falls back to Supervisor.Command if empty
	WindowStart string `toml:"window_start"` // default "01:00"
	WindowEnd   string `toml:"window_end"`   // default "05:00"
}

type HooksConfig struct {
	Port int `toml:"port"`
}

type UIConfig struct {
	Port int `toml:"port"`
}

// FirebaseConfig holds Firebase project credentials for token refresh.
// These are client-side (public) values — not secrets.
type FirebaseConfig struct {
	APIKey     string `toml:"api_key"`
	AuthDomain string `toml:"auth_domain"`
}

type AnalyticsConfig struct {
	APIKey  string `toml:"api_key"`
	Enabled bool   `toml:"enabled"`
}

// UpdateConfig controls updates of tsq itself.
type UpdateConfig struct {
	Check bool `toml:"check"` // look for new releases in the background
	Auto  bool `toml:"auto"`  // install them without asking, once no task is running
}

type Config struct {
	Server     ServerConfig      `toml:"server"`
	Agents     []AgentConfig     `toml:"agents"`
	Hooks      HooksConfig       `toml:"hooks"`
	UI         UIConfig          `toml:"ui"`
	Firebase   FirebaseConfig    `toml:"firebase"`
	Analytics  AnalyticsConfig   `toml:"analytics"`
	Update     UpdateConfig      `toml:"update"`
	Supervisor *SupervisorConfig `toml:"supervisor"`
	Dreamer    *DreamerConfig    `toml:"dreamer"`
}

func expandHome(path string) string {
	if len(path) >= 2 && path[:2] == "~/" {
		home, _ := os.UserHomeDir()
		return filepath.Join(home, path[2:])
	}
	return path
}

func DefaultPath() string {
	return filepath.Join(DefaultDir(), "config.toml")
}

func DefaultDir() string {
	if dir := os.Getenv("TSQ_STATE_DIR"); filepath.IsAbs(dir) {
		return dir
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".tasksquad")
}

func DeviceID() string {
	idPath := filepath.Join(DefaultDir(), "device-id")
	if data, err := os.ReadFile(idPath); err == nil {
		return string(bytes.TrimSpace(data))
	}
	id := uuid.New().String()
	os.WriteFile(idPath, []byte(id), 0600)
	return id
}

func Load(path string) (*Config, error) {
	if _, err := os.Stat(path); err != nil {
		if os.IsNotExist(err) {
			return nil, fmt.Errorf("config file not found at %s\nRun: tsq init", path)
		}
		return nil, fmt.Errorf("failed to read config: %w", err)
	}
	cfg, err := LoadCustomer(path)
	if err != nil {
		return nil, err
	}
	if len(cfg.Agents) == 0 {
		return nil, fmt.Errorf("at least one [[agents]] entry is required")
	}
	for i, a := range cfg.Agents {
		if a.ID == "" {
			return nil, fmt.Errorf("agents[%d].id is required", i)
		}
	}
	return cfg, nil
}

// LoadCustomer reads API settings for cloud CLI commands that do not require a
// local daemon configuration. Missing files use the embedded server defaults.
func LoadCustomer(path string) (*Config, error) {
	// Start from embedded defaults so every field has a sensible value
	// even if the user's config omits it.
	cfg := &Config{}
	if _, err := toml.Decode(string(defaultsTOML), cfg); err != nil {
		return nil, fmt.Errorf("failed to load built-in defaults: %w", err)
	}

	// Overlay user config (only keys present in the file are overwritten).
	if _, err := toml.DecodeFile(path, cfg); err != nil {
		if os.IsNotExist(err) {
			return cfg, nil
		}
		return nil, fmt.Errorf("failed to read config: %w", err)
	}

	for i, a := range cfg.Agents {
		cfg.Agents[i].WorkDir = expandHome(a.WorkDir)
	}

	return cfg, nil
}

func Watch(path string, onChange func(*Config)) (func(), error) {
	w, err := fsnotify.NewWatcher()
	if err != nil {
		return nil, err
	}
	if err := w.Add(filepath.Dir(path)); err != nil {
		w.Close()
		return nil, err
	}
	go func() {
		for {
			select {
			case ev, ok := <-w.Events:
				if !ok {
					return
				}
				if (ev.Has(fsnotify.Write) || ev.Has(fsnotify.Create)) &&
					filepath.Clean(ev.Name) == filepath.Clean(path) {
					if cfg, err := Load(path); err == nil {
						onChange(cfg)
					}
				}
			case _, ok := <-w.Errors:
				if !ok {
					return
				}
			}
		}
	}()
	return func() { w.Close() }, nil
}
