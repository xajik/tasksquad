package update

import (
	"archive/tar"
	"archive/zip"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// feedServer publishes one release whose files are served from memory.
func feedServer(t *testing.T, tag string, files map[string][]byte) *httptest.Server {
	t.Helper()
	mux := http.NewServeMux()
	server := httptest.NewServer(mux)
	t.Cleanup(server.Close)
	var assets []map[string]string
	for name, data := range files {
		mux.HandleFunc("/"+name, func(w http.ResponseWriter, _ *http.Request) { w.Write(data) })
		assets = append(assets, map[string]string{"name": name, "browser_download_url": server.URL + "/" + name})
	}
	mux.HandleFunc("/feed", func(w http.ResponseWriter, _ *http.Request) {
		json.NewEncoder(w).Encode([]map[string]any{{"tag_name": tag, "assets": assets, "html_url": "https://github.com/xajik/tasksquad/releases/tag/" + tag}})
	})
	return server
}

func script(version string) []byte { return []byte("#!/bin/sh\necho tsq " + version + "\n") }

func tarball(t *testing.T, name string, data []byte) []byte {
	t.Helper()
	var b bytes.Buffer
	gz := gzip.NewWriter(&b)
	w := tar.NewWriter(gz)
	if err := w.WriteHeader(&tar.Header{Name: name, Mode: 0755, Size: int64(len(data)), Typeflag: tar.TypeReg}); err != nil {
		t.Fatal(err)
	}
	w.Write(data)
	w.Close()
	gz.Close()
	return b.Bytes()
}

func checksum(name string, data []byte) []byte {
	sum := sha256.Sum256(data)
	return []byte(hex.EncodeToString(sum[:]) + "  " + name + "\n")
}

// installed makes a fake installed tsq and an updater pointed at server.
func installed(t *testing.T, server *httptest.Server) *Updater {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("uses shell scripts as executables")
	}
	path := filepath.Join(t.TempDir(), "tsq")
	if err := os.WriteFile(path, script("1.0.0"), 0755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("TSQ_UPDATE_FEED", server.URL+"/feed")
	u, err := newFor("v1.0.0", path)
	if err != nil {
		t.Fatal(err)
	}
	return u
}

func binaryRelease(t *testing.T, claimed, actual string) *httptest.Server {
	name := (&Updater{Kind: KindBinary, goos: runtime.GOOS, goarch: runtime.GOARCH}).archiveName(claimed)
	archive := tarball(t, "tsq", script(actual))
	return feedServer(t, "v"+claimed, map[string][]byte{name: archive, "checksums.txt": checksum(name, archive)})
}

func noLeftovers(t *testing.T, u *Updater) {
	t.Helper()
	if left, _ := filepath.Glob(filepath.Join(filepath.Dir(u.Target), ".tasksquad-update-*")); len(left) > 0 {
		t.Errorf("temporary files left behind: %v", left)
	}
}

func TestNewestReleaseSelection(t *testing.T) {
	release := func(tag string, assets ...string) feedRelease {
		r := feedRelease{Tag: tag}
		for _, a := range assets {
			r.Assets = append(r.Assets, struct {
				Name string `json:"name"`
				URL  string `json:"browser_download_url"`
			}{a, "https://example.invalid/" + a})
		}
		return r
	}
	draft, pre := release("v9.0.0", "f"), release("v8.0.0", "f")
	draft.Draft, pre.Prerelease = true, true
	feed := []feedRelease{draft, pre, release("macos-v7.0.0", "f"), release("7.0.0", "f"), release("v1.11.0"),
		release("v1.9.0", "f"), release("v1.10.0", "f"), release("nightly", "f")}
	needed := func(string) []string { return []string{"f"} }

	got, err := newestRelease(feed, "1.2.0", needed)
	if err != nil || got == nil || got.Version != "1.10.0" {
		t.Fatalf("got %+v, %v; want 1.10.0 (numeric order, newest release with the needed file)", got, err)
	}
	for _, current := range []string{"1.10.0", "v1.10.0", "2.0.0"} {
		if got, err := newestRelease(feed, current, needed); err != nil || got != nil {
			t.Errorf("current %s: got %+v, %v; want no update", current, got, err)
		}
	}
	for _, current := range []string{"dev", "1.2.0-next", ""} {
		if _, err := newestRelease(feed, current, needed); !errors.Is(err, ErrDevBuild) {
			t.Errorf("current %q: err = %v, want ErrDevBuild", current, err)
		}
	}
}

func TestInstallKindAndFileNames(t *testing.T) {
	root, _ := filepath.EvalSymlinks(t.TempDir())
	put := func(path string) string {
		path = filepath.Join(root, path)
		os.MkdirAll(filepath.Dir(path), 0755)
		os.WriteFile(path, nil, 0755)
		return path
	}
	brew, err := newFor("1.0.0", put("brew/Cellar/tsq/1.0.0/bin/tsq"))
	if err != nil || brew.Kind != KindHomebrew || brew.Executable != filepath.Join(root, "brew/opt/tsq/bin/tsq") {
		t.Errorf("formula install: %+v, %v", brew, err)
	}
	app, err := newFor("1.0.0", put("TaskSquad.app/Contents/MacOS/TaskSquad"))
	if err != nil || app.Kind != KindApp || app.Target != filepath.Join(root, "TaskSquad.app") || app.archiveName("1.2.3") != "TaskSquad-1.2.3.dmg" {
		t.Errorf("app install: %+v, %v", app, err)
	}
	for _, c := range [][3]string{{"darwin", "arm64", "tsq_Darwin_arm64.tar.gz"}, {"linux", "amd64", "tsq_Linux_x86_64.tar.gz"}, {"windows", "amd64", "tsq_Windows_x86_64.zip"}} {
		if got := (&Updater{Kind: KindBinary, goos: c[0], goarch: c[1]}).archiveName("1.2.3"); got != c[2] {
			t.Errorf("%s/%s: %s, want %s", c[0], c[1], got, c[2])
		}
	}
}

func TestUpdateReplacesBinaryThroughSymlink(t *testing.T) {
	u := installed(t, binaryRelease(t, "1.1.0", "1.1.0"))
	link := filepath.Join(t.TempDir(), "tsq")
	if err := os.Symlink(u.Target, link); err != nil {
		t.Fatal(err)
	}
	u, err := newFor("1.0.0", link)
	if err != nil {
		t.Fatal(err)
	}
	release, err := u.Check(context.Background())
	if err != nil || release == nil || release.Version != "1.1.0" {
		t.Fatalf("Check: %+v, %v", release, err)
	}
	staged, err := u.Stage(context.Background(), release)
	if err != nil {
		t.Fatal(err)
	}
	if err := verifyVersion(context.Background(), u.Target, "1.0.0"); err != nil {
		t.Errorf("staging must not change the installed copy: %v", err)
	}
	if err := staged.Install(context.Background()); err != nil {
		t.Fatal(err)
	}
	if err := verifyVersion(context.Background(), link, "1.1.0"); err != nil {
		t.Error(err)
	}
	if info, _ := os.Lstat(link); info.Mode()&os.ModeSymlink == 0 {
		t.Error("the symlink was replaced instead of its target")
	}
	noLeftovers(t, u)
}

func TestRejectedDownloadsLeaveInstallUntouched(t *testing.T) {
	name := (&Updater{Kind: KindBinary, goos: runtime.GOOS, goarch: runtime.GOARCH}).archiveName("")
	good := tarball(t, "tsq", script("1.1.0"))
	noBinary := tarball(t, "README", []byte("x"))
	for label, c := range map[string]struct {
		server *httptest.Server
		want   string
	}{
		"tampered":       {feedServer(t, "v1.1.0", map[string][]byte{name: append(bytes.Clone(good), 0), "checksums.txt": checksum(name, good)}), "checksum"},
		"no checksum":    {feedServer(t, "v1.1.0", map[string][]byte{name: good, "checksums.txt": checksum("other", good)}), "no valid checksum"},
		"wrong version":  {binaryRelease(t, "1.1.0", "1.0.5"), "expected version 1.1.0"},
		"missing binary": {feedServer(t, "v1.1.0", map[string][]byte{name: noBinary, "checksums.txt": checksum(name, noBinary)}), "missing from the release"},
	} {
		t.Run(label, func(t *testing.T) {
			u := installed(t, c.server)
			release, err := u.Check(context.Background())
			if err != nil || release == nil {
				t.Fatalf("Check: %+v, %v", release, err)
			}
			if _, err := u.Stage(context.Background(), release); err == nil || !strings.Contains(err.Error(), c.want) {
				t.Errorf("err = %v, want %q", err, c.want)
			}
			if err := verifyVersion(context.Background(), u.Target, "1.0.0"); err != nil {
				t.Error(err)
			}
			noLeftovers(t, u)
		})
	}
}

func TestInsecureDownloadRefused(t *testing.T) {
	u := &Updater{feed: DefaultFeed, client: &http.Client{}}
	if _, err := u.get(context.Background(), "http://example.invalid/tsq"); err == nil || !strings.Contains(err.Error(), "insecure") {
		t.Errorf("err = %v", err)
	}
}

func TestUnwritableDirectoryExplainsSudo(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can write everywhere")
	}
	u := installed(t, binaryRelease(t, "1.1.0", "1.1.0"))
	release, _ := u.Check(context.Background())
	dir := filepath.Dir(u.Target)
	os.Chmod(dir, 0555)
	defer os.Chmod(dir, 0755)
	if _, err := u.Stage(context.Background(), release); err == nil || !strings.Contains(err.Error(), "sudo "+u.Target+" update") {
		t.Errorf("err = %v", err)
	}
}

