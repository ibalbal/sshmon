package bypass

import "strings"

var virtualIfPrefixes = []string{
	"lo", "utun", "tun", "tap", "ppp", "ipsec", "awdl", "llw", "bridge", "docker", "veth", "br-", "virbr", "gif", "stf", "anpi", "wg", "tailscale", "feth", "vboxnet", "vmnet",
	"vethernet", "vbox", "zerotier", "wintun", "wireguard", "isatap", "teredo",
}

var virtualIfSubstrings = []string{
	"vethernet",
	"wsl",
	"default switch",
	"loopback",
	"npcap",
	"vmware",
	"vmnet",
	"virtualbox",
	"vbox",
	"tailscale",
	"zerotier",
	"hyper-v",
	"wintun",
	"wireguard",
	"isatap",
	"teredo",
	"docker",
	"bluetooth",
	"virtual adapter",
	"pseudo-interface",
	"wan miniport",
	"clash",
	"mihomo",
	"flclash",
	"sing-box",
	"singbox",
	"nekoray",
	"nekobox",
	"hiddify",
	"v2ray",
}

// IsVirtualInterfaceName reports whether an interface name looks like a TUN/VPN/virtual adapter.
func IsVirtualInterfaceName(name string) bool {
	lower := strings.ToLower(strings.TrimSpace(name))
	if lower == "" {
		return false
	}
	for _, pfx := range virtualIfPrefixes {
		if strings.HasPrefix(lower, pfx) {
			return true
		}
	}
	for _, sub := range virtualIfSubstrings {
		if strings.Contains(lower, sub) {
			return true
		}
	}
	return false
}
