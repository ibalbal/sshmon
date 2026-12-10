// Package sockopt sets per-socket transport options for AirTTY
// (TCP for SSH and UDP for magicsock).
//
// It only touches the socket it is given. It never changes routes, DNS,
// proxies or firewall rules on the host.
package sockopt
