package hookscmd

import (
	"archive/zip"
	"bytes"
	"encoding/base64"
	"errors"
	"flag"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"

	"net/http"

	"github.com/tasksquad/daemon/agentctx"
	"github.com/tasksquad/daemon/api"
	"github.com/tasksquad/daemon/auth"
	"github.com/tasksquad/daemon/cmd/agentclient"
	"github.com/tasksquad/daemon/config"
)

// The worker stores at most 1 MB of files per skill. These bounds only stop an
// obviously wrong path early; the worker reports the exact limits.
const (
	maxSkillFolderBytes  = 4 << 20
	maxSkillArchiveBytes = 5 << 19 // 2.5 MiB, under the agent API's 4 MiB body once in base64
)

// skillArchive returns the .zip for path: the file itself, or a folder packed with
// its SKILL.md at the top. Hidden files are left out.
func skillArchive(path string) ([]byte, error) {
	root, err := filepath.EvalSymlinks(path)
	if err != nil {
		return nil, err
	}
	info, err := os.Stat(root)
	if err != nil {
		return nil, err
	}
	if !info.IsDir() {
		if ext := strings.ToLower(filepath.Ext(path)); ext != ".zip" && ext != ".skill" {
			return nil, fmt.Errorf("%s is not a folder or a .zip file (for a single SKILL.md use --file)", path)
		}
		if info.Size() > maxSkillArchiveBytes {
			return nil, errors.New("the archive is too large: skill files can total at most 1 MB")
		}
		return os.ReadFile(root)
	}
	// Checked first, so a wrong folder is never uploaded.
	if _, err := os.Stat(filepath.Join(root, "SKILL.md")); err != nil {
		return nil, fmt.Errorf("no SKILL.md in %s", path)
	}

	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	total := 0
	err = filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil || p == root {
			return err
		}
		if strings.HasPrefix(d.Name(), ".") {
			if d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if d.IsDir() {
			return nil
		}
		rel, err := filepath.Rel(root, p)
		if err != nil {
			return err
		}
		if !d.Type().IsRegular() {
			return fmt.Errorf("%s is not a regular file: replace links with the files they point to", rel)
		}
		fi, err := d.Info()
		if err != nil {
			return err
		}
		if total += int(fi.Size()); total > maxSkillFolderBytes {
			return errors.New("the folder is too large: skill files can total at most 1 MB")
		}
		data, err := os.ReadFile(p)
		if err != nil {
			return err
		}
		w, err := zw.Create(filepath.ToSlash(rel))
		if err == nil {
			_, err = w.Write(data)
		}
		return err
	})
	if err != nil {
		return nil, err
	}
	if err := zw.Close(); err != nil {
		return nil, err
	}
	if buf.Len() > maxSkillArchiveBytes {
		return nil, errors.New("the folder is too large: skill files can total at most 1 MB")
	}
	return buf.Bytes(), nil
}

// runSkillPushArchive uploads a whole skill in one request. Pushing the same name
// again replaces the skill, including files that are no longer in the archive.
func runSkillPushArchive(path string, args []string) error {
	flags := flag.NewFlagSet("skill push", flag.ExitOnError)
	name := flags.String("name", "", "skill name (default: from SKILL.md)")
	description := flags.String("description", "", "one-line description (default: from SKILL.md)")
	flags.Parse(args) //nolint:errcheck

	data, err := skillArchive(path)
	if err != nil {
		agentclient.Fail(err)
	}
	payload := map[string]any{"archive": base64.StdEncoding.EncodeToString(data)}
	if *name != "" {
		payload["name"] = *name
	}
	if *description != "" {
		payload["description"] = *description
	}

	var resp map[string]any
	if agentclient.InSession() {
		resp, err = agentclient.Call(http.MethodPost, "/agent/skills", payload)
	} else {
		resp, err = pushSkillFromTerminal(payload)
	}
	if err != nil {
		agentclient.Fail(err)
	}
	fmt.Printf("Pushed %s version %s (%s files besides SKILL.md)\n",
		agentclient.Str(resp, "name"), agentclient.Str(resp, "version"), agentclient.Str(resp, "file_count"))
	return nil
}

// pushSkillFromTerminal sends the skill to the project of the agent whose work_dir
// holds the current directory, as `tsq memory push --scope global` does.
func pushSkillFromTerminal(payload map[string]any) (map[string]any, error) {
	cfg, err := config.Load(config.DefaultPath())
	if err != nil {
		return nil, fmt.Errorf("loading config: %w", err)
	}
	workDir, _ := os.Getwd()
	agentID := agentctx.CurrentAgentID(cfg, workDir)
	if agentID == "" {
		return nil, errors.New("run this from a configured agent's work_dir, so the skill goes to that agent's project")
	}
	token, err := auth.GetToken(cfg.Firebase.APIKey, cfg.Server.URL)
	if err != nil {
		return nil, fmt.Errorf("auth: %w", err)
	}
	return api.Post(cfg, token, agentID, "/daemon/skills", payload)
}
