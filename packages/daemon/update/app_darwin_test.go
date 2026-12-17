//go:build darwin

package update

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func run(t *testing.T, name string, args ...string) {
	t.Helper()
	if out, err := exec.Command(name, args...).CombinedOutput(); err != nil {
		t.Fatalf("%s %v: %v: %s", name, args, err, out)
	}
}

func fakeApp(t *testing.T, path, id, version string) {
	t.Helper()
	os.MkdirAll(filepath.Join(path, "Contents", "MacOS"), 0755)
	plist := `<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>` + id +
		`</string><key>CFBundleExecutable</key><string>TaskSquad</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleShortVersionString</key><string>` + version + `</string></dict></plist>`
	os.WriteFile(filepath.Join(path, "Contents", "Info.plist"), []byte(plist), 0644)
	binary, err := os.ReadFile("/usr/bin/true")
	if err != nil {
		t.Fatal(err)
	}
	os.WriteFile(filepath.Join(path, "Contents", "MacOS", "TaskSquad"), binary, 0755)
	run(t, "/usr/bin/codesign", "--force", "--sign", "-", path)
}

func appUpdater(t *testing.T, newID, newVersion string) *Updater {
	t.Helper()
	source := t.TempDir()
	fakeApp(t, filepath.Join(source, "TaskSquad.app"), newID, newVersion)
	dmg := filepath.Join(t.TempDir(), "a.dmg")
	run(t, "/usr/bin/hdiutil", "create", "-quiet", "-volname", "TaskSquadTest", "-srcfolder", source, "-format", "UDZO", dmg)
	data, err := os.ReadFile(dmg)
	if err != nil {
		t.Fatal(err)
	}
	server := feedServer(t, "v1.1.0", map[string][]byte{"TaskSquad-1.1.0.dmg": data, "TaskSquad-1.1.0.dmg.sha256": checksum("TaskSquad-1.1.0.dmg", data)})
	t.Setenv("TSQ_UPDATE_FEED", server.URL+"/feed")
	app := filepath.Join(t.TempDir(), "Renamed.app")
	fakeApp(t, app, "ai.tasksquad.test", "1.0.0")
	u, err := newFor("v1.0.0", filepath.Join(app, "Contents", "MacOS", "TaskSquad"))
	if err != nil {
		t.Fatal(err)
	}
	return u
}

func TestUpdateReplacesApp(t *testing.T) {
	u := appUpdater(t, "ai.tasksquad.test", "1.1.0")
	release, err := u.Check(context.Background())
	if err != nil || release == nil {
		t.Fatalf("Check: %+v, %v", release, err)
	}
	staged, err := u.Stage(context.Background(), release)
	if err != nil {
		t.Fatal(err)
	}
	if err := staged.Install(context.Background()); err != nil {
		t.Fatal(err)
	}
	if v, _ := plistValue(u.Target, "CFBundleShortVersionString"); v != "1.1.0" {
		t.Errorf("installed version %q", v)
	}
	noLeftovers(t, u)
}

func TestAppUpdateRejectsOtherAppOrVersion(t *testing.T) {
	for want, u := range map[string]*Updater{
		"different app":          appUpdater(t, "com.example.other", "1.1.0"),
		"expected version 1.1.0": appUpdater(t, "ai.tasksquad.test", "1.0.9"),
	} {
		r, err := u.Check(context.Background())
		if err != nil {
			// Each updater has its own server; the env only matters at creation.
			t.Fatal(err)
		}
		if _, err := u.Stage(context.Background(), r); err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("err = %v, want %q", err, want)
		}
		noLeftovers(t, u)
	}
}

func TestTeamRequirementSyntax(t *testing.T) {
	// verifyApp pins the team of a signed install with this -R form; make sure
	// codesign reads it as a requirement and not as a file name.
	const system = "/System/Applications/Calculator.app"
	run(t, "/usr/bin/codesign", "--verify", "-R=anchor apple", system)
	if exec.Command("/usr/bin/codesign", "--verify", `-R=anchor apple generic and certificate leaf[subject.OU] = "AAAAAAAAAA"`, system).Run() == nil {
		t.Error("a different team was accepted")
	}
}

// The app must come back by itself after its own process has ended.
func TestRelaunchOpensAppAfterExit(t *testing.T) {
	if bundle := os.Getenv("TSQ_TEST_RELAUNCH"); bundle != "" {
		if err := relaunchApp(bundle); err != nil {
			t.Fatal(err)
		}
		time.Sleep(500 * time.Millisecond)
		if _, err := os.Stat(filepath.Join(filepath.Dir(bundle), "opened")); err == nil {
			t.Error("opened before this process ended")
		}
		return
	}
	dir := t.TempDir()
	bundle := filepath.Join(dir, "Relaunch.app")
	fakeApp(t, bundle, "ai.tasksquad.relaunchtest", "1.0.0")
	marker := filepath.Join(dir, "opened")
	os.WriteFile(filepath.Join(bundle, "Contents", "MacOS", "TaskSquad"), []byte("#!/bin/sh\ntouch '"+marker+"'\n"), 0755)
	run(t, "/usr/bin/codesign", "--force", "--sign", "-", bundle)
	cmd := exec.Command(os.Args[0], "-test.run", "^TestRelaunchOpensAppAfterExit$")
	cmd.Env = append(os.Environ(), "TSQ_TEST_RELAUNCH="+bundle)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	waitFor(t, "the app to open", func() bool { _, err := os.Stat(marker); return err == nil })
}
