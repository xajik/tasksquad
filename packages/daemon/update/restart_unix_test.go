//go:build !windows

package update

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// The restart must keep the PID (terminal, launchd job) and the arguments, and
// start the new file.
func TestRestartReplacesProcessInPlace(t *testing.T) {
	if target := os.Getenv("TSQ_TEST_RESTART"); target != "" {
		u, err := newFor("1.0.0", target)
		if err != nil {
			t.Fatal(err)
		}
		m := NewManager(u, Host{Busy: func() int { return 0 }, Hold: func() func() { return func() {} }}, true)
		m.settle = 0
		m.Check(context.Background())
		os.Args = []string{"tsq", "--config", "a b.toml"}
		m.Install(context.Background())
		t.Fatalf("still the old process: %+v", m.Status())
	}
	name := (&Updater{Kind: KindBinary, goos: runtime.GOOS, goarch: runtime.GOARCH}).archiveName("1.1.0")
	archive := tarball(t, "tsq", []byte("#!/bin/sh\n[ \"$1\" = --version ] && { echo tsq 1.1.0; exit; }\necho \"new pid=$$ args=$1|$2\"\n"))
	u := installed(t, feedServer(t, "v1.1.0", map[string][]byte{name: archive, "checksums.txt": checksum(name, archive)}))
	cmd := exec.Command(os.Args[0], "-test.run", "^TestRestartReplacesProcessInPlace$")
	cmd.Env = append(os.Environ(), "TSQ_TEST_RESTART="+filepath.Clean(u.Target))
	out, err := cmd.CombinedOutput()
	if want := fmt.Sprintf("new pid=%d args=--config|a b.toml", cmd.Process.Pid); err != nil || !strings.Contains(string(out), want) {
		t.Errorf("%v: want %q in:\n%s", err, want, out)
	}
}
