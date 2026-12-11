package sshcore

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/pem"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/crypto/ssh"
)

func sanitizeKeyComment(comment string) string {
	comment = strings.TrimSpace(comment)
	comment = strings.Map(func(r rune) rune {
		if r == '\r' || r == '\n' || r == '\t' || r == 0 {
			return ' '
		}
		return r
	}, comment)
	comment = strings.TrimSpace(comment)
	if comment == "" {
		if host, err := os.Hostname(); err == nil && strings.TrimSpace(host) != "" {
			comment = "sshmon@" + strings.TrimSpace(host)
		} else {
			comment = "sshmon@local"
		}
	}
	return comment
}

// GenerateEd25519KeyPair generates a fresh Ed25519 SSH key pair in OpenSSH format.
// When savePath is non-empty, it safely writes the private key (0600) and "<savePath>.pub" (0644).
func GenerateEd25519KeyPair(comment, savePath string, overwrite bool) (GeneratedKeyPair, error) {
	cleanComment := sanitizeKeyComment(comment)
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return GeneratedKeyPair{}, fmt.Errorf("generate ed25519 key: %w", err)
	}
	sshPub, err := ssh.NewPublicKey(pub)
	if err != nil {
		return GeneratedKeyPair{}, fmt.Errorf("convert ed25519 public key: %w", err)
	}
	pemBlock, err := ssh.MarshalPrivateKey(priv, cleanComment)
	if err != nil {
		return GeneratedKeyPair{}, fmt.Errorf("marshal openssh private key: %w", err)
	}
	privPEM := string(pem.EncodeToMemory(pemBlock))
	pubLine := strings.TrimSpace(string(ssh.MarshalAuthorizedKey(sshPub)))
	if cleanComment != "" {
		pubLine += " " + cleanComment
	}
	fp := ssh.FingerprintSHA256(sshPub)

	out := GeneratedKeyPair{
		PublicKey:     pubLine,
		PrivateKeyPEM: privPEM,
		Fingerprint:   fp,
		Comment:       cleanComment,
	}

	savePath = strings.TrimSpace(savePath)
	if savePath != "" {
		if strings.ContainsAny(savePath, "\x00\r\n") {
			return GeneratedKeyPair{}, errors.New("invalid key save path")
		}
		privPath := ExpandPath(savePath)
		pubPath := privPath + ".pub"

		if !overwrite {
			if _, err := os.Stat(privPath); err == nil {
				return GeneratedKeyPair{}, fmt.Errorf("private key already exists: %s", privPath)
			}
			if _, err := os.Stat(pubPath); err == nil {
				return GeneratedKeyPair{}, fmt.Errorf("public key already exists: %s", pubPath)
			}
		}

		dir := filepath.Dir(privPath)
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return GeneratedKeyPair{}, fmt.Errorf("create key directory %s: %w", dir, err)
		}
		if err := writeFileWithMode(privPath, []byte(privPEM), 0o600); err != nil {
			return GeneratedKeyPair{}, fmt.Errorf("write private key %s: %w", privPath, err)
		}
		if err := writeFileWithMode(pubPath, []byte(pubLine+"\n"), 0o644); err != nil {
			return GeneratedKeyPair{}, fmt.Errorf("write public key %s: %w", pubPath, err)
		}
		out.PrivateKeyPath = privPath
		out.PublicKeyPath = pubPath
	}

	return out, nil
}

func writeFileWithMode(path string, data []byte, mode os.FileMode) error {
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, mode)
	if err != nil {
		return err
	}
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Chmod(mode); err != nil {
		_ = f.Close()
		return err
	}
	return f.Close()
}

// ValidateAuthorizedKeyLine validates a single-line OpenSSH public key and returns its canonical line and SHA256 fingerprint.
func ValidateAuthorizedKeyLine(rawLine string) (cleanLine string, fingerprint string, err error) {
	trimmed := strings.TrimSpace(rawLine)
	if trimmed == "" {
		return "", "", errors.New("public key is empty")
	}
	if strings.ContainsAny(trimmed, "\r\n\x00") {
		return "", "", errors.New("public key must be a single line")
	}
	pub, comment, _, rest, perr := ssh.ParseAuthorizedKey([]byte(trimmed))
	if perr != nil {
		return "", "", fmt.Errorf("invalid OpenSSH public key: %w", perr)
	}
	if len(bytes.TrimSpace(rest)) > 0 {
		return "", "", errors.New("public key contains trailing lines")
	}
	keyBody := strings.TrimSpace(string(ssh.MarshalAuthorizedKey(pub)))
	cleanComment := strings.TrimSpace(strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f {
			return -1
		}
		return r
	}, comment))
	if cleanComment != "" {
		cleanLine = keyBody + " " + cleanComment
	} else {
		cleanLine = keyBody
	}
	return cleanLine, ssh.FingerprintSHA256(pub), nil
}

