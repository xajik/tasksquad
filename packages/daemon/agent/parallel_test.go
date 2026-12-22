package agent

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"testing"
	"time"

	"github.com/tasksquad/daemon/config"
	"github.com/tasksquad/daemon/sessionauth"
	"github.com/zalando/go-keyring"
)

func TestParallelOffersRunTogetherAndCloseTheirOwnSessions(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("POSIX process fixture")
	}
	dir := t.TempDir()
	t.Setenv("HOME", dir)
	keyring.MockInit()
	keyring.Set("tasksquad-daemon", "cli-token", "tsq_cli_fixture")
	keyring.Set("tasksquad-daemon", "cli-token-expiry", time.Now().Add(24*time.Hour).Format(time.RFC3339))
	script := filepath.Join(dir, "provider")
	if err := os.WriteFile(script, []byte("#!/bin/sh\nprintf %s \"$TSQ_AGENT_TOKEN\" > \"$TSQ_TASK_ID.token\"\ntouch \"$TSQ_TASK_ID.ready\"\nwhile [ ! -f release ]; do sleep 0.05; done\necho \"$TSQ_TASK_ID\"\n"), 0700); err != nil {
		t.Fatal(err)
	}
	closed := make(chan string, 3)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		json.NewDecoder(r.Body).Decode(&body)
		switch r.URL.Path {
		case "/daemon/session/open":
			json.NewEncoder(w).Encode(map[string]any{"session_id": body["task_id"]})
		case "/daemon/session/close":
			closed <- body["session_id"].(string)
			w.Write([]byte("{}"))
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()
	cfg := &config.Config{}
	cfg.Server.URL = server.URL
	a := New(config.AgentConfig{ID: "agent", Name: "parallel", Provider: "stdout", Command: script, WorkDir: dir})
	offers := []any{}
	for _, id := range []string{"first", "second", "first"} {
		offers = append(offers, map[string]any{"task": map[string]any{"id": id, "subject": "run"}})
	}
	a.processParallel(cfg, map[string]any{"offers": offers})
	defer os.WriteFile(filepath.Join(dir, "release"), nil, 0600)
	deadline := time.Now().Add(10 * time.Second)
	for _, id := range []string{"first", "second"} {
		for {
			if _, err := os.Stat(filepath.Join(dir, id+".ready")); err == nil {
				break
			}
			if time.Now().After(deadline) {
				t.Fatal("providers did not overlap")
			}
			time.Sleep(10 * time.Millisecond)
		}
	}
	if n := len(a.activeTasks()); n != 2 {
		t.Fatalf("got %d active tasks", n)
	}
	// Each process gets its own session credential, bound to its own task.
	tokens := map[string]string{}
	for _, id := range []string{"first", "second"} {
		raw, _ := os.ReadFile(filepath.Join(dir, id+".token"))
		b, ok := sessionauth.Default().Resolve(string(raw))
		if !ok || b.AgentID != "agent" || b.TaskID != id {
			t.Fatalf("task %s token resolves to %+v %v", id, b, ok)
		}
		tokens[id] = string(raw)
	}
	if tokens["first"] == tokens["second"] {
		t.Fatal("parallel tasks share a session token")
	}
	os.WriteFile(filepath.Join(dir, "release"), nil, 0600)
	seen := map[string]bool{}
	for len(seen) < 2 {
		select {
		case id := <-closed:
			seen[id] = true
		case <-time.After(10 * time.Second):
			t.Fatal("missing closes", seen)
		}
	}
	if !seen["first"] || !seen["second"] {
		t.Fatal(seen)
	}
	for len(a.activeTasks()) != 0 && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond * 10)
	}
	for id, token := range tokens {
		if _, ok := sessionauth.Default().Resolve(token); ok {
			t.Fatalf("task %s token still valid after its session closed", id)
		}
	}
}

func TestCleanupRecovery(t *testing.T) {
	if cleanupTimeout(0) != time.Hour || cleanupTimeout(-1) != time.Hour || cleanupTimeout(45) != 45*time.Second {
		t.Fatal("invalid cleanup timeout")
	}
	dir := t.TempDir()
	t.Setenv("HOME", dir)
	keyring.MockInit()
	keyring.Set("tasksquad-daemon", "cli-token", "tsq_cli_fixture")
	keyring.Set("tasksquad-daemon", "cli-token-expiry", time.Now().Add(24*time.Hour).Format(time.RFC3339))
	closed := make(chan string, 8)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/daemon/session/close" {
			var body struct {
				Status string
				ID     string `json:"session_id"`
			}
			json.NewDecoder(r.Body).Decode(&body)
			closed <- body.ID + "-" + body.Status
		}
		w.Write([]byte("{}"))
	}))
	defer server.Close()
	cfg := &config.Config{}
	cfg.Server.URL = server.URL
	cfg.Server.CleanupTimeoutSeconds = 1
	root := New(config.AgentConfig{ID: "agent", Name: "cleanup", Provider: "stdout", WorkDir: dir})
	root.slots = map[string]*Agent{}
	updates := []any{}
	for _, id := range []string{"first", "second", "third"} {
		slot := root
		if id != "first" {
			slot = New(root.Config)
		}
		root.slots[id] = slot
		slot.st.taskID = id
		slot.st.agentID = "agent"
		slot.st.sessionID = id
		slot.st.mode = ModeLearning
		updates = append(updates, map[string]any{"task_id": id, "cancel": true})
	}
	if len(root.activeTasks()) != 3 {
		t.Fatal("expected 3 occupied slots")
	}
	root.processParallel(cfg, map[string]any{"task_updates": updates})
	root.processParallel(cfg, map[string]any{"task_updates": updates})
	want := map[string]bool{"first-cancelled": true, "second-cancelled": true, "third-cancelled": true}
	for len(want) > 0 {
		select {
		case got := <-closed:
			if !want[got] {
				t.Fatal(got)
			}
			delete(want, got)
		case <-time.After(5 * time.Second):
			t.Fatal(want)
		}
	}
	deadline := time.Now().Add(5 * time.Second)
	for len(root.activeTasks()) != 0 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if len(root.activeTasks()) != 0 {
		t.Fatal("cleanup slots did not drain")
	}
}
