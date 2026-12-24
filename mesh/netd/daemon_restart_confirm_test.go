package netd

import (
	"bytes"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
)

// A replacement counts only once the new file is complete: the same stamp in
// two consecutive checks, and executable. An install's intermediate states
// (a file still being written, or not yet executable) do not exit 76.
func TestReplacementWaitsForAStableExecutableFile(t *testing.T) {
	d, exe := restartDaemon(t)
	writeExecutable(t, exe, "partial")
	d.checkExecutable()
	if shutdownRequested(d) {
		t.Fatal("a file seen once counted as a replacement")
	}
	writeExecutable(t, exe, "partial, longer")
	d.checkExecutable()
	if shutdownRequested(d) {
		t.Fatal("a file that changed between checks counted as a replacement")
	}

	tmp := exe + ".new"
	if err := os.WriteFile(tmp, []byte("complete, not yet executable"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(tmp, exe); err != nil {
		t.Fatal(err)
	}
	observeReplacement(d)
	if shutdownRequested(d) {
		t.Fatal("a file without execute permission counted as a replacement")
	}
	if err := os.Chmod(exe, 0o755); err != nil {
		t.Fatal(err)
	}
	observeReplacement(d)
	if !shutdownRequested(d) || !d.BinaryReplaced() {
		t.Fatal("a stable executable replacement did not restart the idle daemon")
	}
}

// The image is the file the process started from, recorded before the lock
// wait: a file replaced while netd waited for the lock is a replacement.
func TestImageRecordedBeforeTheLockWaitSeesAReplacementDuringTheWait(t *testing.T) {
	exe := filepath.Join(t.TempDir(), "sshmon-netd")
	writeExecutable(t, exe, "build 1")
	image := startedImage(t, exe)
	writeExecutable(t, exe, "build 2")

	d, err := NewDaemon(t.Context(), Config{
		StateDir: t.TempDir(), ControlSocket: filepath.Join(testkit.ShortSocketTempDir(t), "w.sock"),
		LANMulticastPort: -1, Executable: image,
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = d.Close() })
	if err := d.Start(); err != nil {
		t.Fatal(err)
	}
	observeReplacement(d)
	if !shutdownRequested(d) || !d.BinaryReplaced() {
		t.Fatal("a file replaced during the lock wait was taken as this process's own image")
	}
}

// A launch reserved when the replacement was found and then failing (start
// failure, or its grant revoked) releases the reservation; that release is a
// change the restart waits for, so the idle daemon restarts.
func TestReleasedLaunchReservationRestartsAPendingDaemon(t *testing.T) {
	d, exe := restartDaemon(t)
	started, release := make(chan struct{}), make(chan struct{})
	done := make(chan error, 1)
	go func() {
		_, _, err := d.ptyManager.GetOrCreate("launching", ptyhost.Caller{Local: true}, ptyhost.CreateOptions{
			Starter: func(_, _ uint16, _ ptyhost.LaunchSpec) (ptyhost.Handle, error) {
				close(started)
				<-release
				return nil, errors.New("launch failed")
			},
		})
		done <- err
	}()
	<-started
	writeExecutable(t, exe, "build 2")
	observeReplacement(d)
	if shutdownRequested(d) {
		t.Fatal("restarted with a launch in progress")
	}
	close(release)
	if err := <-done; err == nil {
		t.Fatal("the launch was expected to fail")
	}
	if !shutdownRequested(d) || !d.BinaryReplaced() {
		t.Fatal("the released reservation did not restart the pending daemon")
	}
}

// controlRequest sends one request to the control handler as the App does,
// with the control protocol header.
func controlRequest(d *Daemon, method string, body []byte) *httptest.ResponseRecorder {
	req := httptest.NewRequest(method, "/v1/restart", bytes.NewReader(body))
	req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
	rec := httptest.NewRecorder()
	d.ControlHandler().ServeHTTP(rec, req)
	return rec
}

func postRestart(t *testing.T, d *Daemon, confirmed []string) *httptest.ResponseRecorder {
	t.Helper()
	body, err := json.Marshal(map[string][]string{"confirmedSessions": confirmed})
	if err != nil {
		t.Fatal(err)
	}
	return controlRequest(d, http.MethodPost, body)
}

// "Restart now" restarts only if the live sessions are exactly the ones the
// user confirmed. Otherwise it answers 409 sessionsChanged and changes nothing.
func TestConfirmedRestartRequiresTheConfirmedSessions(t *testing.T) {
	d, exe := restartDaemon(t)
	fakeSession(t, d, "one")
	fakeSession(t, d, "two")
	writeExecutable(t, exe, "build 2")
	observeReplacement(d)

	for _, confirmed := range [][]string{{"one"}, {"one", "two", "three"}, {}} {
		rec := postRestart(t, d, confirmed)
		var failure struct {
			Code string `json:"code"`
		}
		if err := json.Unmarshal(rec.Body.Bytes(), &failure); err != nil || rec.Code != http.StatusConflict || failure.Code != "sessionsChanged" {
			t.Fatalf("restart confirming %v = %d %s; want 409 sessionsChanged", confirmed, rec.Code, rec.Body.String())
		}
		if shutdownRequested(d) || d.ptyManager.ActiveCount() != 2 {
			t.Fatalf("refused restart confirming %v still acted", confirmed)
		}
	}

	if rec := postRestart(t, d, []string{"two", "one"}); rec.Code != http.StatusOK {
		t.Fatalf("restart confirming the live sessions = %d %s; want 200", rec.Code, rec.Body.String())
	}
	if !shutdownRequested(d) || !d.BinaryReplaced() {
		t.Fatal("confirmed restart did not shut down for exit 76")
	}
	if _, _, err := d.ptyManager.GetOrCreate("late", ptyhost.Caller{Local: true}, ptyhost.CreateOptions{}); !errors.Is(err, ptyhost.ErrHostSealed) {
		t.Fatalf("session launch after a confirmed restart: %v, want ErrHostSealed", err)
	}
}

func TestConfirmedRestartRejectsOtherMethodsAndMalformedBodies(t *testing.T) {
	d, _ := restartDaemon(t)
	rec := controlRequest(d, http.MethodGet, nil)
	if rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("GET /v1/restart = %d, want 405", rec.Code)
	}
	rec = controlRequest(d, http.MethodPost, []byte(`{"confirmedSessions":"one"}`))
	if rec.Code != http.StatusBadRequest || shutdownRequested(d) {
		t.Fatalf("malformed restart = %d, shutdown %v; want 400 and no restart", rec.Code, shutdownRequested(d))
	}
}
