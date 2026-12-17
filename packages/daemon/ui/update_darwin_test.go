//go:build cgo && darwin

package ui

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/tasksquad/daemon/update"
)

type fakeUpdates struct {
	status   update.Status
	installs int
}

func (f *fakeUpdates) Status() update.Status { return f.status }
func (f *fakeUpdates) Check()                {}
func (f *fakeUpdates) Install()              { f.installs++ }

func TestUpdateRoute(t *testing.T) {
	updates := &fakeUpdates{status: update.Status{State: update.StateAvailable, Current: "1.0.0", Latest: "1.1.0"}}
	mux := http.NewServeMux()
	registerUpdateRoutes(mux, updates)
	call := func(method, origin string) *httptest.ResponseRecorder {
		r := httptest.NewRequest(method, "http://localhost:7373/api/update", nil)
		if origin != "" {
			r.Header.Set("Origin", origin)
		}
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, r)
		return w
	}
	if w := call("GET", ""); !strings.Contains(w.Body.String(), `"state":"available","current":"1.0.0","latest":"1.1.0"`) {
		t.Errorf("status: %s", w.Body)
	}
	if w := call("POST", "https://evil.example"); w.Code != http.StatusForbidden || updates.installs != 0 {
		t.Errorf("another website could install: %d", w.Code)
	}
	if w := call("POST", "http://localhost:7373"); w.Code != http.StatusAccepted || updates.installs != 1 {
		t.Errorf("install: %d, %d installs", w.Code, updates.installs)
	}

	disabled := http.NewServeMux()
	registerUpdateRoutes(disabled, nil)
	w := httptest.NewRecorder()
	disabled.ServeHTTP(w, httptest.NewRequest("GET", "/api/update", nil))
	if w.Code != http.StatusNotFound {
		t.Errorf("development build: %d", w.Code)
	}
}

func TestUpdateLabels(t *testing.T) {
	for _, c := range []struct {
		status  update.Status
		label   string
		enabled bool
	}{
		{update.Status{State: update.StateIdle}, "Check for Updates…", true},
		{update.Status{State: update.StateAvailable, Latest: "1.1.0"}, "⬆ Update to 1.1.0…", true},
		{update.Status{State: update.StateWaiting, Latest: "1.1.0", Busy: 1}, "1.1.0 installs after 1 running task", false},
		{update.Status{State: update.StateFailed, Latest: "1.1.0"}, "⬆ Update to 1.1.0 failed — try again", true},
	} {
		if label, enabled := updateLabel(c.status); label != c.label || enabled != c.enabled {
			t.Errorf("%s: %q %v", c.status.State, label, enabled)
		}
	}
}
