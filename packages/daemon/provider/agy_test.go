package provider

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

func readAgyHooks(t *testing.T, dir string) map[string]map[string][]map[string]any {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(dir, ".agents", "hooks.json"))
	if err != nil {
		t.Fatal(err)
	}
	var file map[string]map[string][]map[string]any
	if err := json.Unmarshal(data, &file); err != nil {
		t.Fatal(err)
	}
	return file
}

func TestAgySetupWritesHooks(t *testing.T) {
	dir := t.TempDir()
	if err := (&Agy{}).Setup(dir, 7374, "a1", "t1"); err != nil {
		t.Fatal(err)
	}
	hooks := readAgyHooks(t, dir)["tasksquad"]
	var events []string
	for event, entries := range hooks {
		events = append(events, event)
		for _, entry := range entries {
			handler := entry
			if strings.HasSuffix(event, "ToolUse") { // only tool events nest their handlers under a matcher
				handler = entry["hooks"].([]any)[0].(map[string]any)
			}
			command, _ := handler["command"].(string)
			if handler["type"] != "command" || handler["timeout"] != float64(5) || !strings.Contains(command, "provider=agy") {
				t.Errorf("%s handler = %v", event, handler)
			}
			if strings.Contains(command, "/hooks/stop") && event != "Stop" {
				t.Errorf("%s drives task state: %s", event, command)
			}
			if entry["matcher"] == "ask_question" && !strings.Contains(command, "/hooks/tui-blocked") {
				t.Errorf("ask_question → %s", command)
			}
		}
	}
	if len(events) != 5 || len(hooks["Stop"]) != 2 || len(hooks["PreToolUse"]) != 2 || len(hooks["PostToolUse"]) != 2 {
		t.Fatalf("hooks = %v", hooks)
	}
}

func TestAgySetupKeepsOtherHooks(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, ".agents", "hooks.json")
	os.MkdirAll(filepath.Dir(path), 0o755)
	os.WriteFile(path, []byte(`{"lint":{"Stop":[{"type":"command","command":"make lint"}]},"tasksquad":{"Stop":[]}}`), 0o644)
	for range 2 {
		if err := SetupForTask(&Agy{}, dir, 7374, "a1", "t1"); err != nil {
			t.Fatal(err)
		}
	}
	file := readAgyHooks(t, dir)
	if len(file) != 2 || file["lint"]["Stop"][0]["command"] != "make lint" || len(file["tasksquad"]["Stop"]) != 2 {
		t.Fatalf("file = %v", file)
	}
	if command := file["tasksquad"]["Stop"][0]["command"].(string); !strings.Contains(command, "agent=$TSQ_AGENT_ID&task_id=$TSQ_TASK_ID") {
		t.Errorf("a shared file must read the task from the environment: %s", command)
	}

	os.WriteFile(path, []byte("{broken"), 0o644)
	if err := (&Agy{}).Setup(dir, 7374, "a1", "t1"); err == nil {
		t.Fatal("an unreadable hooks file must be reported")
	}
	if data, _ := os.ReadFile(path); string(data) != "{broken" {
		t.Fatalf("an unreadable hooks file must not be overwritten: %s", data)
	}
}

func TestAgyArguments(t *testing.T) {
	p := &Agy{}
	if got := p.InitialPromptArgs("- one\ntwo"); !reflect.DeepEqual(got, []string{"--prompt-interactive=- one\ntwo"}) {
		t.Errorf("prompt args = %q", got)
	}
	if got := p.WorkDirArgs(`/w/a "b"`); !reflect.DeepEqual(got, []string{"--settings", `{"trustedWorkspaces":["/w/a \"b\""]}`}) {
		t.Errorf("work dir args = %q", got)
	}
}

func TestRetiredCommand(t *testing.T) {
	for command, want := range map[string]bool{"gemini --yolo": true, "/opt/bin/gemini": true, "agy": false, "claude": false, "": false} {
		if got := RetiredCommand(command) != ""; got != want {
			t.Errorf("RetiredCommand(%q) = %v", command, got)
		}
	}
}
