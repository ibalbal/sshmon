package ptyhost

import (
	"errors"
	"fmt"
	"maps"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
)

func createSession(t *testing.T, host *Host, caller Caller, id string, opts CreateOptions) *Session {
	t.Helper()
	s, reused, err := host.GetOrCreate(id, caller, opts)
	if err != nil || reused {
		t.Fatalf("create %s: reused=%t err=%v", id, reused, err)
	}
	return s
}

func TestPTYAccessByOpenerAndCaller(t *testing.T) {
	local := Caller{Local: true, UserID: "owner", DeviceName: "Mac"}
	own := Caller{UserID: "owner", DeviceName: "iPhone"}
	wrongAccountOwner := Caller{UserID: "other-owner", DeviceName: "StrangerMac"}
	shared := Caller{IsGuest: true, OwnerUserID: "owner", UserID: "guest", GrantID: "a", ShareID: "qa", DeviceName: "iPad"}
	otherGuest := Caller{IsGuest: true, OwnerUserID: "owner", UserID: "guest2", GrantID: "b", ShareID: "qa"}
	otherGrant, wrongAccount := shared, shared
	otherGrant.GrantID = "b"
	wrongAccount.UserID = "guest2"
	other := Caller{IsGuest: true, OwnerUserID: "owner", UserID: "guest", GrantID: "c", ShareID: "other"}
	for _, tc := range []struct {
		kind, actor                     string
		opener, caller                  Caller
		view, rename, terminate, attach bool
	}{
		{"thisDevice", "local", local, local, true, true, true, true},
		{"thisDevice", "own", local, own, true, true, true, true},
		{"thisDevice", "wrongAccountOwner", local, wrongAccountOwner, false, false, false, false},
		{"thisDevice", "guest", local, shared, false, false, false, false},
		{"thisDevice", "sameShareOtherGuest", local, otherGuest, false, false, false, false},
		{"thisDevice", "other", local, other, false, false, false, false},
		{"ownDevice", "local", own, local, true, true, true, true},
		{"ownDevice", "own", own, own, true, true, true, true},
		{"ownDevice", "wrongAccountOwner", own, wrongAccountOwner, false, false, false, false},
		{"ownDevice", "guest", own, shared, false, false, false, false},
		{"ownDevice", "sameShareOtherGuest", own, otherGuest, false, false, false, false},
		{"ownDevice", "other", own, other, false, false, false, false},
		{"share", "local", shared, local, true, true, true, true},
		{"share", "own", shared, own, true, true, true, true},
		{"share", "wrongAccountOwner", shared, wrongAccountOwner, false, false, false, false},
		{"share", "guest", shared, shared, true, true, true, true},
		{"share", "sameShareOtherGuest", shared, otherGuest, false, false, false, false},
		{"share", "other", shared, other, false, false, false, false},
		{"share", "sameGrantOtherAccount", shared, wrongAccount, false, false, false, false},
		{"share", "sameAccountOtherGrant", shared, otherGrant, false, false, false, false},
	} {
		t.Run(tc.kind+"/"+tc.actor, func(t *testing.T) {
			m, _, _, _ := newStubPTYManager(64)
			defer m.CloseAll()
			s := createSession(t, m, tc.opener, "id", CreateOptions{})
			control := func(action string) proto.PTYCtrlResponse {
				return m.HandleCtrlRequest(tc.caller, proto.PTYCtrlRequest{Action: action, SessionID: s.ID(), Name: "manual"})
			}
			if r := control(proto.PTYCtrlListInfo); !r.OK || (len(r.Infos) == 1) != tc.view || tc.view && (r.Infos[0].Opener.Kind != tc.kind || r.Infos[0].Opener.DeviceName != tc.opener.DeviceName) {
				t.Errorf("view %+v", r)
			}
			if err := s.AuthorizeCaller(tc.caller); (err == nil) != tc.attach || !tc.attach && !errors.Is(err, ErrCallerDenied) {
				t.Errorf("attach error=%v", err)
			}
			if r := control(proto.PTYCtrlRenameSession); r.OK != tc.rename || !r.OK && r.DenyReason != proto.DenyNotPermitted {
				t.Errorf("rename %+v", r)
			}
			if r := control(proto.PTYCtrlTerminateSession); r.OK != tc.terminate || !r.OK && r.DenyReason != proto.DenyNotPermitted || (m.Lookup(s.ID()) == nil) != tc.terminate {
				t.Errorf("terminate %+v", r)
			}
		})
	}
}

func TestPTYRejectsGuestWithoutShareID(t *testing.T) {
	m, _, _, _ := newStubPTYManager(64)
	defer m.CloseAll()
	guest := Caller{IsGuest: true, UserID: "guest", GrantID: "grant"}
	if _, _, err := m.GetOrCreate("invalid", guest, CreateOptions{}); !errors.Is(err, ErrCallerDenied) {
		t.Fatalf("guest with no share ID: %v", err)
	}
}

