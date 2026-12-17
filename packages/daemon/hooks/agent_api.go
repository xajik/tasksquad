package hooks

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"

	"github.com/tasksquad/daemon/api"
	"github.com/tasksquad/daemon/auth"
	"github.com/tasksquad/daemon/config"
	"github.com/tasksquad/daemon/hookauth"
	"github.com/tasksquad/daemon/logger"
	"github.com/tasksquad/daemon/sessionauth"
)

// Agent API: the calls an agent makes from inside its own session through
// `tsq note|skill|memory`. Every request carries the session's TSQ_AGENT_TOKEN.
// The token, not the request, says which agent and task is calling; the call
// is then forwarded to the worker as that agent with the daemon's credential.
//
//	POST /agent/notes               create a note           → POST /daemon/notes
//	GET  /agent/notes[?q=&limit=]   list notes              → GET  /daemon/notes
//	GET  /agent/notes/{id}          read a note             → GET  /daemon/notes/{id}
//	POST /agent/skills              push a tsq-* skill      → POST /daemon/skills
//	GET  /agent/skills              list skills             → GET  /daemon/skills
//	GET  /agent/skills/{name}       read a skill            → GET  /daemon/skills?name=
//	POST /agent/memory              push a memory entry     → POST /daemon/memory
//	GET  /agent/memory/search?q=    search memory           → GET  /daemon/memory/search

type bindingKey struct{}

func bindingFrom(r *http.Request) sessionauth.Binding {
	b, _ := r.Context().Value(bindingKey{}).(sessionauth.Binding)
	return b
}

// agentUpstream sends an agent call to the worker. A variable so tests can
// observe what would leave the machine.
var agentUpstream = func(cfg *config.Config, b sessionauth.Binding, method, path string, body []byte) (int, []byte, error) {
	token, err := auth.GetToken(cfg.Firebase.APIKey, cfg.Server.URL)
	if err != nil {
		return 0, nil, fmt.Errorf("daemon is not signed in: %w", err)
	}
	return api.Do(cfg, token, b.AgentID, method, path, body, map[string]string{"X-TSQ-Task": b.TaskID})
}

// authenticateAgent admits only native local callers holding a live session
// token whose task is still running on this daemon. The daemon-wide hook
// capability is deliberately not accepted here: it names no agent.
func (s *hookServer) authenticateAgent(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if _, present := r.Header["Origin"]; present {
			agentError(w, http.StatusForbidden, "browser requests are not allowed")
			return
		}
		if r.Header.Get("Sec-Fetch-Site") != "" || !hookauth.LocalHost(r.Host) {
			agentError(w, http.StatusForbidden, "local native client required")
			return
		}
		token := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		b, ok := sessionauth.Default().Resolve(token)
		if !ok {
			agentError(w, http.StatusUnauthorized, "missing or expired session token: run this from inside a TaskSquad task session")
			return
		}
		live := false
		for _, a := range s.runtimes() {
			if a.ID() == b.AgentID && a.GetTaskID() == b.TaskID {
				live = true
				break
			}
		}
		if !live {
			agentError(w, http.StatusUnauthorized, "session token is no longer active: its task has ended on this machine")
			return
		}
		r.Body = http.MaxBytesReader(w, r.Body, 4<<20) // a skill archive in base64
		next.ServeHTTP(w, r.WithContext(context.WithValue(r.Context(), bindingKey{}, b)))
	})
}

func (s *hookServer) agentRoutes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /agent/notes", s.agentPost("/daemon/notes", "title", "content", "tags"))
	mux.HandleFunc("GET /agent/notes", s.agentGet(func(r *http.Request) string {
		return "/daemon/notes" + query(r, "q", "limit")
	}))
	mux.HandleFunc("GET /agent/notes/{id}", s.agentGet(func(r *http.Request) string {
		if id := r.PathValue("id"); validID.MatchString(id) {
			return "/daemon/notes/" + id
		}
		return ""
	}))
	mux.HandleFunc("POST /agent/skills", s.agentPost("/daemon/skills", "name", "description", "content", "archive"))
	mux.HandleFunc("GET /agent/skills", s.agentGet(func(r *http.Request) string { return "/daemon/skills" }))
	mux.HandleFunc("GET /agent/skills/{name}", s.agentGet(func(r *http.Request) string {
		if name := r.PathValue("name"); validID.MatchString(name) {
			return "/daemon/skills?name=" + url.QueryEscape(name)
		}
		return ""
	}))
	mux.HandleFunc("POST /agent/memory", s.agentPost("/daemon/memory", "category", "title", "content", "tags"))
	mux.HandleFunc("GET /agent/memory/search", s.agentGet(func(r *http.Request) string {
		return "/daemon/memory/search" + query(r, "q")
	}))
	return s.authenticateAgent(mux)
}

var validID = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$`)

func query(r *http.Request, keys ...string) string {
	q := url.Values{}
	for _, k := range keys {
		if v := r.URL.Query().Get(k); v != "" {
			q.Set(k, v)
		}
	}
	if len(q) == 0 {
		return ""
	}
	return "?" + q.Encode()
}

// agentPost forwards only the named fields of the JSON body, so a caller can
// never smuggle team_id, agent_id or other identity fields upstream.
func (s *hookServer) agentPost(path string, fields ...string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		raw, err := io.ReadAll(r.Body)
		if err != nil {
			agentError(w, http.StatusRequestEntityTooLarge, "request body too large")
			return
		}
		var in map[string]json.RawMessage
		if err := json.Unmarshal(raw, &in); err != nil {
			agentError(w, http.StatusBadRequest, "body must be a JSON object")
			return
		}
		out := map[string]json.RawMessage{}
		for _, f := range fields {
			if v, ok := in[f]; ok {
				out[f] = v
			}
		}
		body, _ := json.Marshal(out)
		s.forward(w, r, http.MethodPost, path, body)
	}
}

func (s *hookServer) agentGet(path func(*http.Request) string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		p := path(r)
		if p == "" {
			agentError(w, http.StatusBadRequest, "invalid id")
			return
		}
		s.forward(w, r, http.MethodGet, p, nil)
	}
}

func (s *hookServer) forward(w http.ResponseWriter, r *http.Request, method, path string, body []byte) {
	b := bindingFrom(r)
	status, resp, err := agentUpstream(s.cfg, b, method, path, body)
	if err != nil {
		logger.Error(fmt.Sprintf("[hooks/agent] %s %s for agent %s task %s failed: %v", method, path, b.AgentID, b.TaskID, err))
		agentError(w, http.StatusBadGateway, fmt.Sprintf("TaskSquad API unreachable: %v", err))
		return
	}
	logger.Info(fmt.Sprintf("[hooks/agent] agent %s task %s: %s %s → %d", b.AgentID, b.TaskID, method, r.URL.Path, status))
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	w.Write(resp) //nolint:errcheck
}

func agentError(w http.ResponseWriter, status int, message string) {
	writeJSON(w, status, map[string]string{"error": message})
}