// deployAuthorizedKeyScript reads the single-line public key exclusively from stdin
// so no key data or comment is ever interpolated into a shell command string.
const deployAuthorizedKeyScript = `umask 077
set -f
IFS= read -r key || [ -n "$key" ]
[ -n "$key" ] || { printf 'EMPTY_KEY\n' >&2; exit 2; }
mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
auth="$HOME/.ssh/authorized_keys"
touch "$auth" && chmod 600 "$auth"
set -- $key
key_body="$1 $2"
if grep -F -q -- "$key_body" "$auth" 2>/dev/null; then
  printf 'ALREADY_INSTALLED\n'
  exit 0
fi
if [ -s "$auth" ] && [ "$(tail -c 1 "$auth" | wc -l)" -eq 0 ]; then
  printf '\n' >> "$auth"
fi
printf '%s\n' "$key" >> "$auth"
printf 'INSTALLED\n'
`

// DeployPublicKey idempotently installs publicKeyLine into the remote user's ~/.ssh/authorized_keys
// using stdin delivery (zero shell injection) and strict permissions (0700 / 0600).
func DeployPublicKey(ctx context.Context, req ConnectionRequest, publicKeyLine string, opts DialOptions) (DeployKeyResult, error) {
	return DeployPublicKeyWithPool(ctx, nil, req, publicKeyLine, opts)
}

// DeployPublicKeyWithPool deploys a public key reusing pool when provided (or dialing standalone when nil).
func DeployPublicKeyWithPool(ctx context.Context, pool *Pool, req ConnectionRequest, publicKeyLine string, opts DialOptions) (DeployKeyResult, error) {
	return DeployPublicKeyWithCommand(publicKeyLine, func(command, input string) (string, error) {
		var client *ssh.Client
		if pool != nil {
			pc, err := pool.Acquire(ctx, req, opts)
			if err != nil {
				return "", err
			}
			defer pc.Release()
			client = pc.Client()
		} else {
			dialed, err := dialSSHClient(ctx, req, opts)
			if err != nil {
				return "", err
			}
			defer dialed.closeAll()
			client = dialed.client
		}
		return runDeploySSHCommand(ctx, client, command, input)
	})
}

// DeployPublicKeyWithCommand shares key validation, script and result handling
// with engines that run remote commands using a different transport.
func DeployPublicKeyWithCommand(publicKeyLine string, run func(command, input string) (string, error)) (DeployKeyResult, error) {
	key, err := PreparePublicKeyDeployment(publicKeyLine)
	if err != nil {
		return DeployKeyResult{Message: err.Error()}, err
	}
	return key.deployWithCommand(run)
}

// PublicKeyDeployment holds the canonical public key material for deployment.
type PublicKeyDeployment struct {
	line        string
	fingerprint string
}

// PreparePublicKeyDeployment validates the key before dialing or requesting authentication.
func PreparePublicKeyDeployment(publicKeyLine string) (PublicKeyDeployment, error) {
	cleanLine, fp, err := ValidateAuthorizedKeyLine(publicKeyLine)
	if err != nil {
		return PublicKeyDeployment{}, err
	}
	return PublicKeyDeployment{line: cleanLine, fingerprint: fp}, nil
}

// Fingerprint returns the SHA256 fingerprint of the validated key.
func (key PublicKeyDeployment) Fingerprint() string { return key.fingerprint }

// DeployOnClient installs the key over a connection already leased by the caller.
// The caller retains ownership of the lease.
func (key PublicKeyDeployment) DeployOnClient(ctx context.Context, pc *PooledClient) (DeployKeyResult, error) {
	return key.deployWithCommand(func(command, input string) (string, error) {
		client := pc.Client()
		if client == nil {
			return "", errors.New("SSH connection lease has no client")
		}
		return runDeploySSHCommand(ctx, client, command, input)
	})
}

func (key PublicKeyDeployment) deployWithCommand(run func(command, input string) (string, error)) (DeployKeyResult, error) {
	if key.line == "" {
		err := errors.New("public key deployment was not prepared")
		return DeployKeyResult{Message: err.Error()}, err
	}
	// Keep the script a single shell argument, including its printf quotes
	// and backslash escapes.
	script := strings.ReplaceAll(deployAuthorizedKeyScript, "'", "'\\''")
	stdout, err := run("LC_ALL=C sh -c '"+script+"'", key.line+"\n")
	if err != nil {
		return DeployKeyResult{Fingerprint: key.fingerprint, Message: err.Error()}, err
	}
	if strings.Contains(stdout, "ALREADY_INSTALLED") {
		return DeployKeyResult{
			OK:               true,
			AlreadyInstalled: true,
			Fingerprint:      key.fingerprint,
			Message:          "公钥已存在于远端 authorized_keys",
		}, nil
	}
	return DeployKeyResult{
		OK:          true,
		Fingerprint: key.fingerprint,
		Message:     "公钥已成功部署至远端 authorized_keys",
	}, nil
}

func runDeploySSHCommand(ctx context.Context, client *ssh.Client, command, input string) (string, error) {
	sess, err := client.NewSession()
	if err != nil {
		return "", err
	}
	defer sess.Close()

	var stdout, stderr bytes.Buffer
	sess.Stdin = strings.NewReader(input)
	sess.Stdout = &stdout
	sess.Stderr = &stderr

	done := make(chan error, 1)
	go func() { done <- sess.Run(command) }()
	select {
	case <-ctx.Done():
		_ = sess.Close()
		return "", ctx.Err()
	case err := <-done:
		if err != nil {
			if msg := strings.TrimSpace(stderr.String()); msg != "" {
				return "", errors.New(msg)
			}
			return "", err
		}
		return stdout.String(), nil
	}
}
