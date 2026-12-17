//go:build !darwin

package update

import (
	"context"
	"errors"
)

var errNotMac = errors.New("app bundles are only supported on macOS")

func stageApp(context.Context, string, string, string, string) (string, error) { return "", errNotMac }
func relaunchApp(string) error                                                 { return errNotMac }

// AppRunning reports whether the app in this bundle is open.
func AppRunning(string) bool { return false }
