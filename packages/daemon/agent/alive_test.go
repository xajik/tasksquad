package agent

import (
	"os"
	"testing"
	"time"
)

func TestMarkAliveCreatesThenTouchesTheFile(t *testing.T) {
	t.Setenv("TSQ_STATE_DIR", t.TempDir())
	markAlive()
	info, err := os.Stat(AliveFile())
	if err != nil {
		t.Fatal(err)
	}
	old := time.Now().Add(-time.Hour)
	os.Chtimes(AliveFile(), old, old)
	markAlive()
	if info, err = os.Stat(AliveFile()); err != nil || time.Since(info.ModTime()) > time.Minute {
		t.Fatalf("not touched: %v %v", info.ModTime(), err)
	}
}