func TestPTYNumberingRenameAndLabelValidation(t *testing.T) {
	m, _, _, _ := newStubPTYManager(64)
	defer m.CloseAll()
	owner := Caller{Local: true, DeviceName: "Mac"}
	makeDB := func(id, want string) *Session {
		t.Helper()
		s := createSession(t, m, owner, id, CreateOptions{Name: "prod-db"})
		if s.name != want || !s.nameIsDefault {
			t.Fatalf("name %q want %q", s.name, want)
		}
		return s
	}
	one := makeDB("one", "prod-db")
	two := makeDB("two", "prod-db 2")
	three := makeDB("three", "prod-db 3")
	m.TerminateSession(two.ID())
	makeDB("four", "prod-db 2")
	one.pty.(*testkit.FakePTYHandle).Finish(12)
	if code := one.WaitExit(); code != 12 {
		t.Fatalf("exit %d", code)
	}
	makeDB("five", "prod-db")
	rename := func(name string) proto.PTYCtrlResponse {
		return m.HandleCtrlRequest(owner, proto.PTYCtrlRequest{Action: proto.PTYCtrlRenameSession, SessionID: three.ID(), Name: name})
	}
	if r := rename(" prod-db "); !r.OK || r.Info.Name != "prod-db" || r.Info.NameIsDefault {
		t.Fatalf("manual duplicate %+v", r)
	}
	if r := rename(""); !r.OK || r.Info.Name != "prod-db 3" || !r.Info.NameIsDefault {
		t.Fatalf("restore %+v", r)
	}
	if r := rename(strings.Repeat("好", 65)); r.ErrorCode != proto.StreamOpenInvalidRequest {
		t.Fatalf("overlong %+v", r)
	}
	labels := map[string]string{" untouched ": " val ", strings.Repeat("k", 64): strings.Repeat("v", 256)}
	labeled := createSession(t, m, owner, "labels", CreateOptions{Labels: labels})
	if !maps.Equal(labeled.labels, labels) || labeled.name != "Mac" {
		t.Fatalf("labels or name %v %q", labeled.labels, labeled.name)
	}
	for len(labels) < 33 {
		labels[fmt.Sprint(len(labels))] = ""
	}
	for _, bad := range []map[string]string{labels, {strings.Repeat("字", 22): "ok"}, {"k": strings.Repeat("字", 86)}} {
		r := m.HandleCtrlRequest(owner, proto.PTYCtrlRequest{Action: proto.PTYCtrlCreateSession, Labels: bad})
		if r.OK || r.ErrorCode != proto.StreamOpenInvalidRequest {
			t.Fatalf("invalid labels %+v", r)
		}
	}
	if len(labeled.labels) != 2 {
		t.Fatal("labels aliased the ticket map")
	}
}

func TestPTYShareAndHostSessionLimits(t *testing.T) {
	m, _, _, _ := newStubPTYManager(64)
	defer m.CloseAll()
	guest := Caller{IsGuest: true, UserID: "u", GrantID: "grant", ShareID: "qa"}
	guest.GrantExpiresAt = time.Now().Add(time.Hour).Unix()
	for i := range 8 {
		guest.UserID = fmt.Sprintf("guest-%d", i)
		guest.GrantID = fmt.Sprintf("grant-%d", i)
		createSession(t, m, guest, fmt.Sprint(i), CreateOptions{})
	}
	assertMax := func(c Caller) {
		t.Helper()
		if r := m.HandleCtrlRequest(c, proto.PTYCtrlRequest{Action: proto.PTYCtrlCreateSession}); r.OK || r.ErrorCode != proto.StreamOpenMaxSessions {
			t.Fatalf("quota %+v", r)
		}
	}
	assertMax(guest)
	guest.ShareID = "other"
	createSession(t, m, guest, "other", CreateOptions{})
	owner := Caller{Local: true}
	for i := range 55 {
		createSession(t, m, owner, fmt.Sprintf("owner-%d", i), CreateOptions{})
	}
	assertMax(owner)
}

func TestPTYShareRevokedDuringLaunch(t *testing.T) {
	m := NewHost()
	defer m.CloseAll()
	started, release := make(chan struct{}), make(chan struct{})
	out := make(chan error, 1)
	guest := Caller{IsGuest: true, UserID: "u", GrantID: "grant", ShareID: "qa"}
	h := testkit.NewFakePTYHandle()
	go func() {
		_, _, err := m.GetOrCreate("pending", guest, CreateOptions{Starter: func(_, _ uint16, _ LaunchSpec) (Handle, error) {
			close(started)
			<-release
			return h, nil
		}})
		out <- err
	}()
	<-started
	m.RevokeByGrantOrShare("", "qa")
	close(release)
	if err := <-out; !errors.Is(err, ErrCallerDenied) || m.ActiveCount() != 0 || m.TotalRingBytes() != 0 {
		t.Fatalf("revoked launch: %v", err)
	}
	select {
	case <-h.WaitDone:
	default:
		t.Fatal("revoked launch still running")
	}
}
