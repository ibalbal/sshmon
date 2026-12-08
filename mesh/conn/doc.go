// Package conn defines the AirTTY connection kernel's target, routing, trust,
// prompt and lifecycle contracts shared by daemon and in-process hosts.
// Implementations and caller migration belong to subsequent task cards.
//
// 本包及子包禁止修改系统网络配置。
// TUN bypass may bind individual sockets; it must never mutate system routes,
// DNS, proxy settings or firewall configuration.
package conn
