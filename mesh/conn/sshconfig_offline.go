package conn

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/user"
	"path/filepath"
	"strings"
)

const (
	maxSSHConfigSnapshotFiles = 256
	maxSSHConfigFileBytes     = 1 << 20
	maxSSHConfigIncludeDepth  = 16
)

// offlineResolver snapshots the config read by ssh -G. Invoking ssh with -F
// disables its ordinary reads, so every Include must also point into the
// snapshot. This lets OpenSSH evaluate Host and static Match syntax itself
// without evaluating commands or canonicalizing any hostname.
func (r *OpenSSHConfigResolver) offlineResolver(ctx context.Context) (*OpenSSHConfigResolver, func(), error) {
	localUser, err := user.Current()
	if err != nil {
		return nil, nil, err
	}
	dir, err := os.MkdirTemp("", "airtty-ssh-config-")
	if err != nil {
		return nil, nil, err
	}
	cleanup := func() { _ = os.RemoveAll(dir) }
	snapshot := sshConfigSnapshot{dir: dir, home: localUser.HomeDir}
	userDir := filepath.Join(snapshot.home, ".ssh")
	systemDir := filepath.Join(string(filepath.Separator), "etc", "ssh")
	sources := []string{filepath.Join(userDir, "config"), filepath.Join(systemDir, "ssh_config")}
	bases := []string{userDir, systemDir}
	if r.configFile != "" {
		sources, bases = []string{r.configFile}, []string{userDir}
	}

	// Start each root under Host * just as OpenSSH starts a separate config read.
	var root strings.Builder
	for i, source := range sources {
		path, err := snapshot.copyFile(ctx, source, bases[i], 0)
		if errors.Is(err, os.ErrNotExist) && r.configFile == "" {
			continue
		}
		if err != nil {
			cleanup()
			return nil, nil, err
		}
		fmt.Fprintf(&root, "Host *\nInclude \"%s\"\n", path)
	}
	config := filepath.Join(dir, "config")
	if err := os.WriteFile(config, []byte(root.String()), 0600); err != nil {
		cleanup()
		return nil, nil, err
	}

	return &OpenSSHConfigResolver{
		binary: r.binary, configFile: config, offline: true,
		timeout: r.timeout, outputLimit: r.outputLimit, now: r.now, run: r.run,
	}, cleanup, nil
}

type sshConfigSnapshot struct {
	dir   string
	home  string
	files int
}

func (s *sshConfigSnapshot) copyFile(ctx context.Context, path, base string, depth int) (string, error) {
	if err := ctx.Err(); err != nil {
		return "", err
	}
	if s.files >= maxSSHConfigSnapshotFiles || depth > maxSSHConfigIncludeDepth {
		return "", fmt.Errorf("%w: ssh_config include limit exceeded", ErrInvalidTarget)
	}
	info, err := os.Stat(path)
	if err != nil {
		return "", err
	}
	if !info.Mode().IsRegular() || info.Size() > maxSSHConfigFileBytes {
		return "", fmt.Errorf("%w: ssh_config must be a regular file within the size limit", ErrInvalidTarget)
	}
	source, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer source.Close()

	s.files++
	destination := filepath.Join(s.dir, fmt.Sprintf("include-%d", s.files))
	var content strings.Builder
	scan := bufio.NewScanner(io.LimitReader(source, maxSSHConfigFileBytes+1))
	scan.Buffer(make([]byte, 4096), maxSSHConfigFileBytes)
	for scan.Scan() {
		line := scan.Text()
		if strings.ContainsRune(line, 0) {
			return "", fmt.Errorf("%w: invalid ssh_config line", ErrInvalidTarget)
		}
		keyword, value := sshConfigDirective(line)
		switch keyword {
		case "include":
			if err := s.writeIncludes(ctx, &content, value, base, depth); err != nil {
				return "", err
			}
		case "match":
			words, err := sshConfigWords(value)
			if err != nil {
				return "", err
			}
			for _, word := range words {
				if strings.HasPrefix(word, "#") {
					break
				}
				criterion, _, _ := strings.Cut(strings.TrimPrefix(word, "!"), "=")
				if strings.EqualFold(criterion, "exec") {
					return "", fmt.Errorf("%w: engine options cannot evaluate ssh_config Match exec", ErrInvalidTarget)
				}
			}
			fallthrough
		default:
			content.WriteString(line)
			content.WriteByte('\n')
		}
	}
	if err := scan.Err(); err != nil {
		return "", err
	}
	return destination, os.WriteFile(destination, []byte(content.String()), 0600)
}

