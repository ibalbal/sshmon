//go:build !darwin && !linux

package sockopt

// Only Darwin and Linux set TCP_NOTSENT_LOWAT. Go's TCP dialer enables
// TCP_NODELAY by default, and ApplySSHTransportTCP sets it explicitly.
func applySSHTransportFD(uintptr) {}

func applyUDPFD(uintptr) {}
