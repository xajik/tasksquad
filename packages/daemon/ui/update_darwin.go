//go:build cgo && darwin

package ui

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/getlantern/systray"
	"github.com/tasksquad/daemon/update"
)

// updateLabel is the menu item for a status, and whether clicking it does anything.
func updateLabel(s update.Status) (label string, enabled bool) {
	switch s.State {
	case update.StateChecking:
		return "Checking for Updates…", false
	case update.StateAvailable:
		return "⬆ Update to " + s.Latest + "…", true
	case update.StateDownloading:
		return "Downloading " + s.Latest + "…", false
	case update.StateWaiting:
		return fmt.Sprintf("%s installs after %s", s.Latest, countTasks(s.Busy)), false
	case update.StateInstalling:
		return "Installing " + s.Latest + "…", false
	case update.StateInstalled:
		return s.Latest + " installed — restart TaskSquad", false
	case update.StateFailed:
		return "⬆ Update to " + s.Latest + " failed — try again", true
	}
	return "Check for Updates…", true
}

func countTasks(n int) string {
	if n == 1 {
		return "1 running task"
	}
	return fmt.Sprintf("%d running tasks", n)
}

// addUpdateItem adds the update menu item and marks the menu bar icon while an
// update is waiting to be installed.
func addUpdateItem(updates UpdateController) {
	label, _ := updateLabel(updates.Status())
	item := systray.AddMenuItem(label, "")
	show := func(s update.Status) {
		label, enabled := updateLabel(s)
		item.SetTitle(label)
		item.SetTooltip(s.Error)
		if enabled {
			item.Enable()
		} else {
			item.Disable()
		}
		if s.State == update.StateAvailable || s.State == update.StateFailed {
			systray.SetTitle("⬆")
		} else {
			systray.SetTitle("")
		}
	}
	go func() {
		for range item.ClickedCh {
			switch updates.Status().State {
			case update.StateAvailable, update.StateFailed:
				updates.Install()
			case update.StateIdle:
				updates.Check()
			}
		}
	}()
	go func() {
		last := updates.Status()
		show(last)
		for range time.Tick(time.Second) {
			if s := updates.Status(); s != last {
				last = s
				show(s)
			}
		}
	}()
}

// registerUpdateRoutes serves the control panel's update banner.
func registerUpdateRoutes(mux *http.ServeMux, updates UpdateController) {
	mux.HandleFunc("/api/update", func(w http.ResponseWriter, r *http.Request) {
		if updates == nil {
			http.NotFound(w, r)
			return
		}
		if r.Method == http.MethodPost {
			// Any website can send a POST to localhost; only this panel may install.
			if origin := r.Header.Get("Origin"); origin != "" && strings.TrimPrefix(origin, "http://") != r.Host {
				http.Error(w, "forbidden", http.StatusForbidden)
				return
			}
			updates.Install()
			w.WriteHeader(http.StatusAccepted)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(updates.Status()) //nolint:errcheck
	})
}
