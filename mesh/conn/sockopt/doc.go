// Package sockopt is the single place that sets per-socket QoS options for
// AirTTY connections (TCP for SSH/forwards, UDP for magicsock).
//
// It only touches the socket it is given. It never changes routes, DNS,
// proxies or firewall rules on the host.
package sockopt
