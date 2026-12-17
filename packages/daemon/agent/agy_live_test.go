package agent

import (
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"al.essio.dev/pkg/shellescape"
	"github.com/google/uuid"
	"github.com/tasksquad/daemon/config"
	"github.com/tasksquad/daemon/hooks"
	"github.com/tasksquad/daemon/tmux"
	"github.com/zalando/go-keyring"
)

// fakeGemini stands in for the model: "RUN <command>" becomes a run_command
// tool call that goes to the background after 500 ms, anything else is echoed.
func fakeGemini(w http.ResponseWriter, r *http.Request) {
	type part struct {
		Text             string          `json:"text"`
		FunctionResponse json.RawMessage `json:"functionResponse"`
	}
	var req struct {
		Contents []struct {
			Parts []part `json:"parts"`
		} `json:"contents"`
	}
	json.NewDecoder(r.Body).Decode(&req) //nolint:errcheck
	reply := map[string]any{"text": "ok"}
	if n := len(req.Contents); n > 0 {
		for _, p := range req.Contents[n-1].Parts {
			if p.FunctionResponse != nil {
				reply = map[string]any{"text": "TOOL_STARTED"}
				break
			}
			if _, command, ok := strings.Cut(p.Text, "RUN "); ok {
				command, _, _ = strings.Cut(command, "\n")
				reply = map[string]any{"functionCall": map[string]any{"name": "run_command",
					"args": map[string]any{"CommandLine": command, "toolSummary": "Test", "WaitMsBeforeAsync": 500}}}
				break
			}
			if _, word, ok := strings.Cut(p.Text, "SAY "); ok {
				word, _, _ = strings.Cut(word, "\n")
				reply = map[string]any{"text": word}
				break
			}
			if strings.Contains(p.Text, "task-") { // agy's own note that the background command ended
				reply = map[string]any{"text": "AFTER_BACKGROUND"}
			}
		}
	}
	data, _ := json.Marshal(map[string]any{
		"candidates":    []any{map[string]any{"content": map[string]any{"role": "model", "parts": []any{reply}}, "finishReason": "STOP"}},
		"usageMetadata": map[string]any{"promptTokenCount": 50, "candidatesTokenCount": 9, "totalTokenCount": 59},
	})
	w.Header().Set("Content-Type", "text/event-stream")
	fmt.Fprintf(w, "data: %s\r\n\r\n", data)
}

