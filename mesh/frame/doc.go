// Package frame holds the wire codecs shared by netd, ptyhost, connsvc, and mobile:
// the 5-byte PTY/exec frame (1-byte type + 4-byte big-endian length + payload) and
// newline-delimited JSON headers used to open Mesh streams.
package frame