func TestFailedSwapRestoresPreviousVersion(t *testing.T) {
	u := installed(t, binaryRelease(t, "1.1.0", "1.1.0"))
	release, _ := u.Check(context.Background())
	staged, err := u.Stage(context.Background(), release)
	if err != nil {
		t.Fatal(err)
	}
	os.Remove(staged.path)
	if err := staged.Install(context.Background()); err == nil {
		t.Fatal("expected an error")
	}
	if err := verifyVersion(context.Background(), u.Target, "1.0.0"); err != nil {
		t.Error(err)
	}
}

func TestExtractFromZip(t *testing.T) {
	dir := t.TempDir()
	archive := filepath.Join(dir, "a.zip")
	f, _ := os.Create(archive)
	z := zip.NewWriter(f)
	w, _ := z.Create("tsq.exe")
	w.Write([]byte("binary"))
	z.Close()
	f.Close()
	out := filepath.Join(dir, "tsq.exe")
	if err := extractBinary(archive, "tsq.exe", out); err != nil {
		t.Fatal(err)
	}
	if data, _ := os.ReadFile(out); string(data) != "binary" {
		t.Errorf("got %q", data)
	}
}

// testManager runs updates without real delays or a real restart.
func testManager(u *Updater, busy *atomic.Int32, held, restarts *atomic.Int32) *Manager {
	m := NewManager(u, Host{
		Busy: func() int { return int(busy.Load()) },
		Hold: func() func() { held.Add(1); return func() { held.Add(-1) } },
	}, false)
	m.waitPoll, m.settle = time.Millisecond, time.Millisecond
	m.restart = func() error { restarts.Add(1); return nil }
	return m
}

