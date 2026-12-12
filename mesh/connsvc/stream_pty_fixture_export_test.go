//go:build darwin || linux

package connsvc

import (
	"testing"

	"golang.org/x/crypto/ssh"
)

// The external test imports netd, which itself imports connsvc. Expose the
// existing SSH server fixture to that test without changing production APIs.
func StartPTYTestSSHD(t *testing.T) (string, ssh.PublicKey, <-chan ssh.Channel, string) {
	t.Helper()
	f := newPTYSSHFixture(t, "", nil)
	return f.addr, f.key, f.shells, ptyGreeting
}
