// Package sandboxcmd implements `tsq sandbox verify`: whether a TaskSquad
// sandbox (an Ubuntu VM the macOS app sets up with Lima) has everything it needs.
package sandboxcmd

import (
	"bytes"
	_ "embed"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"runtime"
	"strings"
)

const usage = `usage: tsq sandbox verify [<vm>] [--json] [--verbose]

Checks a sandbox's tools, sign-in and services without changing anything.
Without <vm> it checks this machine: the sandbox when run inside one, or on
a Mac whether it can run sandboxes. With <vm> it checks that sandbox from
the Mac.
`

// searchPath is appended to PATH, so Lima and Homebrew are found from any shell.
const searchPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

// guestEnvironment starts every script in the VM, whoever's shell runs it.
const guestEnvironment = "export HOME=/root PATH=/root/.local/bin:$PATH DEBIAN_FRONTEND=noninteractive PLAYWRIGHT_BROWSERS_PATH=/opt/pw\n"

const repairHint = "To fix this, open Sandboxes in TaskSquad's This Mac window on the Mac."

type check struct {
	Name     string `json:"name"`
	Check    string `json:"check"`
	Optional bool   `json:"optional"`
}

// checksJSON is written from the list the macOS app installs and repairs from
// (SandboxDependencies.swift); see SandboxVerifierTests.swift to update it.
//
//go:embed checks.json
var checksJSON []byte

func loadChecks() (host, guest []check) {
	var all struct{ Host, Guest []check }
	if err := json.Unmarshal(checksJSON, &all); err != nil {
		panic(err)
	}
	return all.Host, all.Guest
}

type result struct {
	Name string `json:"name"`
	// ok, failed, or skipped: an optional tool that isn't set up.
	Status string `json:"status"`
}

type report struct {
	Checks []result `json:"checks"`
	OK     bool     `json:"ok"`
	Target string   `json:"target"`
}

func (r report) names(status string) []string {
	var names []string
	for _, c := range r.Checks {
		if c.Status == status {
			names = append(names, c.Name)
		}
	}
	return names
}

