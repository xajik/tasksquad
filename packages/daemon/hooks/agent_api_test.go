package hooks

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/tasksquad/daemon/config"
	"github.com/tasksquad/daemon/sessionauth"
)

type upstreamCall struct {
	binding      sessionauth.Binding
	method, path string
	body         map[string]any
}

// agentAPI returns a handler with one running agent, a live session token for
// it, and a recorder of what the handler would send to the worker.
func agentAPI(t *testing.T) (http.Handler, *fakeAgent, string, *[]upstreamCall) {
	t.Helper()
	t.Setenv("HOME", t.TempDir())
	t.Setenv("TSQ_STATE_DIR", "")
	a := &fakeAgent{id: "agent-1", taskID: "task-1", mode: "running"}
	token, err := sessionauth.Default().Mint("agent-1", "task-1", "sess-1")
	if err != nil {
		t.Fatal(err)
	}
	var calls []upstreamCall
	prev := agentUpstream
	agentUpstream = func(_ *config.Config, b sessionauth.Binding, method, path string, body []byte) (int, []byte, error) {
		c := upstreamCall{binding: b, method: method, path: path}
		if body != nil {
			json.Unmarshal(body, &c.body) //nolint:errcheck
		}
		calls = append(calls, c)
		return 201, []byte(`{"id":"n1"}`), nil
	}
	t.Cleanup(func() { agentUpstream = prev })
	return NewHandler(&config.Config{}, []Agent{a}, nil, nil, "test-hook-token"), a, token, &calls
}

func agentRequest(method, target, token, body string) *http.Request {
	r := httptest.NewRequest(method, target, strings.NewReader(body))
	r.Host = "127.0.0.1:7374"
	if token != "" {
		r.Header.Set("Authorization", "Bearer "+token)
	}
	return r
}

func TestAgentAPIForwardsAsTheTokensAgentAndIgnoresClaimedIdentity(t *testing.T) {
	h, _, token, calls := agentAPI(t)
	w := httptest.NewRecorder()
	h.ServeHTTP(w, agentRequest("POST", "/agent/notes?agent=other", token,
		`{"title":"T","content":"C","tags":["x"],"agent_id":"spoof","team_id":"spoof"}`))
	if w.Code != 201 || !strings.Contains(w.Body.String(), `"n1"`) {
		t.Fatalf("status=%d body=%s", w.Code, w.Body)
	}
	c := (*calls)[0]
	if c.binding.AgentID != "agent-1" || c.binding.TaskID != "task-1" || c.method != "POST" || c.path != "/daemon/notes" {
		t.Fatalf("upstream = %+v", c)
	}
	if _, ok := c.body["agent_id"]; ok {
		t.Fatal("identity field forwarded")
	}
	if _, ok := c.body["team_id"]; ok {
		t.Fatal("identity field forwarded")
	}
	if c.body["title"] != "T" {
		t.Fatalf("body = %v", c.body)
	}
}

func TestAgentAPIRoutes(t *testing.T) {
	h, _, token, calls := agentAPI(t)
	for _, tc := range []struct{ method, target, body, want string }{
		{"GET", "/agent/notes?q=a+b&limit=5&agent=x", "", "/daemon/notes?limit=5&q=a+b"},
		{"GET", "/agent/notes/01HXYZ", "", "/daemon/notes/01HXYZ"},
		{"POST", "/agent/skills", `{"name":"tsq-x","content":"c"}`, "/daemon/skills"},
		{"POST", "/agent/skills", `{"archive":"` + strings.Repeat("A", 2<<20) + `"}`, "/daemon/skills"},
		{"GET", "/agent/skills", "", "/daemon/skills"},
		{"GET", "/agent/skills/tsq-x", "", "/daemon/skills?name=tsq-x"},
		{"POST", "/agent/memory", `{"category":"events","title":"t","content":"c"}`, "/daemon/memory"},
		{"GET", "/agent/memory/search?q=deploy", "", "/daemon/memory/search?q=deploy"},
	} {
		w := httptest.NewRecorder()
		h.ServeHTTP(w, agentRequest(tc.method, tc.target, token, tc.body))
		got := (*calls)[len(*calls)-1]
		if w.Code != 201 || got.path != tc.want || got.method != tc.method {
			t.Fatalf("%s %s → %d %s %s", tc.method, tc.target, w.Code, got.method, got.path)
		}
		if strings.Contains(tc.body, "archive") && got.body["archive"] == nil {
			t.Fatal("archive was not forwarded")
		}
	}
	w := httptest.NewRecorder()
	h.ServeHTTP(w, agentRequest("GET", "/agent/notes/..%2Fteams", token, ""))
	if w.Code != 400 {
		t.Fatalf("path traversal id → %d", w.Code)
	}
}

func TestAgentAPIRejectsUntrustedCallers(t *testing.T) {
	h, a, token, calls := agentAPI(t)
	for _, tc := range []struct {
		name   string
		req    func() *http.Request
		status int
	}{
		{"no token", func() *http.Request { return agentRequest("GET", "/agent/skills", "", "") }, 401},
		{"hook capability", func() *http.Request { return agentRequest("GET", "/agent/skills", "test-hook-token", "") }, 401},
		{"unknown session token", func() *http.Request {
			return agentRequest("GET", "/agent/skills", sessionauth.Prefix+strings.Repeat("a", 64), "")
		}, 401},
		{"browser origin", func() *http.Request {
			r := agentRequest("GET", "/agent/skills", token, "")
			r.Header.Set("Origin", "https://evil.example")
			return r
		}, 403},
		{"rebinding host", func() *http.Request {
			r := agentRequest("GET", "/agent/skills", token, "")
			r.Host = "evil.example:7374"
			return r
		}, 403},
	} {
		w := httptest.NewRecorder()
		h.ServeHTTP(w, tc.req())
		if w.Code != tc.status {
			t.Fatalf("%s → %d", tc.name, w.Code)
		}
	}

	// The token dies with its task: a new task on the agent, or a revoke.
	a.taskID = "task-2"
	w := httptest.NewRecorder()
	h.ServeHTTP(w, agentRequest("GET", "/agent/skills", token, ""))
	if w.Code != 401 {
		t.Fatalf("token for a finished task → %d", w.Code)
	}
	a.taskID = "task-1"
	sessionauth.Default().RevokeTask("agent-1", "task-1")
	w = httptest.NewRecorder()
	h.ServeHTTP(w, agentRequest("GET", "/agent/skills", token, ""))
	if w.Code != 401 {
		t.Fatalf("revoked token → %d", w.Code)
	}
	if len(*calls) != 0 {
		t.Fatalf("rejected requests reached the worker: %+v", *calls)
	}
}

func TestSessionTokenIsNotAHookCapability(t *testing.T) {
	h, a, token, _ := agentAPI(t)
	w := httptest.NewRecorder()
	h.ServeHTTP(w, agentRequest("POST", "/hooks/tui-blocked?state=on", token, ""))
	if w.Code != 401 || a.tuiBlocked {
		t.Fatalf("session token drove a provider hook: %d", w.Code)
	}
}
