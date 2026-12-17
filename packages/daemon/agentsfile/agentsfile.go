// Package agentsfile makes sure the root of every agent's work directory has an
// AGENTS.md that tells the agent which tsq commands it can use.
package agentsfile

import (
	"bytes"
	"crypto/sha256"
	_ "embed"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"unicode/utf8"

	"github.com/tasksquad/daemon/config"
	"github.com/tasksquad/daemon/logger"
)

// FileName is the instructions file reviewed in each work directory.
const FileName = "AGENTS.md"

// block is the managed section, markers included. AgentsFile.swift carries the
// same text; its golden test fails when the two drift.
//
//go:embed block.md
var block []byte

var (
	beginMarker = []byte("<!-- BEGIN TASKSQUAD")
	endMarker   = []byte("<!-- END TASKSQUAD -->")
)

// EnsureAll reviews AGENTS.md in the work directory of every configured agent.
// Agents only reach the daemon through config.toml, which is read at startup, so
// calling this at startup covers every way of adding one.
//
// The block is added once per agent: each reviewed agent ID is recorded, so a
// block the user deleted stays deleted until another agent is added there.
func EnsureAll(agents []config.AgentConfig) {
	ids := map[string][]string{}
	var dirs []string
	for _, a := range agents {
		if a.WorkDir == "" {
			continue
		}
		if ids[a.WorkDir] == nil {
			dirs = append(dirs, a.WorkDir)
		}
		ids[a.WorkDir] = append(ids[a.WorkDir], a.ID)
	}
	for _, dir := range dirs {
		reviewed := loadReviewed(dir)
		isNew := false
		for _, id := range ids[dir] {
			if !reviewed[id] {
				reviewed[id] = true
				isNew = true
			}
		}
		action, err := Ensure(dir, isNew)
		if err != nil {
			// Not recorded, so the next start tries again.
			logger.Warn(fmt.Sprintf("[agents-file] %s: %v", dir, err))
			continue
		}
		if action != "" {
			logger.Info(fmt.Sprintf("[agents-file] %s %s", action, filepath.Join(dir, FileName)))
		}
		if isNew {
			if err := saveReviewed(dir, reviewed); err != nil {
				logger.Warn(fmt.Sprintf("[agents-file] %s: %v", dir, err))
			}
		}
	}
}

// Ensure brings workDir/AGENTS.md up to date and returns what it did: "Created",
// "Appended to", "Updated", or "" for nothing. An existing managed block is always
// refreshed; a missing one is only added when add is set. Text outside the block
// is never changed.
func Ensure(workDir string, add bool) (string, error) {
	root, err := filepath.EvalSymlinks(workDir)
	if err != nil {
		return "", err
	}
	path := filepath.Join(root, FileName)
	mode := os.FileMode(0644)
	if _, err := os.Lstat(path); os.IsNotExist(err) {
		if !add {
			return "", nil
		}
		return "Created", write(path, append([]byte("# AGENTS.md\n\n"), block...), mode)
	} else if err != nil {
		return "", err
	}

	// AGENTS.md is often a link to CLAUDE.md. Write through it, but never to a file
	// outside the work directory: a cloned repository controls where it points.
	if path, err = filepath.EvalSymlinks(path); err != nil {
		return "", err
	}
	if !strings.HasPrefix(path, strings.TrimSuffix(root, "/")+string(filepath.Separator)) {
		return "", fmt.Errorf("%s links outside the work directory; left unchanged", FileName)
	}
	info, err := os.Stat(path)
	if err != nil {
		return "", err
	}
	if !info.Mode().IsRegular() {
		return "", fmt.Errorf("%s is not a regular file; left unchanged", FileName)
	}
	old, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	if !utf8.Valid(old) {
		return "", fmt.Errorf("%s is not UTF-8; left unchanged", FileName)
	}
	data, action := merge(old, add)
	if action == "" {
		return "", nil
	}
	return action, write(path, data, info.Mode().Perm())
}

// merge returns the new contents and the action taken, or "" when nothing changes.
func merge(old []byte, add bool) ([]byte, string) {
	if start := bytes.Index(old, beginMarker); start >= 0 {
		length := bytes.Index(old[start:], endMarker)
		if length < 0 {
			return nil, "" // half a block: the user edited it, so leave it alone
		}
		end := start + length + len(endMarker)
		body := bytes.TrimSuffix(block, []byte("\n"))
		if bytes.Equal(old[start:end], body) {
			return nil, ""
		}
		return bytes.Join([][]byte{old[:start], body, old[end:]}, nil), "Updated"
	}
	if !add {
		return nil, ""
	}
	separator := "\n\n"
	if len(old) == 0 {
		separator = ""
	} else if bytes.HasSuffix(old, []byte("\n")) {
		separator = "\n"
	}
	return bytes.Join([][]byte{old, []byte(separator), block}, nil), "Appended to"
}

// write replaces path atomically so a CLI starting now reads a complete file.
func write(path string, data []byte, mode os.FileMode) error {
	f, err := os.CreateTemp(filepath.Dir(path), ".tsq-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if _, err = f.Write(data); err == nil {
		err = f.Chmod(mode)
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	return os.Rename(f.Name(), path)
}

// reviewedPath holds the JSON list of agent IDs already reviewed for workDir. Both
// daemons share it.
func reviewedPath(workDir string) string {
	sum := sha256.Sum256([]byte(workDir))
	return filepath.Join(config.DefaultDir(), fmt.Sprintf("agents-file-%x.json", sum[:8]))
}

func loadReviewed(workDir string) map[string]bool {
	reviewed := map[string]bool{}
	var ids []string
	if data, err := os.ReadFile(reviewedPath(workDir)); err == nil {
		json.Unmarshal(data, &ids) //nolint:errcheck // unreadable means nothing reviewed yet
	}
	for _, id := range ids {
		reviewed[id] = true
	}
	return reviewed
}

func saveReviewed(workDir string, reviewed map[string]bool) error {
	ids := make([]string, 0, len(reviewed))
	for id := range reviewed {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	data, err := json.Marshal(ids)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(config.DefaultDir(), 0700); err != nil {
		return err
	}
	return write(reviewedPath(workDir), data, 0600)
}
