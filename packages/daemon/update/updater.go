package update

import (
	"archive/tar"
	"archive/zip"
	"bufio"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"time"
)

// Kind is how this copy of tsq was installed, which decides how it is replaced.
type Kind string

const (
	KindBinary   Kind = "binary"   // install.sh or a manual copy: replace the file
	KindApp      Kind = "app"      // TaskSquad.app: replace the bundle from the DMG
	KindHomebrew Kind = "homebrew" // the tsq formula: let brew do it
)

const downloadTimeout = 15 * time.Minute

// Updater updates one installed copy of tsq.
type Updater struct {
	Current string // version of the running build
	Kind    Kind
	// Target is the file or .app bundle that gets replaced, symlinks resolved.
	Target string
	// Executable is the path to start after an update.
	Executable string

	feed   string
	client *http.Client
	goos   string
	goarch string
}

// New describes the running executable.
func New(version string) (*Updater, error) {
	executable, err := os.Executable()
	if err != nil {
		return nil, err
	}
	return newFor(version, executable)
}

func newFor(version, executable string) (*Updater, error) {
	resolved, err := filepath.EvalSymlinks(executable)
	if err != nil {
		return nil, err
	}
	u := &Updater{Current: strings.TrimPrefix(version, "v"), Kind: KindBinary, Target: resolved, Executable: executable,
		feed: feedURL(), client: &http.Client{}, goos: runtime.GOOS, goarch: runtime.GOARCH}
	if prefix, _, ok := strings.Cut(resolved, "/Cellar/"); ok {
		u.Kind = KindHomebrew
		// The versioned Cellar path disappears after an upgrade; opt/ does not.
		u.Executable = filepath.Join(prefix, "opt", "tsq", "bin", "tsq")
	} else if bundle := bundleOf(resolved); bundle != "" {
		u.Kind, u.Target = KindApp, bundle
	}
	return u, nil
}

// Updatable is false for development builds.
func (u *Updater) Updatable() bool {
	_, ok := parseVersion(u.Current)
	return ok
}

// bundleOf returns the .app containing an executable, or "".
func bundleOf(executable string) string {
	macOS := filepath.Dir(executable)
	contents := filepath.Dir(macOS)
	bundle := filepath.Dir(contents)
	if filepath.Base(macOS) == "MacOS" && filepath.Base(contents) == "Contents" && strings.HasSuffix(bundle, ".app") {
		return bundle
	}
	return ""
}

// archiveName and checksumName are the release files this install needs.
func (u *Updater) archiveName(version string) string {
	if u.Kind == KindApp {
		return "TaskSquad-" + version + ".dmg"
	}
	// Must match name_template in .goreleaser.yaml and install.sh.
	osName := map[string]string{"darwin": "Darwin", "linux": "Linux", "windows": "Windows"}[u.goos]
	arch := u.goarch
	if arch == "amd64" {
		arch = "x86_64"
	}
	ext := ".tar.gz"
	if u.goos == "windows" {
		ext = ".zip"
	}
	return "tsq_" + osName + "_" + arch + ext
}

func (u *Updater) checksumName(version string) string {
	if u.Kind == KindApp {
		return u.archiveName(version) + ".sha256"
	}
	return "checksums.txt"
}

// Check returns the newest installable release, or nil when up to date.
func (u *Updater) Check(ctx context.Context) (*Release, error) {
	if !u.Updatable() {
		return nil, ErrDevBuild
	}
	feed, err := u.fetchFeed(ctx)
	if err != nil {
		return nil, err
	}
	return newestRelease(feed, u.Current, func(version string) []string {
		return []string{u.archiveName(version), u.checksumName(version)}
	})
}

// Staged is a downloaded and verified update that has not been installed yet.
type Staged struct {
	u       *Updater
	release *Release
	dir     string // temporary directory beside the target, so renames are atomic
	path    string // the new file or bundle inside dir
	// KeepPrevious keeps the replaced binary beside the target, as Previous,
	// so a version that can't run can be rolled back (see guard.go).
	KeepPrevious bool
	Previous     string
}

