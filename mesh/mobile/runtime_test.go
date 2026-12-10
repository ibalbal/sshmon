//go:build unix

package mobile

import (
	"errors"
	"io"
	"net"
	"testing"
)

func TestRuntimeSlotChangesStateDirectory(t *testing.T) {
	var slot runtimeSlot
	if fd, err := slot.Connect(); fd != -1 || err == nil {
		t.Fatalf("Connect before Init = %d, %v", fd, err)
	}
	dir := t.TempDir()
	if err := slot.Init(dir); err != nil {
		t.Fatal(err)
	}
	first, _ := slot.current()
	defer first.Close()
	if err := slot.Init(dir + "/."); err != nil {
		t.Fatal(err)
	}
	if same, _ := slot.current(); same != first {
		t.Fatal("same state directory replaced runtime")
	}
	client := runtimeHTTPClient(t, first)
	resp, err := client.Get(runtimeHTTPBase + "events")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()

	if err := slot.Init(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	second, _ := slot.current()
	defer second.Close()
	if second.service == first.service {
		t.Fatal("changed state directory reused Service")
	}
	if fd, err := first.Connect(); fd != -1 || !errors.Is(err, errRuntimeClosed) {
		t.Fatalf("old Runtime.Connect = %d, %v", fd, err)
	}
	if _, err := io.ReadAll(resp.Body); err != nil {
		var timeout net.Error
		if errors.As(err, &timeout) && timeout.Timeout() {
			t.Fatalf("old SSE connection remained open: %v", err)
		}
	}
}
