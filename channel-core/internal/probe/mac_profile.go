package probe

import (
	"context"
	"encoding/xml"
	"errors"
	"os/exec"
	"strings"
)

type plistNode struct {
	XMLName  xml.Name
	Text     string      `xml:",chardata"`
	Children []plistNode `xml:",any"`
}

func (n plistNode) get(key string) plistNode {
	if n.XMLName.Local != "dict" {
		return plistNode{}
	}
	for i := 0; i+1 < len(n.Children); i += 2 {
		if n.Children[i].XMLName.Local == "key" && n.Children[i].Text == key {
			return n.Children[i+1]
		}
	}
	return plistNode{}
}

// MacServiceProfile reads connection metadata only. It never queries Keychain,
// imports stored secrets, starts the system VPN or changes its preferences.
func MacServiceProfile(ctx context.Context, name string) (Profile, error) {
	output, err := exec.CommandContext(ctx, "/usr/bin/plutil", "-convert", "xml1", "-o", "-", "/Library/Preferences/SystemConfiguration/preferences.plist").Output()
	if err != nil {
		return Profile{}, errors.New("cannot read macOS VPN configuration metadata")
	}
	defer clear(output)
	return macProfileXML(output, name)
}

func macProfileXML(data []byte, name string) (Profile, error) {
	var root plistNode
	if err := xml.Unmarshal(data, &root); err != nil || len(root.Children) == 0 {
		return Profile{}, errors.New("invalid macOS network configuration")
	}
	services := root.Children[0].get("NetworkServices")
	for i := 1; i < len(services.Children); i += 2 {
		service := services.Children[i]
		if service.get("UserDefinedName").Text != name {
			continue
		}
		if service.get("Interface").get("Type").Text != "IPSec" {
			return Profile{}, errors.New("selected service is not Cisco IPSec; IKEv2 and L2TP need their own adapters")
		}
		ipsec := service.get("IPSec")
		if ipsec.get("AuthenticationMethod").Text != "SharedSecret" {
			return Profile{}, errors.New("this prototype requires a shared-secret Cisco IPSec profile")
		}
		if ipsec.get("XAuthEnabled").Text != "1" && ipsec.get("XAuthEnabled").XMLName.Local != "true" {
			return Profile{}, errors.New("this prototype requires XAuth")
		}
		gateway := strings.TrimSpace(ipsec.get("RemoteAddress").Text)
		if gateway == "" {
			return Profile{}, errors.New("selected IPSec service has no gateway")
		}
		return Profile{Gateway: gateway, Group: ipsec.get("LocalIdentifier").Text, Username: ipsec.get("XAuthName").Text}, nil
	}
	return Profile{}, errors.New("no matching macOS VPN service")
}
