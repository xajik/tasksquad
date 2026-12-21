//go:build !windows

package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// One daemon in a sandbox polls for every configured agent on the sandbox's credential.
func TestSandboxRunsSeveralAgents(t *testing.T) {
	dir := t.TempDir()
	bin := filepath.Join(dir, "tsq")
	build := exec.Command("go", "build", "-o", bin, ".")
	build.Env = append(os.Environ(), "CGO_ENABLED=0")
	if out, err := build.CombinedOutput(); err != nil {
		t.Fatalf("build: %v\n%s", err, out)
	}
	support, err := exec.Command(bin, "--sandbox-support").Output()
	if err != nil || string(support) != "agent-token-v1\nself-update-v1\nmulti-agent-v1\n" {
		t.Fatalf("support = %q, %v", support, err)
	}

	polled := make(chan []string, 1)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/daemon/heartbeat/batch" {
			var body struct {
				Agents []struct{ ID string }
			}
			json.NewDecoder(r.Body).Decode(&body) //nolint:errcheck
			ids := []string{r.Header.Get("Authorization")}
			for _, a := range body.Agents {
				ids = append(ids, a.ID)
			}
			select {
			case polled <- ids:
			default:
			}
		}
		w.Write([]byte("{}")) //nolint:errcheck
	}))
	defer server.Close()

	work := filepath.Join(dir, "work")
	state := filepath.Join(dir, "state")
	os.Mkdir(work, 0o700)  //nolint:errcheck
	os.Mkdir(state, 0o700) //nolint:errcheck
	token := filepath.Join(state, "sandbox-token")
	os.WriteFile(token, []byte("tsq_box_test"), 0o600) //nolint:errcheck
	config := "[server]\nurl = \"" + server.URL + "\"\n[hooks]\nport = 0\n[ui]\nport = 0\n"
	for _, id := range []string{"one", "two"} {
		config += "[[agents]]\nid = \"" + id + "\"\nname = \"" + id + "\"\ncommand = \"true\"\nwork_dir = \"" + work + "\"\n"
	}
	path := filepath.Join(state, "config.toml")
	os.WriteFile(path, []byte(config), 0o600) //nolint:errcheck

	cmd := exec.Command(bin, "--config", path)
	// Its own tmux server: the daemon's orphan sweep kills task sessions it doesn't own.
	cmd.Env = append(os.Environ(), "TMUX=", "TMUX_TMPDIR="+dir, "HOME="+dir, "TSQ_STATE_DIR="+state, "TSQ_SANDBOX_TOKEN_FILE="+token)
	var out strings.Builder
	cmd.Stdout, cmd.Stderr = &out, &out
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	stop := func() { cmd.Process.Kill(); cmd.Wait() } //nolint:errcheck
	select {
	case got := <-polled:
		stop()
		if strings.Join(got, " ") != "Bearer tsq_box_test one two" {
			t.Fatalf("polled as %v", got)
		}
	case <-time.After(20 * time.Second):
		stop()
		t.Fatalf("no heartbeat\n%s", out.String())
	}
}