// Stage downloads and verifies a release without touching the installed copy.
func (u *Updater) Stage(ctx context.Context, r *Release) (*Staged, error) {
	if u.Kind == KindHomebrew {
		return &Staged{u: u, release: r}, nil
	}
	ctx, cancel := context.WithTimeout(ctx, downloadTimeout)
	defer cancel()
	dir, err := os.MkdirTemp(filepath.Dir(u.Target), ".tasksquad-update-")
	if err != nil {
		return nil, u.notWritable(err)
	}
	s := &Staged{u: u, release: r, dir: dir}
	if err := s.fill(ctx); err != nil {
		s.Discard()
		return nil, err
	}
	return s, nil
}

func (u *Updater) notWritable(err error) error {
	parent := filepath.Dir(u.Target)
	if u.Kind == KindApp {
		return fmt.Errorf("can't write to %s; move TaskSquad to your Applications folder and open it from there: %w", parent, err)
	}
	if errors.Is(err, os.ErrPermission) && u.goos != "windows" {
		return fmt.Errorf("can't write to %s; run: sudo %s update", parent, u.Target)
	}
	return fmt.Errorf("can't write to %s: %w", parent, err)
}

func (s *Staged) fill(ctx context.Context) error {
	u, version := s.u, s.release.Version
	name := u.archiveName(version)
	archive := filepath.Join(s.dir, name)
	if err := u.download(ctx, s.release, name, u.checksumName(version), archive); err != nil {
		return err
	}
	if u.Kind == KindApp {
		path, err := stageApp(ctx, archive, s.dir, u.Target, version)
		if err != nil {
			return err
		}
		s.path = path
	} else {
		s.path = filepath.Join(s.dir, "tsq")
		if u.goos == "windows" {
			s.path += ".exe"
		}
		if err := extractBinary(archive, filepath.Base(s.path), s.path); err != nil {
			return err
		}
		if err := verifyVersion(ctx, s.path, version); err != nil {
			return err
		}
	}
	return os.Remove(archive)
}

// Install replaces the installed copy. The old one is put back on failure.
func (s *Staged) Install(ctx context.Context) error {
	defer s.Discard()
	if s.u.Kind == KindHomebrew {
		return s.u.brewUpgrade(ctx, s.release.Version)
	}
	// Renaming works for a running executable on every OS; on Windows,
	// overwriting or deleting one does not.
	backup := filepath.Join(s.dir, "previous")
	if err := os.Rename(s.u.Target, backup); err != nil {
		return s.u.notWritable(err)
	}
	if err := os.Rename(s.path, s.u.Target); err != nil {
		if undo := os.Rename(backup, s.u.Target); undo != nil {
			s.dir = "" // keep the only remaining copy
			return fmt.Errorf("%w; the previous version is at %s: %v", err, backup, undo)
		}
		return err
	}
	if s.KeepPrevious && s.u.Kind == KindBinary {
		previous := s.u.Target + ".previous"
		if err := os.Rename(backup, previous); err == nil {
			s.Previous = previous
		}
	}
	return nil
}

// Discard removes the downloaded files. It is safe to call more than once.
func (s *Staged) Discard() {
	if s.dir != "" {
		os.RemoveAll(s.dir)
	}
}

func (u *Updater) brewUpgrade(ctx context.Context, version string) error {
	ctx, cancel := context.WithTimeout(ctx, downloadTimeout)
	defer cancel()
	prefix, _, _ := strings.Cut(u.Target, "/Cellar/")
	brew := filepath.Join(prefix, "bin", "brew")
	if out, err := exec.CommandContext(ctx, brew, "update", "--quiet").CombinedOutput(); err != nil {
		return fmt.Errorf("brew update: %w: %s", err, lastLine(out))
	}
	if out, err := exec.CommandContext(ctx, brew, "upgrade", "xajik/tap/tsq").CombinedOutput(); err != nil {
		return fmt.Errorf("brew upgrade: %w: %s", err, lastLine(out))
	}
	if err := verifyVersion(ctx, u.Executable, version); err != nil {
		return fmt.Errorf("Homebrew does not have %s yet, try again later: %w", version, err)
	}
	return nil
}

