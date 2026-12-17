package hookscmd

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"

	"github.com/tasksquad/daemon/cmd/agentclient"
	"github.com/tasksquad/daemon/hookauth"
)

func RunReport(args []string) error {
	fs := flag.NewFlagSet("report", flag.ContinueOnError)
	taskID := fs.String("task", "", "task ID (required)")
	status := fs.String("status", "", "verdict: working_fine | resolved | cannot_help (required)")
	summary := fs.String("summary", "", "one-line summary (required)")
	found := fs.String("found", "", "what the terminal showed")
	action := fs.String("action", "none", "what you sent, or none")
	port := fs.Int("port", 7374, "hooks server port")

	if err := fs.Parse(args); err != nil {
		os.Exit(1)
	}

	if *taskID == "" || *status == "" || *summary == "" {
		fmt.Fprintln(os.Stderr, "usage: tsq report --task <id> --status <status> --summary <summary> [--found <found>] [--action <action>]")
		os.Exit(1)
	}

	payload := map[string]string{
		"task_id": *taskID,
		"status":  *status,
		"summary": *summary,
		"found":   *found,
		"action":  *action,
	}
	body, _ := json.Marshal(payload)

	url := fmt.Sprintf("http://localhost:%d/hooks/supervisor", *port)
	req, err := http.NewRequest(http.MethodPost, url, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	if err := hookauth.Authorize(req, *port); err != nil {
		return err
	}
	resp, err := (&http.Client{Timeout: 10 * time.Second}).Do(req)
	if err != nil {
		fmt.Fprintf(os.Stderr, "error posting report: %v\n", err)
		os.Exit(1)
	}
	defer resp.Body.Close()

	out, _ := io.ReadAll(resp.Body)
	fmt.Printf("HTTP %d: %s\n", resp.StatusCode, strings.TrimSpace(string(out)))
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		os.Exit(1)
	}
	return nil
}

// RunSkill dispatches `tsq skill push|list|get`. A bare `tsq skill --name …`
// is the original spelling of push and keeps working.
func RunSkill(args []string) error {
	if len(args) > 0 {
		switch args[0] {
		case "push":
			return runSkillPush(args[1:])
		case "list", "ls":
			return runSkillList(args[1:])
		case "get", "show":
			return runSkillGet(args[1:])
		}
	}
	return runSkillPush(args)
}

