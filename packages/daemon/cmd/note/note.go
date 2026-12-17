// Package notecmd implements `tsq note create|list|get`, run by an agent from
// inside its TaskSquad session. Notes are written to the agent's project and
// attributed to that agent (see cmd/agentclient).
package notecmd

import (
	"flag"
	"fmt"
	"net/url"
	"os"
	"strconv"
	"strings"

	"github.com/tasksquad/daemon/cmd/agentclient"
)

func usage() {
	fmt.Fprintln(os.Stderr, `usage: tsq note create --title <title> [--tags a,b] [--file <path>|-] [--json]
       tsq note list [--query <text>] [--limit N] [--json]
       tsq note get <note-id> [--json]

Run from inside a TaskSquad task session: the note is created in your project
and attributed to you (the agent). Content is read from --file, or stdin.`)
}

// Run dispatches `tsq note <subcommand>`.
func Run(args []string) {
	if len(args) == 0 {
		usage()
		os.Exit(1)
	}
	var err error
	switch args[0] {
	case "create":
		err = create(args[1:])
	case "list", "ls":
		err = list(args[1:])
	case "get", "show":
		err = get(args[1:])
	case "-h", "--help", "help":
		usage()
		return
	default:
		fmt.Fprintf(os.Stderr, "unknown note subcommand %q\n", args[0])
		usage()
		os.Exit(1)
	}
	if err != nil {
		agentclient.Fail(err)
	}
}

func create(args []string) error {
	fs := flag.NewFlagSet("note create", flag.ExitOnError)
	title := fs.String("title", "", "note title (required)")
	tags := fs.String("tags", "", "comma-separated tags")
	file := fs.String("file", "", "markdown content file (stdin if omitted or -)")
	asJSON := fs.Bool("json", false, "print the raw JSON response")
	fs.Parse(args) //nolint:errcheck
	if strings.TrimSpace(*title) == "" {
		usage()
		os.Exit(1)
	}
	if !agentclient.InSession() {
		return agentclient.ErrNoSession
	}
	content, err := agentclient.ReadContent(*file)
	if err != nil {
		return fmt.Errorf("read content: %w", err)
	}
	tagList := []string{}
	for _, t := range strings.Split(*tags, ",") {
		if t = strings.TrimSpace(t); t != "" {
			tagList = append(tagList, t)
		}
	}
	resp, err := agentclient.Call("POST", "/agent/notes", map[string]any{"title": *title, "content": content, "tags": tagList})
	if err != nil {
		return err
	}
	if *asJSON {
		agentclient.PrintJSON(resp)
	} else {
		fmt.Printf("Created note %s: %s\n", agentclient.Str(resp, "id"), agentclient.Str(resp, "title"))
	}
	return nil
}

func list(args []string) error {
	fs := flag.NewFlagSet("note list", flag.ExitOnError)
	query := fs.String("query", "", "only notes whose title or content contains this text")
	limit := fs.Int("limit", 20, "maximum notes to return (1-100)")
	asJSON := fs.Bool("json", false, "print the raw JSON response")
	fs.Parse(args) //nolint:errcheck
	q := url.Values{}
	if *query != "" {
		q.Set("q", *query)
	}
	q.Set("limit", strconv.Itoa(*limit))
	resp, err := agentclient.Call("GET", "/agent/notes?"+q.Encode(), nil)
	if err != nil {
		return err
	}
	if *asJSON {
		agentclient.PrintJSON(resp)
		return nil
	}
	notes := agentclient.Items(resp, "notes")
	if len(notes) == 0 {
		fmt.Println("No notes found.")
	}
	for _, n := range notes {
		by := ""
		if name := agentclient.Str(n, "agent_name"); name != "" {
			by = " (by " + name + ")"
		}
		fmt.Printf("%s  %s%s\n", agentclient.Str(n, "id"), agentclient.Str(n, "title"), by)
	}
	return nil
}

func get(args []string) error {
	fs := flag.NewFlagSet("note get", flag.ExitOnError)
	asJSON := fs.Bool("json", false, "print the raw JSON response")
	// Accept the id before or after flags.
	var id string
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		id, args = args[0], args[1:]
	}
	fs.Parse(args) //nolint:errcheck
	if id == "" {
		id = fs.Arg(0)
	}
	if id == "" {
		usage()
		os.Exit(1)
	}
	resp, err := agentclient.Call("GET", "/agent/notes/"+url.PathEscape(id), nil)
	if err != nil {
		return err
	}
	if *asJSON {
		agentclient.PrintJSON(resp)
		return nil
	}
	fmt.Printf("# %s\n\n%s\n", agentclient.Str(resp, "title"), agentclient.Str(resp, "content"))
	return nil
}