func (s *sshConfigSnapshot) writeIncludes(ctx context.Context, dst *strings.Builder, value, base string, depth int) error {
	paths, err := sshConfigWords(value)
	if err != nil {
		return err
	}
	for _, pattern := range paths {
		// Dynamic expansions are evaluated by OpenSSH with per-alias context.
		// Do not let the probe open a file outside the checked snapshot.
		if strings.ContainsAny(pattern, "%$") || (strings.HasPrefix(pattern, "~") && !strings.HasPrefix(pattern, "~/")) {
			return fmt.Errorf("%w: engine options cannot resolve a dynamic ssh_config Include", ErrInvalidTarget)
		}
		if rel, ok := strings.CutPrefix(pattern, "~/"); ok {
			pattern = filepath.Join(s.home, rel)
		} else if !filepath.IsAbs(pattern) {
			pattern = filepath.Join(base, pattern)
		}
		matches, err := filepath.Glob(pattern)
		if err != nil {
			return fmt.Errorf("%w: invalid ssh_config Include pattern", ErrInvalidTarget)
		}
		for _, match := range matches {
			path, err := s.copyFile(ctx, match, base, depth+1)
			if err != nil {
				return err
			}
			fmt.Fprintf(dst, "Include \"%s\"\n", path)
		}
	}
	return nil
}

func sshConfigDirective(line string) (string, string) {
	line = strings.TrimLeft(line, " \t\r\n")
	// OpenSSH allows double-quoted keywords as well as keyword=value.
	if rest, ok := strings.CutPrefix(line, "\""); ok {
		keyword, value, found := strings.Cut(rest, "\"")
		if found {
			return strings.ToLower(keyword), strings.TrimLeft(value, " \t\r\n")
		}
	}
	i := strings.IndexAny(line, " =\t\r\n\"")
	if i < 0 {
		return strings.ToLower(line), ""
	}
	value := strings.TrimLeft(line[i:], " \t\r\n")
	return strings.ToLower(line[:i]), strings.TrimLeft(strings.TrimPrefix(value, "="), " \t\r\n")
}

// sshConfigWords lexes Include paths and Match attributes. OpenSSH still
// evaluates all other directives in the snapshot.
func sshConfigWords(text string) ([]string, error) {
	var words []string
	var word strings.Builder
	var quote byte
	started := false
	for i := 0; i < len(text); i++ {
		c := text[i]
		switch {
		case c == '\\' && i+1 < len(text) && strings.ContainsRune(" \\ '\"", rune(text[i+1])):
			i++
			word.WriteByte(text[i])
		case quote != 0 && c == quote:
			quote = 0
		case quote != 0:
			word.WriteByte(c)
		case c == '\'' || c == '"':
			quote = c
		case c == '#' && !started:
			return words, nil
		case strings.ContainsRune(" \t\r\n", rune(c)):
			if started {
				words = append(words, word.String())
				word.Reset()
			}
			started = false
			continue
		default:
			word.WriteByte(c)
		}
		started = true
	}
	if quote != 0 {
		return nil, fmt.Errorf("%w: invalid ssh_config quoting", ErrInvalidTarget)
	}
	if started {
		words = append(words, word.String())
	}
	return words, nil
}
