//go:build unix && !darwin

package mobile

func setClientSocketOptions(int) error { return nil }
