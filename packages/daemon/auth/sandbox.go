package auth

import (
	"errors"
	"os"
	"strings"
)

// sandboxToken is opt-in for the Linux service. Fail closed on a broken
// installation instead of falling through to an interactive account login.
func sandboxToken() (string, error) {
	path := os.Getenv("TSQ_SANDBOX_TOKEN_FILE")
	if path == "" {
		return "", nil
	}
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 {
		return "", errors.New("missing or insecure sandbox credential file")
	}
	data, err := os.ReadFile(path)
	token := strings.TrimSpace(string(data))
	if err != nil || !strings.HasPrefix(token, "tsq_box_") || strings.ContainsAny(token, " \t\r\n") {
		return "", errors.New("invalid sandbox credential")
	}
	return token, nil
}
