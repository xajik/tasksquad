//go:build darwin

package update

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
)

// stageApp copies the app out of a verified DMG and checks that it is the same
// app, in the expected version, with an intact signature.
func stageApp(ctx context.Context, dmg, dir, installed, version string) (string, error) {
	mount := filepath.Join(dir, "mount")
	if err := os.Mkdir(mount, 0700); err != nil {
		return "", err
	}
	if out, err := exec.CommandContext(ctx, "/usr/bin/hdiutil", "attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount, dmg).CombinedOutput(); err != nil {
		return "", fmt.Errorf("open disk image: %w: %s", err, lastLine(out))
	}
	apps, _ := filepath.Glob(filepath.Join(mount, "*.app"))
	staged := filepath.Join(dir, "new.app")
	var err error
	if len(apps) != 1 {
		err = errors.New("the disk image does not contain exactly one app")
	} else if out, copyErr := exec.CommandContext(ctx, "/usr/bin/ditto", apps[0], staged).CombinedOutput(); copyErr != nil {
		err = fmt.Errorf("copy app: %w: %s", copyErr, lastLine(out))
	}
	// Detach even when ctx is done: RemoveAll must never run on a live mount.
	if exec.Command("/usr/bin/hdiutil", "detach", mount).Run() != nil {
		if out, detachErr := exec.Command("/usr/bin/hdiutil", "detach", "-force", mount).CombinedOutput(); detachErr != nil && err == nil {
			err = fmt.Errorf("close disk image: %w: %s", detachErr, lastLine(out))
		}
	}
	if err != nil {
		return "", err
	}
	return staged, verifyApp(ctx, staged, installed, version)
}

func verifyApp(ctx context.Context, staged, installed, version string) error {
	id, err := plistValue(staged, "CFBundleIdentifier")
	if err != nil {
		return err
	}
	if want, err := plistValue(installed, "CFBundleIdentifier"); err != nil || id != want {
		return fmt.Errorf("the disk image contains a different app (%s)", id)
	}
	if got, err := plistValue(staged, "CFBundleShortVersionString"); err != nil || got != version {
		return fmt.Errorf("expected version %s but the disk image contains %q", version, got)
	}
	args := []string{"--verify", "--deep", "--strict"}
	// Once an install is Developer ID signed, only the same team may replace it.
	if team := teamID(installed); team != "" {
		args = append(args, `-R=anchor apple generic and certificate leaf[subject.OU] = "`+team+`"`)
	}
	if out, err := exec.CommandContext(ctx, "/usr/bin/codesign", append(args, staged)...).CombinedOutput(); err != nil {
		return fmt.Errorf("the new app's signature is not valid: %s", lastLine(out))
	}
	return nil
}

func plistValue(bundle, key string) (string, error) {
	out, err := exec.Command("/usr/libexec/PlistBuddy", "-c", "Print "+key, filepath.Join(bundle, "Contents", "Info.plist")).Output()
	if err != nil {
		return "", fmt.Errorf("read %s from %s: %w", key, bundle, err)
	}
	return strings.TrimSpace(string(out)), nil
}

var teamLine = regexp.MustCompile(`(?m)^TeamIdentifier=([A-Z0-9]{10})$`)

// teamID is "" for an ad-hoc signed app, which has no identity to compare.
func teamID(bundle string) string {
	out, _ := exec.Command("/usr/bin/codesign", "-dv", bundle).CombinedOutput()
	if m := teamLine.FindSubmatch(out); m != nil {
		return string(m[1])
	}
	return ""
}

// AppRunning reports whether the app in this bundle is open.
func AppRunning(bundle string) bool {
	name, err := plistValue(bundle, "CFBundleExecutable")
	if err != nil {
		return false
	}
	out, err := exec.Command("/bin/ps", "-axo", "comm=").Output()
	if err != nil {
		return false
	}
	main := filepath.Join(bundle, "Contents", "MacOS", name)
	for _, line := range strings.Split(string(out), "\n") {
		if strings.TrimSpace(line) == main {
			return true
		}
	}
	return false
}

// relaunchApp opens the bundle again as soon as this process has exited. The
// helper gets its own session: launchd ends a login item's process group with it.
func relaunchApp(bundle string) error {
	cmd := exec.Command("/bin/sh", "-c", `while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open "$2"`,
		"sh", strconv.Itoa(os.Getpid()), bundle)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	return cmd.Start()
}
