package ptyhost

import (
	"strconv"
	"testing"
)

func TestHostTerminationHistoryBoundedByEpoch(t *testing.T) {
	host := NewHost()
	remove := func(id string) {
		session := &Session{id: id}
		host.sessions[id] = session
		if got, terminated := host.LookupForResume(id); got != session || terminated {
			t.Fatalf("live ID %q classified as terminated or missing", id)
		}
		host.Remove(id, session)
	}
	issued := host.NewSessionID()
	remove(issued)
	for i := 0; i <= terminatedSessionLimit; i++ {
		remove(strconv.Itoa(i))
	}
	for id, want := range map[string]bool{issued: true, "0": false, "1": true, "unknown": false} {
		if got, terminated := host.LookupForResume(id); got != nil || terminated != want {
			t.Fatalf("removed ID %q terminated=%v, want %v", id, terminated, want)
		}
	}
	if _, terminated := NewHost().LookupForResume(issued); terminated {
		t.Fatal("old termination crossed host epochs")
	}
}
