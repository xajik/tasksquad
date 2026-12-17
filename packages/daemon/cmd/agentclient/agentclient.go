// Package agentclient is the `tsq` side of the daemon's /agent/* API: the
// calls an agent makes from inside its own TaskSquad session. Identity is the
// session's TSQ_AGENT_TOKEN, which the daemon minted for this agent and task;
// commands never take an agent or team argument.
package agentclient

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/tasksquad/daemon/config"
	"github.com/tasksquad/daemon/sessionauth"
)

// ErrNoSession means the command was run outside a TaskSquad task session.
var ErrNoSession = errors.New("not inside a TaskSquad task session (" + sessionauth.EnvVar + " is not set)")

// InSession reports whether this process runs inside a task session.
func InSession() bool { return os.Getenv(sessionauth.EnvVar) != "" }

func port() int {
	if p, err := strconv.Atoi(os.Getenv(sessionauth.PortEnvVar)); err == nil && p > 0 {
		return p
	}
	if cfg, err := config.Load(config.DefaultPath()); err == nil && cfg.Hooks.Port > 0 {
		return cfg.Hooks.Port
	}
	return 7374
}

var client = &http.Client{Timeout: 70 * time.Second}

// Call sends one agent request to the local daemon and returns the decoded
// JSON answer. Non-2xx answers become errors carrying the server's message.
func Call(method, path string, body any) (map[string]any, error) {
	token := os.Getenv(sessionauth.EnvVar)
	if token == "" {
		return nil, ErrNoSession
	}
	var reader io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return nil, err
		}
		reader = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, fmt.Sprintf("http://127.0.0.1:%d%s", port(), path), reader)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+token)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("TaskSquad daemon unreachable: %w", err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(resp.Body)
	var out map[string]any
	json.Unmarshal(raw, &out) //nolint:errcheck
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		msg := strings.TrimSpace(string(raw))
		if e, ok := out["error"].(string); ok && e != "" {
			msg = e
		}
		return nil, fmt.Errorf("HTTP %d: %s", resp.StatusCode, msg)
	}
	if out == nil {
		out = map[string]any{}
	}
	return out, nil
}

// ReadContent returns the file's text, or stdin when path is "" or "-".
func ReadContent(path string) (string, error) {
	var b []byte
	var err error
	if path == "" || path == "-" {
		b, err = io.ReadAll(os.Stdin)
	} else {
		b, err = os.ReadFile(path)
	}
	return string(b), err
}

// PrintJSON writes v as indented JSON to stdout.
func PrintJSON(v any) {
	b, _ := json.MarshalIndent(v, "", "  ")
	fmt.Println(string(b))
}

// Str reads a string field from a decoded JSON object.
func Str(m map[string]any, key string) string {
	switch v := m[key].(type) {
	case string:
		return v
	case float64:
		return strconv.FormatInt(int64(v), 10)
	}
	return ""
}

// Items reads an array of objects from a decoded JSON object.
func Items(m map[string]any, key string) []map[string]any {
	raw, _ := m[key].([]any)
	out := make([]map[string]any, 0, len(raw))
	for _, item := range raw {
		if obj, ok := item.(map[string]any); ok {
			out = append(out, obj)
		}
	}
	return out
}

// Fail prints err and exits 1.
func Fail(err error) {
	fmt.Fprintln(os.Stderr, "error:", err)
	os.Exit(1)
}