func runSkillPush(args []string) error {
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		return runSkillPushArchive(args[0], args[1:])
	}
	fs := flag.NewFlagSet("skill", flag.ContinueOnError)
	name := fs.String("name", "", "skill name, e.g. tsq-my-skill (required)")
	description := fs.String("description", "", "one-line description (required)")
	file := fs.String("file", "", "path to skill markdown file (reads stdin if omitted)")
	port := fs.Int("port", 7374, "hooks server port")

	if err := fs.Parse(args); err != nil {
		os.Exit(1)
	}

	if *name == "" || *description == "" {
		fmt.Fprintln(os.Stderr, "usage: tsq skill push <folder|archive.zip> [--name <name>] [--description <desc>]")
		fmt.Fprintln(os.Stderr, "       tsq skill push --name <name> --description <desc> [--file <path>]")
		fmt.Fprintln(os.Stderr, "       tsq skill list | tsq skill get <name>")
		fmt.Fprintln(os.Stderr, "\nHint: Skill content must be a Markdown file with YAML frontmatter.")
		fmt.Fprintln(os.Stderr, "\nExpected Skill Format (SKILL.md):")
		fmt.Fprintln(os.Stderr, "┌──────────────────────────────────────────────────┐")
		fmt.Fprintln(os.Stderr, "│ ---                                              │")
		fmt.Fprintln(os.Stderr, "│ name: tsq-my-skill                               │")
		fmt.Fprintln(os.Stderr, "│ description: brief summary of the skill          │")
		fmt.Fprintln(os.Stderr, "│ ---                                              │")
		fmt.Fprintln(os.Stderr, "│                                                  │")
		fmt.Fprintln(os.Stderr, "│ ## When to use                                   │")
		fmt.Fprintln(os.Stderr, "│ <condition that triggers this skill>             │")
		fmt.Fprintln(os.Stderr, "│                                                  │")
		fmt.Fprintln(os.Stderr, "│ ## Steps                                         │")
		fmt.Fprintln(os.Stderr, "│ 1. First do X                                    │")
		fmt.Fprintln(os.Stderr, "│ 2. Then do Y                                     │")
		fmt.Fprintln(os.Stderr, "└──────────────────────────────────────────────────┘")
		os.Exit(1)
	}

	var content []byte
	var err error
	if *file != "" {
		content, err = os.ReadFile(*file)
		if err != nil {
			fmt.Fprintf(os.Stderr, "error reading file: %v\n", err)
			os.Exit(1)
		}
	} else {
		content, err = io.ReadAll(os.Stdin)
		if err != nil {
			fmt.Fprintf(os.Stderr, "error reading stdin: %v\n", err)
			os.Exit(1)
		}
	}

	payload := map[string]string{
		"name":        *name,
		"description": *description,
		"content":     string(content),
	}

	// Inside a task session the push is authenticated as this agent's session.
	if agentclient.InSession() {
		resp, err := agentclient.Call(http.MethodPost, "/agent/skills", payload)
		if err != nil {
			agentclient.Fail(err)
		}
		out, _ := json.Marshal(resp)
		fmt.Printf("HTTP 200: %s\n", out)
		return nil
	}

	body, _ := json.Marshal(payload)

	url := fmt.Sprintf("http://localhost:%d/hooks/skill", *port)
	req, err := http.NewRequest(http.MethodPost, url, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	if err := hookauth.Authorize(req, *port); err != nil {
		return err
	}
	resp, err := (&http.Client{Timeout: 10 * time.Second}).Do(req)
	if err != nil {
		fmt.Fprintf(os.Stderr, "error pushing skill: %v\n", err)
		os.Exit(1)
	}
	defer resp.Body.Close()

	out, _ := io.ReadAll(resp.Body)
	fmt.Printf("HTTP %d: %s\n", resp.StatusCode, strings.TrimSpace(string(out)))
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		os.Exit(1)
	}
	return nil
}

func runSkillList(args []string) error {
	fs := flag.NewFlagSet("skill list", flag.ExitOnError)
	asJSON := fs.Bool("json", false, "print the raw JSON response")
	fs.Parse(args) //nolint:errcheck
	resp, err := agentclient.Call(http.MethodGet, "/agent/skills", nil)
	if err != nil {
		agentclient.Fail(err)
	}
	if *asJSON {
		agentclient.PrintJSON(resp)
		return nil
	}
	for _, s := range agentclient.Items(resp, "skills") {
		line := agentclient.Str(s, "name")
		if d := agentclient.Str(s, "description"); d != "" {
			line += " — " + d
		}
		if a := agentclient.Str(s, "agent_name"); a != "" {
			line += " (by " + a + ")"
		}
		fmt.Println(line)
	}
	return nil
}

func runSkillGet(args []string) error {
	fs := flag.NewFlagSet("skill get", flag.ExitOnError)
	asJSON := fs.Bool("json", false, "print the raw JSON response")
	var name string
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		name, args = args[0], args[1:]
	}
	fs.Parse(args) //nolint:errcheck
	if name == "" {
		name = fs.Arg(0)
	}
	if name == "" {
		fmt.Fprintln(os.Stderr, "usage: tsq skill get <name> [--json]")
		os.Exit(1)
	}
	resp, err := agentclient.Call(http.MethodGet, "/agent/skills/"+url.PathEscape(name), nil)
	if err != nil {
		agentclient.Fail(err)
	}
	if *asJSON {
		agentclient.PrintJSON(resp)
		return nil
	}
	fmt.Println(agentclient.Str(resp, "content"))
	return nil
}
