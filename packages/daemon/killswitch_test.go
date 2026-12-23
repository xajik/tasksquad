//go:build !windows

package main

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestKillSwitchEndsTheDaemonForGood(t *testing.T) {
	if _, err := exec.LookPath("tmux"); err != nil {
		t.Skip("needs tmux")
	}
	// Short: tmux socket paths are limited to about 100 bytes.
	dir, err := os.MkdirTemp("/tmp", "tsqkill")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	bin := filepath.Join(dir, "tsq")
	build := exec.Command("go", "build", "-o", bin, ".")
	build.Env = append(os.Environ(), "CGO_ENABLED=0")
	if out, err := build.CombinedOutput(); err != nil {
		t.Fatalf("build: %v\n%s", err, out)
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/daemon/heartbeat/batch" {
			w.Write([]byte(`{"agents":[{"agent_id":"one","ok":true,"kill":true,"reset":true,"stop_pulling":true}]}`)) //nolint:errcheck
			return
		}
		http.Error(w, `{"error":"kill_switch"}`, http.StatusForbidden)
	}))
	defer server.Close()

	state := filepath.Join(dir, "state")
	os.Mkdir(state, 0o700) //nolint:errcheck
	token := filepath.Join(state, "sandbox-token")
	os.WriteFile(token, []byte("tsq_box_test"), 0o600) //nolint:errcheck
	path := filepath.Join(state, "config.toml")
	os.WriteFile(path, []byte("[server]\nurl = \""+server.URL+"\"\n[hooks]\nport = 0\n[ui]\nport = 0\n"+ //nolint:errcheck
		"[[agents]]\nid = \"one\"\nname = \"one\"\ncommand = \"true\"\nwork_dir = \""+dir+"\"\n"), 0o600)
	// Run-on-boot, as each OS registers it.
	boot := []string{
		filepath.Join(dir, "Library", "LaunchAgents", "ai.tasksquad.tsq.plist"),
		filepath.Join(dir, ".config", "autostart", "tsq.desktop"),
	}
	for _, file := range boot {
		os.MkdirAll(filepath.Dir(file), 0o700) //nolint:errcheck
		os.WriteFile(file, nil, 0o600)         //nolint:errcheck
	}
	// A systemctl that only records what it is asked.
	fake := filepath.Join(dir, "bin")
	os.Mkdir(fake, 0o700)                                                                                              //nolint:errcheck
	os.WriteFile(filepath.Join(fake, "systemctl"), []byte("#!/bin/sh\necho \"$*\" >> "+dir+"/systemctl.log\n"), 0o700) //nolint:errcheck

	env := append(os.Environ(), "TMUX=", "TMUX_TMPDIR="+dir, "HOME="+dir, "XDG_CONFIG_HOME=", "TSQ_STATE_DIR="+state,
		"TSQ_SANDBOX_TOKEN_FILE="+token, "PATH="+fake+":"+os.Getenv("PATH"))
	tmux := func(args ...string) (string, error) {
		cmd := exec.Command("tmux", args...)
		cmd.Env = env
		out, err := cmd.CombinedOutput()
		return string(out), err
	}
	defer tmux("kill-server") //nolint:errcheck
	for _, name := range []string{"tsq-task", "tsq-portal-1", "tsq-sup-1", "mine"} {
		if out, err := tmux("new-session", "-d", "-s", name, "sleep 300"); err != nil {
			t.Fatalf("tmux: %v %s", err, out)
		}
	}

	cmd := exec.Command(bin, "--config", path)
	cmd.Env = env
	var out strings.Builder
	cmd.Stdout, cmd.Stderr = &out, &out
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("exit: %v\n%s", err, out.String())
		}
	case <-time.After(20 * time.Second):
		cmd.Process.Kill() //nolint:errcheck
		t.Fatalf("still running\n%s", out.String())
	}
	if left, _ := tmux("list-sessions", "-F", "#{session_name}"); strings.TrimSpace(left) != "mine" {
		t.Fatalf("sessions left: %q\n%s", left, out.String())
	}
	if _, err := os.Stat(filepath.Join(state, "killed")); err != nil {
		t.Fatal("no marker for the macOS app")
	}
	left := 0
	for _, file := range boot {
		if _, err := os.Stat(file); err == nil {
			left++
		}
	}
	if left != 1 { // the other OS's file
		t.Fatalf("run-on-boot is still registered\n%s", out.String())
	}
	log, _ := os.ReadFile(filepath.Join(dir, "systemctl.log"))
	want := "disable --now tsq-keepalive.timer\nstop tsq-keepalive.service\ndisable --now tsq-autoupdate.timer\ndisable tsq.service\n--no-block stop tsq.service\n"
	if string(log) != want {
		t.Fatalf("systemctl got:\n%s", log)
	}
}

func TestServiceUnit(t *testing.T) {
	for _, c := range []struct {
		exec, token, cgroup string
		want                service
	}{
		{"7", "", "0::/system.slice/my-tsq.service\n", service{"my-tsq.service", false}},
		{"7", "", "0::/user.slice/user-1000.slice/user@1000.service/app.slice/tsq.service\n", service{"tsq.service", true}},
		// Started by hand inside a terminal that is a service itself.
		{"5", "", "0::/user.slice/user@1000.service/app.slice/terminal.service\n", service{}},
		{"", "/token", "", service{"tsq.service", false}},
		{"", "", "0::/user.slice/session-1.scope\n", service{}},
	} {
		getenv := func(key string) string {
			return map[string]string{"SYSTEMD_EXEC_PID": c.exec, "TSQ_SANDBOX_TOKEN_FILE": c.token}[key]
		}
		read := func(string) ([]byte, error) {
			if c.cgroup == "" {
				return nil, errors.New("none")
			}
			return []byte(c.cgroup), nil
		}
		if got := serviceUnit(7, getenv, read); got != c.want {
			t.Errorf("%+v: got %+v", c, got)
		}
	}
}
