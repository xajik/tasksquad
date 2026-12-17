// Package sessionauth issues the per-session credential an agent uses to call
// TaskSquad from inside its own session (`tsq note|skill|memory`).
//
// The daemon mints a token when it spawns a provider for a task, passes it to
// the provider as TSQ_AGENT_TOKEN and revokes it when that process ends. The
// token is the caller's identity: the agent, task and session it was minted
// for come from the binding, never from the request. Only SHA-256 hashes are
// kept, in ~/.tasksquad/agent-sessions.json, so a daemon restart (Go or Swift)
// keeps serving sessions that survive it in tmux. The file format is shared
// with packages/tsq-core (SessionAuth.swift): keep both in step.
package sessionauth

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/tasksquad/daemon/config"
)

// Prefix marks session tokens so they are never confused with the hook
// capability, CLI tokens (tsq_cli_) or sandbox tokens (tsq_box_).
const Prefix = "tsq_ses_"

// EnvVar is the variable the provider process receives the token in.
const EnvVar = "TSQ_AGENT_TOKEN"

// PortEnvVar tells `tsq` inside the session which loopback port its daemon
// serves /agent/* on.
const PortEnvVar = "TSQ_HOOK_PORT"

// MaxAge bounds how long a binding is kept if its revoke was missed (crash,
// kill -9). Live checks in the hook server still require the task to be
// running on the agent, so this is only housekeeping.
const MaxAge = 7 * 24 * time.Hour

// Binding is what a session token stands for. Fields are declared in key
// order so the file is byte-identical to Swift's sorted-key GoJSONValue.
type Binding struct {
	AgentID   string `json:"agent_id"`
	CreatedAt int64  `json:"created_at"` // unix milliseconds
	SessionID string `json:"session_id"`
	TaskID    string `json:"task_id"`
}

type fileFormat struct {
	Sessions map[string]Binding `json:"sessions"`
	Version  int                `json:"version"`
}

// Registry holds the bindings of one daemon.
type Registry struct {
	mu       sync.Mutex
	path     string
	sessions map[string]Binding // sha256(token) hex → binding
	now      func() time.Time
}

// Path is the shared on-disk location.
func Path() string { return filepath.Join(config.DefaultDir(), "agent-sessions.json") }

var (
	defaultMu  sync.Mutex
	defaultReg *Registry
)

// Default returns the process-wide registry backed by Path(). It follows the
// state dir (HOME / TSQ_STATE_DIR) so tests using a temp HOME stay isolated.
func Default() *Registry {
	defaultMu.Lock()
	defer defaultMu.Unlock()
	if p := Path(); defaultReg == nil || defaultReg.path != p {
		defaultReg = Open(p)
	}
	return defaultReg
}

// Open loads a registry from path. A missing, unreadable or malformed file
// yields an empty registry: sessions then need a fresh spawn to get a token.
func Open(path string) *Registry {
	r := &Registry{path: path, sessions: map[string]Binding{}, now: time.Now}
	if info, err := os.Lstat(path); err == nil && info.Mode().IsRegular() && info.Mode().Perm()&0077 == 0 {
		if data, err := os.ReadFile(path); err == nil {
			var f fileFormat
			if json.Unmarshal(data, &f) == nil && f.Version == 1 {
				for k, b := range f.Sessions {
					r.sessions[k] = b
				}
			}
		}
	}
	r.mu.Lock()
	if r.expireLocked() {
		r.saveLocked()
	}
	r.mu.Unlock()
	return r
}

func hash(token string) string {
	sum := sha256.Sum256([]byte(token))
	return hex.EncodeToString(sum[:])
}

// Mint issues a new token for one provider process. Any earlier token for the
// same agent and task is revoked first: one live credential per running task.
func (r *Registry) Mint(agentID, taskID, sessionID string) (string, error) {
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	token := Prefix + hex.EncodeToString(raw)
	r.mu.Lock()
	defer r.mu.Unlock()
	r.dropLocked(func(b Binding) bool { return b.AgentID == agentID && b.TaskID == taskID })
	r.sessions[hash(token)] = Binding{AgentID: agentID, TaskID: taskID, SessionID: sessionID, CreatedAt: r.now().UnixMilli()}
	return token, r.saveLocked()
}

// Resolve returns the binding for a token, if it is live.
func (r *Registry) Resolve(token string) (Binding, bool) {
	if !strings.HasPrefix(token, Prefix) || len(token) != len(Prefix)+64 {
		return Binding{}, false
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	b, ok := r.sessions[hash(token)]
	if !ok || r.now().Sub(time.UnixMilli(b.CreatedAt)) > MaxAge {
		return Binding{}, false
	}
	return b, true
}

// RevokeTask drops every token of an agent's task. Called when the provider
// process for that task ends (complete, detach, closed by user, reset).
func (r *Registry) RevokeTask(agentID, taskID string) {
	if taskID == "" {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.dropLocked(func(b Binding) bool { return b.AgentID == agentID && b.TaskID == taskID }) {
		r.saveLocked() //nolint:errcheck
	}
}

func (r *Registry) dropLocked(match func(Binding) bool) bool {
	dropped := false
	for k, b := range r.sessions {
		if match(b) {
			delete(r.sessions, k)
			dropped = true
		}
	}
	return dropped
}

func (r *Registry) expireLocked() bool {
	now := r.now()
	return r.dropLocked(func(b Binding) bool { return now.Sub(time.UnixMilli(b.CreatedAt)) > MaxAge })
}

func (r *Registry) saveLocked() error {
	if r.path == "" {
		return nil
	}
	data, err := json.Marshal(fileFormat{Version: 1, Sessions: r.sessions})
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(r.path), 0700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(r.path), ".agent-sessions-*.json")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	if err := tmp.Chmod(0600); err != nil {
		tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), r.path)
}
