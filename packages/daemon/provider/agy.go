package provider

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"

	"github.com/tasksquad/daemon/logger"
)

// Agy is the provider for Google's Antigravity CLI (agy), the successor of Gemini CLI.
//
// Its hooks live in <workDir>/.agents/hooks.json (antigravity.google/docs/hooks):
//   - Stop → POST /hooks/stop (turn finished; see adapter.AgyAdapter)
//   - ask_question → POST /hooks/tui-blocked (a menu waits in the terminal)
//   - agyLifecycleEvents → POST /hooks/event (session analytics)
type Agy struct{}

func (p *Agy) Name() string       { return "agy" }
func (p *Agy) CLIName() string    { return "agy" }
func (p *Agy) UsesHooks() bool    { return true }
func (p *Agy) Env(_ int) []string { return nil }

func (p *Agy) Stdin(prompt string) string { return prompt }

func (p *Agy) ExtraArgs() []string                   { return nil }
func (p *Agy) SetupArgs(_ int, _, _ string) []string { return nil }

// InitialPromptArgs queues the first prompt inside the TUI. Typed into tmux at
// startup it could answer a dialog instead. The = form keeps a prompt that
// starts with "-" from being read as a flag.
func (p *Agy) InitialPromptArgs(prompt string) []string {
	return []string{"--prompt-interactive=" + prompt}
}

// WorkDirArgs trusts workDir for this process only: an untrusted folder opens a
// "Do you trust this project?" dialog that nobody would answer. --settings is
// never saved, so the user's own list stays as it is.
func (p *Agy) WorkDirArgs(workDir string) []string {
	settings, _ := json.Marshal(map[string]any{"trustedWorkspaces": []string{workDir}})
	return []string{"--settings", string(settings)}
}

// agyLifecycleEvents feed session analytics (metrics.Lifecycle). PreInvocation
// fires once per model request; PostInvocation would add nothing.
var agyLifecycleEvents = []string{"SessionStart", "PreInvocation", "PreToolUse", "PostToolUse", "Stop"}

// agyHookTimeout is in seconds. Hooks block the CLI, so a wedged daemon must not.
const agyHookTimeout = 5

// Setup writes the "tasksquad" entry of <workDir>/.agents/hooks.json and keeps
// every other hook in the file.
func (p *Agy) Setup(workDir string, hooksPort int, agentID string, taskID string) error {
	base := fmt.Sprintf("http://localhost:%d/hooks", hooksPort)
	query := fmt.Sprintf("agent=%s&task_id=%s&provider=agy", agentID, taskID)
	hook := func(url string) map[string]any {
		return map[string]any{"type": "command", "command": agyHookCmd(url), "timeout": agyHookTimeout}
	}
	// Only the tool events take a matcher; the others list their handlers directly.
	tool := func(matcher, url string) map[string]any {
		return map[string]any{"matcher": matcher, "hooks": []any{hook(url)}}
	}
	hooks := map[string][]any{
		"Stop":        {hook(base + "/stop?" + query)},
		"PreToolUse":  {tool("ask_question", base+"/tui-blocked?"+query+"&state=on")},
		"PostToolUse": {tool("ask_question", base+"/tui-blocked?"+query+"&state=off")},
	}
	for _, event := range agyLifecycleEvents {
		if strings.HasSuffix(event, "ToolUse") {
			hooks[event] = append(hooks[event], tool("*", base+"/event?"+query))
		} else {
			hooks[event] = append(hooks[event], hook(base+"/event?"+query))
		}
	}

	path := filepath.Join(workDir, ".agents", "hooks.json")
	file := map[string]any{}
	if data, err := os.ReadFile(path); err == nil && len(strings.TrimSpace(string(data))) > 0 {
		if err := json.Unmarshal(data, &file); err != nil {
			return fmt.Errorf("%s is not valid JSON, so TaskSquad cannot add its hooks: %w", path, err)
		}
	}
	if file == nil { // the file held "null"
		file = map[string]any{}
	}
	file["tasksquad"] = hooks
	data, err := json.MarshalIndent(file, "", "  ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0755); err != nil {
		return err
	}
	if err := os.WriteFile(path, data, 0644); err != nil {
		return err
	}
	logger.Debug(fmt.Sprintf("[provider/agy] Wrote hooks to %s (port %d)", path, hooksPort))
	return nil
}

// agyHookCmd POSTs the hook payload to url and answers {}, as the command hook
// contract requires. Outside a task (a person running agy in this folder) there
// is no hook token and nothing is sent. agy runs hooks with sh, or cmd.exe on Windows.
func agyHookCmd(url string) string {
	if runtime.GOOS == "windows" {
		return fmt.Sprintf(`curl -sS -m %d -X POST "%s" -H "Content-Type: application/json" -H "Authorization: Bearer %%TSQ_HOOK_TOKEN%%" --data-binary @- > NUL 2>&1 & echo {}`, agyHookTimeout, url)
	}
	return fmt.Sprintf(`[ -n "$TSQ_HOOK_TOKEN" ] && curl -sS -m %d -X POST "%s" -H "Content-Type: application/json" -H "Authorization: Bearer $TSQ_HOOK_TOKEN" --data-binary @- > /dev/null 2>&1; printf '{}'`, agyHookTimeout, url)
}

// RetiredCommand explains why command can't run any more, or returns "".
func RetiredCommand(command string) string {
	fields := strings.Fields(command)
	if len(fields) == 0 || strings.ToLower(filepath.Base(fields[0])) != "gemini" {
		return ""
	}
	return "Gemini CLI was replaced by Antigravity CLI. Install it (https://antigravity.google/docs/), sign in by running `agy` once, " +
		"then set command = \"agy --dangerously-skip-permissions\" for this agent in ~/.tasksquad/config.toml."
}