// Opt-in: runs the installed Antigravity CLI in a disposable home and project,
// against a local stand-in for the model and for TaskSquad. Costs nothing and
// needs no sign-in.
func TestAgyLiveTurns(t *testing.T) {
	if os.Getenv("TSQ_AGY_LIVE") != "1" {
		t.Skip("set TSQ_AGY_LIVE=1 for the Antigravity CLI integration test")
	}
	cli, err := exec.LookPath("agy")
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	work, home := filepath.Join(dir, "work"), filepath.Join(dir, "home")
	store := filepath.Join(home, ".gemini", "antigravity-cli")
	os.MkdirAll(work, 0o700)                          //nolint:errcheck
	os.MkdirAll(filepath.Join(store, "cache"), 0o700) //nolint:errcheck
	model := httptest.NewServer(http.HandlerFunc(fakeGemini))
	defer model.Close()
	// A new home would open agy's first-run wizard.
	os.WriteFile(filepath.Join(store, "cache", "onboarding.json"), []byte(`{"consumerOnboardingComplete":true,"enterpriseOnboardingComplete":false,"onboardingComplete":true}`), 0o600) //nolint:errcheck
	os.WriteFile(filepath.Join(store, "settings.json"), []byte(`{"modelProvider":"gemini"}`), 0o600)                                                                                    //nolint:errcheck

	// Isolate tmux from the installed daemon's orphan sweep and user sessions.
	realTmux, err := exec.LookPath("tmux")
	if err != nil {
		t.Fatal(err)
	}
	socket := "tsq-live-" + uuid.NewString()[:8]
	tmuxWrapper := filepath.Join(dir, "tmux")
	os.WriteFile(tmuxWrapper, []byte("#!/bin/sh\nexec "+shellescape.Quote(realTmux)+" -L "+socket+" \"$@\"\n"), 0o700) //nolint:errcheck
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
	oldTmux := tmuxBin
	tmuxBin = tmuxWrapper
	defer func() { tmuxBin = oldTmux }()
	defer exec.Command(realTmux, "-L", socket, "kill-server").Run() //nolint:errcheck

	wrapper := filepath.Join(dir, "agy-live")
	os.WriteFile(wrapper, []byte("#!/bin/sh\nexport HOME="+shellescape.Quote(home)+" GEMINI_API_KEY=fake GOOGLE_GEMINI_BASE_URL="+model.URL+ //nolint:errcheck
		"\nexec "+shellescape.Quote(cli)+" \"$@\"\n"), 0o700)

	keyring.MockInit()
	keyring.Set("tasksquad-daemon", "cli-token", "tsq_cli_local_test")                                        //nolint:errcheck
	keyring.Set("tasksquad-daemon", "cli-token-expiry", time.Now().Add(30*24*time.Hour).Format(time.RFC3339)) //nolint:errcheck
	id := "agy-live-" + uuid.NewString()[:8]
	notifies := make(chan map[string]any, 10)
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		json.NewDecoder(r.Body).Decode(&body) //nolint:errcheck
		switch r.URL.Path {
		case "/daemon/session/open":
			json.NewEncoder(w).Encode(map[string]string{"session_id": id}) //nolint:errcheck
		case "/daemon/session/notify":
			notifies <- body
			fmt.Fprint(w, `{}`)
		default:
			fmt.Fprint(w, `{}`)
		}
	}))
	defer api.Close()
	cfg := &config.Config{}
	cfg.Server.URL = api.URL
	a := New(config.AgentConfig{ID: id, Name: id, Command: wrapper + " --dangerously-skip-permissions", Provider: "agy", WorkDir: work})
	handler := hooks.NewHandler(cfg, []hooks.Agent{a}, nil, nil, "test-hook-token")
	stops := make(chan string, 20)
	hook := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/hooks/stop" {
			body, _ := io.ReadAll(r.Body)
			r.Body = io.NopCloser(strings.NewReader(string(body)))
			stops <- string(body)
		}
		handler.ServeHTTP(w, r)
	}))
	defer hook.Close()
	_, port, _ := net.SplitHostPort(strings.TrimPrefix(hook.URL, "http://"))
	cfg.Hooks.Port, _ = strconv.Atoi(port)
	t.Setenv("TSQ_HOOK_TOKEN", "test-hook-token")

	done := make(chan struct{})
	go func() {
		a.startTask(cfg, map[string]any{"id": id, "subject": "- SAY TSQ_ONE"}, "")
		close(done)
	}()
	defer func() {
		tmux.KillSession("tsq-" + id)
		select {
		case <-done:
		case <-time.After(20 * time.Second):
		}
	}()
	waitMessage := func(want string) {
		t.Helper()
		select {
		case body := <-notifies:
			if body["message"] != want {
				t.Fatalf("got %q, want %s", body["message"], want)
			}
			t.Logf("turn posted: %v", body)
		case <-done:
			t.Fatalf("CLI exited early; mode=%s", a.GetMode())
		case <-time.After(60 * time.Second):
			t.Fatalf("missing %s; terminal: %s", want, tmux.CapturePane("tsq-"+id, 60))
		}
		for deadline := time.Now().Add(5 * time.Second); a.GetMode() != "waiting_input"; time.Sleep(20 * time.Millisecond) {
			if time.Now().After(deadline) {
				t.Fatal("did not pause", a.GetMode())
			}
		}
	}
	waitMessage("TSQ_ONE")
	a.processResponse(cfg, map[string]any{"reply": "SAY TSQ_TWO"})
	waitMessage("TSQ_TWO")

	// The turn ends only once the background command has, with the later reply.
	for len(stops) > 0 {
		<-stops
	}
	a.processResponse(cfg, map[string]any{"reply": "RUN sleep 3"})
	waitMessage("AFTER_BACKGROUND")
	if first := <-stops; !strings.Contains(first, `"fullyIdle":false`) || len(stops) != 1 {
		t.Errorf("expected an ignored stop before the real one: %s (+%d)", first, len(stops))
	}

	a.processResponse(cfg, map[string]any{"close": true})
	select {
	case <-done:
	case <-time.After(20 * time.Second):
		t.Fatal("CLI did not exit")
	}
	if tmux.HasSession("tsq-" + id) {
		t.Error("orphaned tmux session")
	}
}