// download fetches a release file and compares it with the published checksum.
func (u *Updater) download(ctx context.Context, r *Release, name, checksums, destination string) error {
	body, err := u.get(ctx, r.assets[checksums])
	if err != nil {
		return err
	}
	expected, err := findChecksum(io.LimitReader(body, 1<<20), name)
	body.Close()
	if err != nil {
		return err
	}
	if body, err = u.get(ctx, r.assets[name]); err != nil {
		return err
	}
	defer body.Close()
	f, err := os.OpenFile(destination, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	hash := sha256.New()
	_, err = io.Copy(io.MultiWriter(f, hash), body)
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return fmt.Errorf("download %s: %w", name, err)
	}
	if actual := hex.EncodeToString(hash.Sum(nil)); actual != expected {
		return fmt.Errorf("%s does not match its published checksum; nothing was installed", name)
	}
	return nil
}

var sha256Hex = regexp.MustCompile(`^[0-9a-f]{64}$`)

// findChecksum reads "<sha256>  <file>" lines, as shasum writes them.
func findChecksum(r io.Reader, name string) (string, error) {
	scanner := bufio.NewScanner(r)
	for scanner.Scan() {
		fields := strings.Fields(scanner.Text())
		if len(fields) == 2 && strings.TrimPrefix(fields[1], "*") == name {
			if sum := strings.ToLower(fields[0]); sha256Hex.MatchString(sum) {
				return sum, nil
			}
		}
	}
	if err := scanner.Err(); err != nil {
		return "", err
	}
	return "", fmt.Errorf("no valid checksum published for %s", name)
}

// extractBinary copies one top-level file out of a .tar.gz or .zip.
func extractBinary(archive, name, destination string) error {
	if strings.HasSuffix(archive, ".zip") {
		z, err := zip.OpenReader(archive)
		if err != nil {
			return err
		}
		defer z.Close()
		for _, entry := range z.File {
			if entry.Name == name {
				r, err := entry.Open()
				if err != nil {
					return err
				}
				defer r.Close()
				return writeExecutable(r, destination)
			}
		}
		return fmt.Errorf("%s is missing from the release archive", name)
	}
	f, err := os.Open(archive)
	if err != nil {
		return err
	}
	defer f.Close()
	gz, err := gzip.NewReader(f)
	if err != nil {
		return err
	}
	for t := tar.NewReader(gz); ; {
		header, err := t.Next()
		if err == io.EOF {
			return fmt.Errorf("%s is missing from the release archive", name)
		}
		if err != nil {
			return err
		}
		if header.Name == name && header.Typeflag == tar.TypeReg {
			return writeExecutable(t, destination)
		}
	}
}

func writeExecutable(r io.Reader, destination string) error {
	f, err := os.OpenFile(destination, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0755)
	if err != nil {
		return err
	}
	_, err = io.Copy(f, r)
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err == nil {
		err = os.Chmod(destination, 0755) // the umask may have narrowed it
	}
	return err
}

// verifyVersion runs the new executable: it must start on this machine and be
// the version the release claims, or an update could repeat forever.
func verifyVersion(ctx context.Context, executable, version string) error {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, executable, "--version").Output()
	if err != nil {
		return fmt.Errorf("the new version does not start: %w", err)
	}
	got := strings.TrimPrefix(strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(string(out)), "tsq ")), "v")
	if got != version {
		return fmt.Errorf("expected version %s but got %q", version, got)
	}
	return nil
}

func lastLine(out []byte) string {
	lines := strings.Split(strings.TrimSpace(string(out)), "\n")
	return lines[len(lines)-1]
}

// SafePageURL reports whether a release page may be opened in the browser.
func SafePageURL(s string) bool {
	u, err := url.Parse(s)
	return err == nil && u.Scheme == "https" && u.Host == "github.com"
}
