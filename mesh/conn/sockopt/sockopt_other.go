//go:build !darwin && !linux

package sockopt

func applyLowDelayFD(uintptr) {}

func applyUDPFD(uintptr) {}
