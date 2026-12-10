package openssh

import (
	"errors"
	"strings"

	"sshmon/mesh/conn"
)

func endpointTrust(store *conn.FileTrustStore, host string, port int, scope string) (knownHosts, alias string, err error) {
	files, err := store.KnownHostsFiles(host, port)
	if err != nil {
		return "", "", err
	}
	for i, file := range files {
		if !validConfigLiteral(file) {
			return "", "", errors.New("invalid OpenSSH known_hosts path")
		}
		files[i] = configLiteral(strings.ReplaceAll(file, "%", "%%"))
	}
	if scope != "" {
		alias = host
	}
	return strings.Join(files, " "), alias, nil
}
