package conn

import (
	"fmt"
	"strconv"
	"strings"
	"unicode"
)

func expandProxyCommand(command string, target ConnectionTarget) (string, error) {
	original := target.SSHConfigAlias
	if original == "" {
		original = target.Host
	}
	values := map[byte]string{
		'%': "%",
		'h': stripIPv6Brackets(target.Host),
		'p': strconv.Itoa(normalizePort(target.Port)),
		'r': target.Username,
		'n': original,
	}
	var result strings.Builder
	for i := 0; i < len(command); i++ {
		if command[i] != '%' {
			result.WriteByte(command[i])
			continue
		}
		i++
		if i == len(command) {
			return "", fmt.Errorf("%w: incomplete ProxyCommand percent expansion", ErrInvalidTarget)
		}
		token := command[i]
		value, ok := values[token]
		if !ok {
			return "", fmt.Errorf("%w: unsupported ProxyCommand token %%%c", ErrInvalidTarget, token)
		}
		if token != '%' && !safeProxyToken(value) {
			return "", fmt.Errorf("%w: unsafe value for ProxyCommand token %%%c", ErrInvalidTarget, token)
		}
		result.WriteString(value)
	}
	return result.String(), nil
}

// Expansions are literal and the command is evaluated by the user's shell.
// As OpenSSH does for its command-line host/user, reject inputs that could add
// shell syntax to the user's configured command.
func safeProxyToken(value string) bool {
	return !strings.HasPrefix(value, "-") && strings.IndexFunc(value, func(r rune) bool {
		return strings.ContainsRune("'\x60\"$\\;&<>|(){}*?!~#", r) || unicode.IsSpace(r) || unicode.IsControl(r)
	}) < 0
}