func waitFor(t *testing.T, what string, ok func() bool) {
	t.Helper()
	for deadline := time.Now().Add(10 * time.Second); !ok(); time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("timed out waiting for " + what)
		}
	}
}

func TestManagerWaitsForRunningTasks(t *testing.T) {
	var busy, held, restarts atomic.Int32
	u := installed(t, binaryRelease(t, "1.1.0", "1.1.0"))
	m := testManager(u, &busy, &held, &restarts)
	busy.Store(2)
	m.Check(context.Background())
	if s := m.Status(); s.State != StateAvailable || s.Latest != "1.1.0" || s.PageURL == "" {
		t.Fatalf("after check: %+v", s)
	}
	go m.Install(context.Background())
	waitFor(t, "waiting state", func() bool { s := m.Status(); return s.State == StateWaiting && s.Busy == 2 })
	time.Sleep(20 * time.Millisecond)
	if held.Load() != 0 || restarts.Load() != 0 {
		t.Errorf("held=%d restarts=%d while tasks run; new tasks must keep starting", held.Load(), restarts.Load())
	}
	if err := verifyVersion(context.Background(), u.Target, "1.0.0"); err != nil {
		t.Error(err)
	}
	busy.Store(0)
	waitFor(t, "restart", func() bool { return restarts.Load() == 1 })
	if err := verifyVersion(context.Background(), u.Target, "1.1.0"); err != nil {
		t.Error(err)
	}
}