// Run returns 0 when every check passes, 1 when one fails or the checks can't
// run, and 2 for wrong arguments.
func Run(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 || args[0] != "verify" {
		fmt.Fprint(stderr, usage)
		return 2
	}
	flags := flag.NewFlagSet("tsq sandbox verify", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	asJSON := flags.Bool("json", false, "")
	verbose := flags.Bool("verbose", false, "")
	target := ""
	// Flags may come before or after the VM's name.
	for rest := args[1:]; ; rest = flags.Args()[1:] {
		if err := flags.Parse(rest); errors.Is(err, flag.ErrHelp) {
			fmt.Fprint(stdout, usage)
			return 0
		} else if err != nil {
			fmt.Fprintf(stderr, "%v\n%s", err, usage)
			return 2
		}
		if flags.NArg() == 0 {
			break
		}
		if target != "" || flags.Arg(0) == "" {
			fmt.Fprint(stderr, usage)
			return 2
		}
		target = flags.Arg(0)
	}
	host, guest := loadChecks()
	var r report
	var err error
	switch {
	case target != "":
		r, err = verifyVM(target, guest)
	case runtime.GOOS == "darwin":
		r, err = verify("this Mac", host, "", []string{"/bin/bash", "-s"})
	case insideSandbox():
		shell := []string{"/bin/bash", "-s"}
		if os.Geteuid() != 0 {
			// The agent and its files belong to root; Lima's own user may use sudo.
			shell = append([]string{"sudo", "-n", "-H"}, shell...)
		}
		r, err = verify("this sandbox", guest, guestEnvironment, shell)
	default:
		err = errors.New("this machine isn't a TaskSquad sandbox. On the Mac that runs one, use: tsq sandbox verify <vm>")
	}
	if err != nil {
		fmt.Fprintln(stderr, "error:", err)
		return 1
	}
	if *asJSON {
		json.NewEncoder(stdout).Encode(r) //nolint:errcheck
	} else {
		r.print(stdout, *verbose)
		if target == "" && runtime.GOOS == "darwin" {
			listVMs(stdout)
		}
	}
	if !r.OK {
		return 1
	}
	return 0
}

func (r report) print(out io.Writer, verbose bool) {
	failed, skipped := r.names("failed"), r.names("skipped")
	total := len(r.Checks) - len(skipped)
	if r.OK {
		fmt.Fprintf(out, "%s: all %d checks passed.\n", r.Target, total)
	} else {
		fmt.Fprintf(out, "%s: %d of %d checks failed.\n", r.Target, len(failed), total)
	}
	marks := map[string]string{"ok": "✓", "failed": "✗", "skipped": "-"}
	for _, c := range r.Checks {
		if verbose || c.Status == "failed" {
			fmt.Fprintf(out, "  %s %s\n", marks[c.Status], c.Name)
		}
	}
	if len(skipped) > 0 {
		fmt.Fprintf(out, "Optional, not set up: %s\n", strings.Join(skipped, ", "))
	}
	if !r.OK {
		fmt.Fprintln(out, repairHint)
	}
}

// insideSandbox reports whether the app set this machine up, or started to.
func insideSandbox() bool {
	if _, err := os.Stat("/etc/systemd/system/tsq.service.d/sandbox.conf"); err == nil {
		return true
	}
	name, _ := os.Hostname()
	return strings.HasPrefix(name, "lima-tsq-")
}

type vm struct{ name, status string }

// vms lists the sandboxes on this machine, leaving out the user's other Lima VMs.
func vms() ([]vm, error) {
	out, _, err := run([]string{"limactl", "list", "--format", "{{.Name}} {{.Status}}"}, "")
	if err != nil {
		return nil, errors.New("couldn't list the sandboxes on this machine. Run this on the Mac that runs them, with Lima installed")
	}
	var found []vm
	for _, line := range strings.Split(out, "\n") {
		if name, status, ok := strings.Cut(line, " "); ok && strings.HasPrefix(name, "tsq-") {
			found = append(found, vm{name, status})
		}
	}
	return found, nil
}

func listVMs(out io.Writer) {
	found, err := vms()
	if err != nil || len(found) == 0 {
		return
	}
	fmt.Fprintln(out, "\nSandboxes on this Mac:")
	for _, v := range found {
		fmt.Fprintf(out, "  %s  %s\n", v.name, v.status)
	}
	fmt.Fprintln(out, "Check one with: tsq sandbox verify <vm>")
}

func verifyVM(name string, guest []check) (report, error) {
	found, err := vms()
	if err != nil {
		return report{}, err
	}
	var names []string
	for _, v := range found {
		names = append(names, v.name)
		if v.name != name {
			continue
		}
		if v.status != "Running" {
			return report{}, fmt.Errorf("%s isn't running (%s). Start it in TaskSquad, then try again", name, v.status)
		}
		// The checks come from this tsq, so they work whatever tsq the VM has.
		return verify(name, guest, guestEnvironment,
			[]string{"limactl", "shell", "--workdir=/", name, "sudo", "-H", "bash", "-s"})
	}
	if len(names) == 0 {
		return report{}, errors.New("there are no sandboxes on this machine")
	}
	return report{}, fmt.Errorf("no sandbox named %s on this machine. Found: %s", name, strings.Join(names, ", "))
}

// script prints `ok <name>` or `failed <name>` for each check. The checks only
// read, and never see the script on stdin.
func script(checks []check) string {
	var b strings.Builder
	for _, c := range checks {
		fmt.Fprintf(&b, "if (\n%s\n) </dev/null >/dev/null 2>&1; then echo 'ok %s'; else echo 'failed %s'; fi\n", c.Check, c.Name, c.Name)
	}
	return b.String()
}

func verify(target string, checks []check, prefix string, shell []string) (report, error) {
	out, stderr, err := run(append(shell, "-o", "pipefail"), prefix+script(checks))
	r, complete := parse(target, out, checks)
	if err == nil && complete {
		return r, nil
	}
	if stderr = strings.TrimSpace(stderr); stderr != "" {
		return report{}, fmt.Errorf("the checks didn't finish on %s: %s", target, stderr)
	}
	return report{}, fmt.Errorf("the checks didn't finish on %s", target)
}

// parse is incomplete when the script didn't get through every check, so a
// cut-off run never looks healthy.
func parse(target, out string, checks []check) (report, bool) {
	lines := map[string]bool{}
	for _, line := range strings.Split(out, "\n") {
		lines[line] = true
	}
	r := report{Target: target, OK: true}
	for _, c := range checks {
		switch {
		case lines["ok "+c.Name]:
			r.Checks = append(r.Checks, result{c.Name, "ok"})
		case lines["failed "+c.Name] && c.Optional:
			r.Checks = append(r.Checks, result{c.Name, "skipped"})
		case lines["failed "+c.Name]:
			r.Checks = append(r.Checks, result{c.Name, "failed"})
			r.OK = false
		default:
			return report{}, false
		}
	}
	return r, true
}

func run(args []string, input string) (string, string, error) {
	cmd := exec.Command("/usr/bin/env", args...)
	for _, v := range os.Environ() {
		// The app keeps its VMs in Lima's default home.
		if !strings.HasPrefix(v, "LIMA_HOME=") && !strings.HasPrefix(v, "PATH=") {
			cmd.Env = append(cmd.Env, v)
		}
	}
	cmd.Env = append(cmd.Env, "PATH="+strings.TrimPrefix(os.Getenv("PATH")+":"+searchPath, ":"))
	cmd.Dir = "/"
	cmd.Stdin = strings.NewReader(input)
	var out, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &stderr
	err := cmd.Run()
	return out.String(), stderr.String(), err
}
