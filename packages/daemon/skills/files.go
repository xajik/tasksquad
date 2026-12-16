package skills

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"github.com/tasksquad/daemon/harness"
)

// A skill may bundle files next to SKILL.md: scripts/, references/, assets/ or any
// other nested path (agentskills.io layout, shared by Claude and Codex). They are
// installed verbatim into every copy of the skill directory.

// skillFile is one bundled file, decoded from the server's JSON.
type skillFile struct {
	Path       string
	Data       []byte
	Executable bool
}

// trackedFile and trackedSkill record what the sync wrote, so that a later sync can
// spot local edits and remove exactly its own files. tsq-core reads the same JSON.
type trackedFile struct {
	SHA256     string `json:"sha256"`
	Executable bool   `json:"executable"`
}

type trackedSkill struct {
	Etag  string                 `json:"etag"`
	Files map[string]trackedFile `json:"files"`
}

// fileManifest maps skill name to its installed files. It lives beside the skills lock
// rather than in it: older daemons parse the lock as a flat name-to-etag map.
type fileManifest map[string]trackedSkill

var fileSegmentRE = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9._-]{0,99}$`)

// validFilePath reports whether a server-provided path is safe to join to a skill
// directory. Same rule as validSkillFilePath in packages/worker/src/skill-files.ts.
func validFilePath(path string) bool {
	segments := strings.Split(path, "/")
	if len(path) > 200 || len(segments) > 8 {
		return false
	}
	for _, s := range segments {
		if !fileSegmentRE.MatchString(s) {
			return false
		}
	}
	return !strings.EqualFold(segments[len(segments)-1], "SKILL.md")
}

// parseFiles decodes the "files" array of a skill response. One bad entry rejects the
// whole bundle, so a skill is never installed with some of its files missing.
func parseFiles(raw any) ([]skillFile, error) {
	items, _ := raw.([]any)
	files := make([]skillFile, 0, len(items))
	for _, item := range items {
		m, _ := item.(map[string]any)
		path, _ := m["path"].(string)
		if !validFilePath(path) {
			return nil, fmt.Errorf("unsafe file path %q", path)
		}
		content, ok := m["content"].(string)
		if !ok {
			return nil, fmt.Errorf("file %q has no content", path)
		}
		f := skillFile{Path: path, Data: []byte(content)}
		f.Executable, _ = m["executable"].(bool)
		if m["encoding"] == "base64" {
			data, err := base64.StdEncoding.DecodeString(content)
			if err != nil {
				return nil, fmt.Errorf("file %q: %w", path, err)
			}
			f.Data = data
		}
		files = append(files, f)
	}
	return files, nil
}

// skillCopies returns every on-disk directory holding a copy of the skill.
func skillCopies(workDir, name string) []string {
	dirs := []string{skillDir(workDir, name)}
	for _, cd := range harness.SkillDirs(workDir) {
		dirs = append(dirs, filepath.Join(cd, name))
	}
	return dirs
}

// installFiles makes every copy of the skill hold exactly the given bundled files,
// dropping ones a previous version installed. Files the sync never wrote are kept.
func installFiles(workDir, name, etag string, files []skillFile, manifest fileManifest) error {
	next := trackedSkill{Etag: etag, Files: map[string]trackedFile{}}
	for _, f := range files {
		next.Files[f.Path] = trackedFile{SHA256: sha256Hex(f.Data), Executable: f.Executable}
	}
	for _, dir := range skillCopies(workDir, name) {
		for path := range manifest[name].Files {
			if _, keep := next.Files[path]; !keep {
				removeFile(dir, path)
			}
		}
		for _, f := range files {
			if err := writeFile(dir, f); err != nil {
				return err
			}
		}
	}
	if len(files) == 0 {
		delete(manifest, name)
	} else {
		manifest[name] = next
	}
	return nil
}

// removeFiles deletes the skill's bundled files from every copy.
func removeFiles(workDir, name string, manifest fileManifest) {
	for _, dir := range skillCopies(workDir, name) {
		for path := range manifest[name].Files {
			removeFile(dir, path)
		}
	}
	delete(manifest, name)
}

// filesInSync reports whether every copy holds the server's version of each file.
func filesInSync(workDir, name, etag string, manifest fileManifest) bool {
	tracked := manifest[name]
	if tracked.Etag != etag {
		return false
	}
	for _, dir := range skillCopies(workDir, name) {
		for path, want := range tracked.Files {
			full := filepath.Join(dir, filepath.FromSlash(path))
			data, err := os.ReadFile(full)
			if err != nil || sha256Hex(data) != want.SHA256 {
				return false
			}
			if info, err := os.Stat(full); err != nil || (info.Mode()&0100 != 0) != want.Executable {
				return false
			}
		}
	}
	return true
}

func writeFile(dir string, f skillFile) error {
	dest := filepath.Join(dir, filepath.FromSlash(f.Path))
	// Never write through a symlinked subdirectory: it could lead out of the skill.
	for p := filepath.Dir(dest); p != dir; p = filepath.Dir(p) {
		if info, err := os.Lstat(p); err == nil && info.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("%s is a symlink", p)
		}
	}
	if err := os.MkdirAll(filepath.Dir(dest), 0755); err != nil {
		return err
	}
	// Replace atomically: a running agent may be executing the old script.
	tmp, err := os.CreateTemp(filepath.Dir(dest), ".tsq-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	_, err = tmp.Write(f.Data)
	if closeErr := tmp.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	mode := os.FileMode(0644)
	if f.Executable {
		mode = 0755
	}
	if err := os.Chmod(tmp.Name(), mode); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), dest)
}

// removeFile deletes one tracked file and any parent directories left empty.
func removeFile(dir, path string) {
	if !validFilePath(path) {
		return
	}
	dest := filepath.Join(dir, filepath.FromSlash(path))
	_ = os.Remove(dest)
	for p := filepath.Dir(dest); p != dir; p = filepath.Dir(p) {
		if os.Remove(p) != nil { // not empty
			return
		}
	}
}

func sha256Hex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func manifestPath(workDir string) string {
	lock := lockPath(workDir) // skills-<hash>.lock
	hash := strings.TrimSuffix(strings.TrimPrefix(filepath.Base(lock), "skills-"), ".lock")
	return filepath.Join(filepath.Dir(lock), "skill-files-"+hash+".json")
}

func loadManifest(workDir string) fileManifest {
	manifest := fileManifest{}
	if data, err := os.ReadFile(manifestPath(workDir)); err == nil {
		_ = json.Unmarshal(data, &manifest)
	}
	return manifest
}

func saveManifest(workDir string, manifest fileManifest) {
	path := manifestPath(workDir)
	if len(manifest) == 0 {
		_ = os.Remove(path)
		return
	}
	_ = os.MkdirAll(filepath.Dir(path), 0755)
	data, _ := json.Marshal(manifest)
	_ = os.WriteFile(path, data, 0600)
}
