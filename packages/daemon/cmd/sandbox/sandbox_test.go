package sandboxcmd

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// fakeLima answers like limactl: two sandboxes and another VM; `shell` runs
// guest in place of the checks it gets on stdin.
func fakeLima(t *testing.T, guest string) string {
	t.Helper()
	dir := t.TempDir()
	script := "#!/bin/bash\nif [ \"$1\" = list ]; then printf 'default Running\\ntsq-one Running\\ntsq-two Stopped\\n'; exit; fi\n" +
		"echo \"$@\" > " + dir + "/args\ncat > " + dir + "/stdin\n" + guest + "\n"
	if err := os.WriteFile(filepath.Join(dir, "limactl"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+":"+os.Getenv("PATH"))
	return dir
}

func verifyArgs(args ...string) (int, string, string) {
	var out, stderr bytes.Buffer
	code := Run(append([]string{"verify"}, args...), &out, &stderr)
	return code, out.String(), stderr.String()
}

const allPass = `sed -n "s/.*then echo '\(ok [^']*\)'.*/\1/p" "$(dirname "$0")/stdin"`

func TestVerifyVM(t *testing.T) {
	dir := fakeLima(t, allPass)
	code, out, stderr := verifyArgs("tsq-one")
	if code != 0 || !strings.HasPrefix(out, "tsq-one: all ") {
		t.Fatal(code, out, stderr)
	}
	args, _ := os.ReadFile(dir + "/args")
	if string(args) != "shell --workdir=/ tsq-one sudo -H bash -s -o pipefail\n" {
		t.Fatalf("args %q", args)
	}

	fakeLima(t, allPass+` | sed -e 's/^ok rtk$/failed rtk/' -e 's/^ok GitHub/failed GitHub/'`)
	code, out, _ = verifyArgs("tsq-one")
	if code != 1 || !strings.Contains(out, ": 1 of ") || !strings.Contains(out, "\n  ✗ rtk\nOptional, not set up: GitHub SSH key\n") {
		t.Fatal(code, out)
	}
	// Flags work after the name too.
	code, out, _ = verifyArgs("tsq-one", "--json")
	if code != 1 || !strings.Contains(out, `{"name":"rtk","status":"failed"}`) || !strings.HasSuffix(out, "\"ok\":false,\"target\":\"tsq-one\"}\n") {
		t.Fatal(code, out)
	}
}

func TestVerifyVMErrors(t *testing.T) {
	fakeLima(t, "echo 'ok Ubuntu 24.04'; echo 'connection lost' >&2")
	for _, c := range []struct{ name, want string }{
		{"tsq-one", "didn't finish on tsq-one: connection lost"}, // cut off, though it exited 0
		{"tsq-two", "tsq-two isn't running (Stopped)"},
		{"default", "Found: tsq-one, tsq-two"}, // not ours, so never entered
	} {
		code, out, stderr := verifyArgs(c.name)
		if code != 1 || out != "" || !strings.Contains(stderr, c.want) {
			t.Error(c.name, code, out, stderr)
		}
	}
}

func TestUsage(t *testing.T) {
	for _, args := range [][]string{{"a", "b"}, {"--bogus"}, {""}} {
		if code, _, stderr := verifyArgs(args...); code != 2 || !strings.Contains(stderr, "usage: tsq sandbox verify") {
			t.Error(args, code, stderr)
		}
	}
	if code := Run(nil, &bytes.Buffer{}, &bytes.Buffer{}); code != 2 {
		t.Error(code)
	}
}

// One bad quote would break the whole script, not just its own check.
func TestEveryCheckReportsAResult(t *testing.T) {
	host, guest := loadChecks()
	if len(host) == 0 || len(guest) < 50 {
		t.Fatal(len(host), len(guest))
	}
	stubbed := make([]check, len(guest))
	for i, c := range guest {
		stubbed[i] = check{Name: c.Name, Check: "exit 1\n" + c.Check, Optional: c.Optional}
	}
	out, stderr, err := run([]string{"/bin/bash", "-s"}, script(stubbed))
	if r, complete := parse("x", out, stubbed); err != nil || !complete || r.OK || stderr != "" {
		t.Fatal(err, complete, stderr)
	}
}
