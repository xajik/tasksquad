package sessionauth

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestMintResolveRevokeAndPersist(t *testing.T) {
	path := filepath.Join(t.TempDir(), "agent-sessions.json")
	r := Open(path)
	tok, err := r.Mint("agent-1", "task-1", "sess-1")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(tok, Prefix) || len(tok) != len(Prefix)+64 {
		t.Fatalf("unexpected token shape %q", tok)
	}
	b, ok := r.Resolve(tok)
	if !ok || b.AgentID != "agent-1" || b.TaskID != "task-1" || b.SessionID != "sess-1" {
		t.Fatalf("resolve = %+v %v", b, ok)
	}

	info, err := os.Stat(path)
	if err != nil || info.Mode().Perm() != 0600 {
		t.Fatalf("file perm = %v, %v", info, err)
	}
	data, _ := os.ReadFile(path)
	if strings.Contains(string(data), tok) || strings.Contains(string(data), tok[len(Prefix):]) {
		t.Fatal("raw token persisted")
	}

	// A restarted daemon keeps serving the session.
	if b2, ok := Open(path).Resolve(tok); !ok || b2 != b {
		t.Fatalf("reloaded resolve = %+v %v", b2, ok)
	}

	// A re-spawn for the same task replaces the old credential.
	tok2, _ := r.Mint("agent-1", "task-1", "sess-1")
	if _, ok := r.Resolve(tok); ok {
		t.Fatal("old token still valid after re-mint")
	}
	other, _ := r.Mint("agent-2", "task-2", "sess-2")

	r.RevokeTask("agent-1", "task-1")
	if _, ok := r.Resolve(tok2); ok {
		t.Fatal("token valid after revoke")
	}
	if _, ok := Open(path).Resolve(tok2); ok {
		t.Fatal("revoke not persisted")
	}
	if _, ok := r.Resolve(other); !ok {
		t.Fatal("revoke dropped another task's token")
	}
}

func TestRejectsForeignAndExpiredTokens(t *testing.T) {
	r := Open(filepath.Join(t.TempDir(), "s.json"))
	for _, bad := range []string{"", "tsq_box_abc", Prefix + "short", Prefix + strings.Repeat("0", 64)} {
		if _, ok := r.Resolve(bad); ok {
			t.Fatalf("resolved %q", bad)
		}
	}
	tok, _ := r.Mint("a", "t", "s")
	r.now = func() time.Time { return time.Now().Add(MaxAge + time.Minute) }
	if _, ok := r.Resolve(tok); ok {
		t.Fatal("expired token resolved")
	}
}

func TestIgnoresWorldReadableFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "s.json")
	tok, _ := Open(path).Mint("a", "t", "s")
	os.Chmod(path, 0644) //nolint:errcheck
	if _, ok := Open(path).Resolve(tok); ok {
		t.Fatal("loaded bindings from a world-readable file")
	}
}

// goldenFile is the on-disk format both daemons must write byte for byte;
// tsq-core's AgentSessionAuthTests asserts the same literal.
const goldenFile = `{"sessions":{"9782227e17571ae77d95ba9686b595ead295688cd5c30ca3006399bcc09e831e":{"agent_id":"agent-1","created_at":1765000000000,"session_id":"sess-1","task_id":"task-1"}},"version":1}`

func TestFileFormatMatchesSwift(t *testing.T) {
	token := Prefix + strings.Repeat("0", 64)
	got, _ := json.Marshal(fileFormat{Version: 1, Sessions: map[string]Binding{
		hash(token): {AgentID: "agent-1", TaskID: "task-1", SessionID: "sess-1", CreatedAt: 1765000000000},
	}})
	if string(got) != goldenFile {
		t.Fatalf("file format drifted:\n got %s\nwant %s", got, goldenFile)
	}
}
