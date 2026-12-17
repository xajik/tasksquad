package auth

import (
	"os"
	"path/filepath"
	"testing"
)

func TestSandboxCredential(t *testing.T) {
	path := filepath.Join(t.TempDir(), "token")
	t.Setenv("TSQ_SANDBOX_TOKEN_FILE", path)
	if _, err := GetToken("", ""); err == nil {
		t.Fatal("missing file accepted")
	}
	if err := os.WriteFile(path, []byte("tsq_box_test\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if token, err := GetToken("", ""); err != nil || token != "tsq_box_test" {
		t.Fatal("unable to read credential")
	}
	if _, err := ForceRotate("", ""); err == nil {
		t.Fatal("sandbox must not rotate through Firebase")
	}
	if err := os.Chmod(path, 0644); err != nil {
		t.Fatal(err)
	}
	if _, err := GetToken("", ""); err == nil {
		t.Fatal("insecure credential accepted")
	}
}