func TestManagerFailureResumesTasksAndCanRetry(t *testing.T) {
	var busy, held, restarts atomic.Int32
	server := binaryRelease(t, "1.1.0", "1.1.0")
	u := installed(t, server)
	m := testManager(u, &busy, &held, &restarts)
	m.Check(context.Background())
	target := u.Target
	u.Target = filepath.Join(filepath.Dir(target), "gone") // the swap fails
	m.Install(context.Background())
	if s := m.Status(); s.State != StateFailed || s.Error == "" {
		t.Fatalf("status %+v", s)
	}
	if held.Load() != 0 || restarts.Load() != 0 {
		t.Errorf("held=%d restarts=%d after a failure", held.Load(), restarts.Load())
	}
	u.Target = target
	m.Install(context.Background())
	if restarts.Load() != 1 {
		t.Errorf("retry did not finish: %+v", m.Status())
	}
}

func TestManagerKeepsRunningWhenRestartFails(t *testing.T) {
	var busy, held, restarts atomic.Int32
	m := testManager(installed(t, binaryRelease(t, "1.1.0", "1.1.0")), &busy, &held, &restarts)
	m.restart = func() error { return fmt.Errorf("no") }
	m.Check(context.Background())
	m.Install(context.Background())
	if s := m.Status(); s.State != StateInstalled || held.Load() != 0 {
		t.Errorf("status %+v held %d", s, held.Load())
	}
}

func TestManagerRecordsTheUpdateAndSkipsOneThatWasRolledBack(t *testing.T) {
	var busy, held, restarts atomic.Int32
	u := installed(t, binaryRelease(t, "1.1.0", "1.1.0"))
	m := testManager(u, &busy, &held, &restarts)
	m.host.GuardDir = t.TempDir()
	m.Check(context.Background())
	m.Install(context.Background())
	rec, ok := readGuard(m.host.GuardDir)
	if !ok || rec.Version != "1.1.0" || rec.Previous != "1.0.0" || rec.Target != u.Target {
		t.Fatalf("record %+v %v", rec, ok)
	}
	if err := verifyVersion(context.Background(), rec.Backup, "1.0.0"); err != nil {
		t.Fatalf("backup: %v", err)
	}

	rec.RolledBack = true
	writeGuard(m.host.GuardDir, rec)
	m2 := testManager(u, &busy, &held, &restarts)
	m2.host.GuardDir = m.host.GuardDir
	m2.Check(context.Background())
	if s := m2.Status(); s.State != StateIdle || s.Latest != "" {
		t.Fatalf("a rolled-back version was offered again: %+v", s)
	}
}
