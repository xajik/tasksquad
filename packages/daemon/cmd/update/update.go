// Package update implements `tsq update`.
package update

import (
	"context"
	"flag"
	"fmt"
	"io"

	"github.com/tasksquad/daemon/update"
)

// Run checks for a newer release and installs it; --check only reports it.
func Run(args []string, version string, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("tsq update", flag.ContinueOnError)
	flags.SetOutput(stderr)
	checkOnly := flags.Bool("check", false, "only report whether an update is available")
	if err := flags.Parse(args); err == flag.ErrHelp {
		return 0
	} else if err != nil {
		return 2
	}
	if flags.NArg() > 0 {
		fmt.Fprintln(stderr, "usage: tsq update [--check]")
		return 2
	}
	updater, err := update.New(version)
	if err == nil {
		err = run(context.Background(), updater, *checkOnly, stdout)
	}
	if err != nil {
		fmt.Fprintln(stderr, "error:", err)
		return 1
	}
	return 0
}

func run(ctx context.Context, updater *update.Updater, checkOnly bool, stdout io.Writer) error {
	release, err := updater.Check(ctx)
	if err != nil {
		return err
	}
	if release == nil {
		fmt.Fprintf(stdout, "tsq %s is up to date.\n", updater.Current)
		return nil
	}
	fmt.Fprintf(stdout, "tsq %s is available (installed: %s).\n%s\n", release.Version, updater.Current, release.PageURL)
	if checkOnly {
		fmt.Fprintln(stdout, "Run: tsq update")
		return nil
	}
	if updater.Kind == update.KindApp && update.AppRunning(updater.Target) {
		return fmt.Errorf("TaskSquad is open; update it from its menu bar icon, or quit it and run this again")
	}
	fmt.Fprintln(stdout, "Downloading and verifying...")
	staged, err := updater.Stage(ctx, release)
	if err != nil {
		return err
	}
	if err := staged.Install(ctx); err != nil {
		return err
	}
	fmt.Fprintf(stdout, "Updated to tsq %s. Restart the daemon if it is running.\n", release.Version)
	return nil
}
