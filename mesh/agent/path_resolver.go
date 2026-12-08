package agent

import (
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
)

const (
	// DisableLoginShellProbeEnv disables the bounded login-shell PATH fallback
	// when set to "1", "true", or "yes" (case-insensitive).
	DisableLoginShellProbeEnv = "AIRTTY_DISABLE_LOGIN_SHELL_PROBE"

	maxPathEntries       = 256
	maxVersionedNodeDirs = 64
	maxNVMAliasDepth     = 8
)

type pathResolverConfig struct {
	goos           string
	pathListSep    string
	getenv         func(string) string
	userHomeDir    func() (string, error)
	stat           func(string) (fs.FileInfo, error)
	readDir        func(string) ([]fs.DirEntry, error)
	readFile       func(string) ([]byte, error)
	loginShellPath func(shell, homeDir string) string
}

func defaultPathResolverConfig() pathResolverConfig {
	return pathResolverConfig{
		goos:           runtime.GOOS,
		pathListSep:    string(os.PathListSeparator),
		getenv:         os.Getenv,
		userHomeDir:    os.UserHomeDir,
		stat:           os.Stat,
		readDir:        os.ReadDir,
		readFile:       os.ReadFile,
		loginShellPath: probeCachedLoginShellPATH,
	}
}

// EnrichedPATH returns a deduplicated PATH string preserving explicit basePath
// precedence first and appending standard package-manager, user-local, and
// highest-semver NVM/FNM bin directories for homeDir. Never spawns a shell.
func EnrichedPATH(basePath, homeDir string) string {
	return defaultPathResolverConfig().enrichedPATH(basePath, homeDir)
}

// ResolveBinaryPath resolves file on PATH enriched with common non-system CLI
// directories, falling back to a cached bounded login-shell PATH probe (1.5s)
// unless AIRTTY_DISABLE_LOGIN_SHELL_PROBE disables it.
func ResolveBinaryPath(file string) (string, error) {
	return defaultPathResolverConfig().resolveBinaryPath(file)
}

// buildExecEnv copies baseEnv and merges filepath.Dir(binaryName) (when absolute)
// plus EnrichedPATH into PATH without mutating any other env vars (incl. proxies).
func buildExecEnv(baseEnv []string, binaryName string) []string {
	return defaultPathResolverConfig().buildExecEnv(baseEnv, binaryName)
}

func (c pathResolverConfig) buildExecEnv(baseEnv []string, binaryName string) []string {
	homeDir := c.resolvedHomeDir()
	pathIdx, basePath, pathKey := -1, "", "PATH"
	out := make([]string, len(baseEnv))
	for i, entry := range baseEnv {
		out[i] = entry
		k, v, ok := strings.Cut(entry, "=")
		if ok && (k == "PATH" || (c.goos == "windows" && strings.EqualFold(k, "PATH"))) {
			pathIdx, pathKey, basePath = i, k, v
		}
	}

	extraFirst := ""
	if c.isAbsPath(binaryName) {
		extraFirst = filepath.Dir(binaryName)
	}
	extraTail := ""
	if c.getenv != nil && !c.loginShellDisabled() {
		if val, ok := lookupLoginShellCache(c.effectiveShell() + "\x00" + homeDir); ok {
			extraTail = val
		}
	}
	kv := pathKey + "=" + c.mergePathStrings(extraFirst, c.enrichedPATH(basePath, homeDir), extraTail)
	if pathIdx >= 0 {
		out[pathIdx] = kv
	} else {
		out = append(out, kv)
	}
	return out
}

func (c pathResolverConfig) enrichedPATH(basePath, homeDir string) string {
	home := sanitizePathEntry(homeDir)
	var candidates []string
	if c.goos == "windows" {
		if home != "" {
			candidates = []string{
				filepath.Join(home, ".local", "bin"),
				filepath.Join(home, "AppData", "Roaming", "npm"),
				filepath.Join(home, "AppData", "Local", "pnpm"),
				filepath.Join(home, ".bun", "bin"),
				filepath.Join(home, ".volta", "bin"),
				filepath.Join(home, ".cargo", "bin"),
				filepath.Join(home, "go", "bin"),
			}
		}
	} else {
		candidates = []string{"/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin"}
		if home != "" {
			candidates = append(candidates,
				filepath.Join(home, ".local", "bin"),
				filepath.Join(home, ".npm-global", "bin"),
				filepath.Join(home, ".pnpm"),
				filepath.Join(home, "Library", "pnpm"),
				filepath.Join(home, ".bun", "bin"),
				filepath.Join(home, ".volta", "bin"),
				filepath.Join(home, ".local", "share", "mise", "shims"),
				filepath.Join(home, ".asdf", "shims"),
				filepath.Join(home, ".cargo", "bin"),
				filepath.Join(home, "go", "bin"),
			)
			candidates = append(candidates, c.nvmBinDirs(home)...)
			candidates = append(candidates, c.fnmBinDirs(home)...)
		}
		if c.goos == "darwin" {
			appDirs := []string{
				"/Applications/Antigravity.app/Contents/Resources/app/bin",
				"/Applications/Visual Studio Code.app/Contents/Resources/app/bin",
			}
			if home != "" {
				appDirs = append(appDirs, filepath.Join(home, "Applications", "Antigravity.app", "Contents", "Resources", "app", "bin"))
			}
			for _, dir := range appDirs {
				if c.isDir(dir) {
					candidates = append(candidates, dir)
				}
			}
		}
	}
	return c.mergePathStrings(basePath, strings.Join(candidates, c.listSep()))
}

func (c pathResolverConfig) resolveBinaryPath(file string) (string, error) {
	trimmed := strings.TrimSpace(file)
	if trimmed == "" || hasPathControlChars(trimmed) {
		return "", &exec.Error{Name: file, Err: exec.ErrNotFound}
	}
	if strings.ContainsRune(trimmed, '/') || (c.goos == "windows" && strings.ContainsRune(trimmed, '\\')) {
		if resolved, ok := c.matchExecutable(trimmed); ok {
			return resolved, nil
		}
		return "", &exec.Error{Name: file, Err: exec.ErrNotFound}
	}

	basePath := ""
	if c.getenv != nil {
		basePath = c.getenv("PATH")
	}
	homeDir := c.resolvedHomeDir()
	sep := c.listSep()
	searched := make(map[string]struct{}, 32)
	for _, dir := range strings.Split(c.enrichedPATH(basePath, homeDir), sep) {
		cleaned := sanitizePathEntry(dir)
		if cleaned == "" {
			continue
		}
		searched[c.pathKey(cleaned)] = struct{}{}
		if resolved, ok := c.matchExecutable(filepath.Join(cleaned, trimmed)); ok {
			return resolved, nil
		}
	}

	if c.goos != "windows" && c.loginShellPath != nil && !c.loginShellDisabled() {
		shellPath := c.loginShellPath(c.effectiveShell(), sanitizePathEntry(homeDir))
		for _, dir := range strings.Split(shellPath, sep) {
			cleaned := sanitizePathEntry(dir)
			if cleaned == "" || !c.isAbsPath(cleaned) {
				continue
			}
			if _, dup := searched[cleaned]; dup {
				continue
			}
			searched[cleaned] = struct{}{}
			if resolved, ok := c.matchExecutable(filepath.Join(cleaned, trimmed)); ok {
				return resolved, nil
			}
		}
	}
	return "", &exec.Error{Name: file, Err: exec.ErrNotFound}
}

func (c pathResolverConfig) matchExecutable(candidate string) (string, bool) {
	if c.goos != "windows" {
		if c.isExecutableFile(candidate) {
			return candidate, true
		}
		return "", false
	}
	exts := c.windowsPathExts()
	lower := strings.ToLower(candidate)
	for _, ext := range exts {
		if strings.HasSuffix(lower, ext) {
			if c.isExecutableFile(candidate) {
				return candidate, true
			}
			return "", false
		}
	}
	for _, ext := range exts {
		if withExt := candidate + ext; c.isExecutableFile(withExt) {
			return withExt, true
		}
	}
	return "", false
}

func (c pathResolverConfig) windowsPathExts() []string {
	raw := ""
	if c.getenv != nil {
		raw = c.getenv("PATHEXT")
	}
	var out []string
	for _, part := range strings.Split(raw, ";") {
		p := strings.ToLower(strings.TrimSpace(part))
		if p == "" {
			continue
		}
		if !strings.HasPrefix(p, ".") {
			p = "." + p
		}
		out = append(out, p)
	}
	if len(out) == 0 {
		return []string{".exe", ".cmd", ".bat", ".com"}
	}
	return out
}

func (c pathResolverConfig) isExecutableFile(path string) bool {
	if c.stat == nil {
		return false
	}
	info, err := c.stat(path)
	if err != nil || info.IsDir() || !info.Mode().IsRegular() {
		return false
	}
	return c.goos == "windows" || info.Mode().Perm()&0o111 != 0
}

func (c pathResolverConfig) isDir(path string) bool {
	if c.stat == nil {
		return false
	}
	info, err := c.stat(path)
	return err == nil && info.IsDir()
}

func (c pathResolverConfig) nvmBinDirs(home string) []string {
	nvmRoot := filepath.Join(home, ".nvm")
	versionsDir := filepath.Join(nvmRoot, "versions", "node")
	sortedNames := c.sortedVersionDirNames(versionsDir)
	if len(sortedNames) == 0 {
		return nil
	}
	out := make([]string, 0, len(sortedNames))
	seen := make(map[string]struct{}, len(sortedNames))
	add := func(verName string) {
		if verName == "" {
			return
		}
		if _, dup := seen[verName]; dup {
			return
		}
		if binDir := filepath.Join(versionsDir, verName, "bin"); c.isDir(binDir) {
			seen[verName] = struct{}{}
			out = append(out, binDir)
		}
	}
	add(c.resolveNVMAlias(nvmRoot, "default", sortedNames))
	for _, name := range sortedNames {
		add(name)
	}
	return out
}

func (c pathResolverConfig) resolveNVMAlias(nvmRoot, aliasName string, sortedVersions []string) string {
	if c.readFile == nil || len(sortedVersions) == 0 {
		return ""
	}
	current := strings.TrimSpace(aliasName)
	for depth := 0; depth < maxNVMAliasDepth; depth++ {
		if current == "" || hasPathControlChars(current) || strings.Contains(current, "..") ||
			strings.HasPrefix(current, "/") || strings.ContainsRune(current, '\\') {
			return ""
		}
		raw, err := c.readFile(filepath.Join(nvmRoot, "alias", filepath.FromSlash(current)))
		if err != nil {
			break
		}
		line, _, _ := strings.Cut(string(raw), "\n")
		next := strings.TrimSpace(line)
		if next == "" || next == current {
			return ""
		}
		current = next
	}
	switch strings.ToLower(current) {
	case "node", "stable":
		return sortedVersions[0]
	case "system", "default":
		return ""
	}
	norm := strings.TrimPrefix(current, "v")
	if norm == "" {
		return ""
	}
	exact := "v" + norm
	for _, name := range sortedVersions {
		if name == exact || name == norm {
			return name
		}
	}
	for _, name := range sortedVersions {
		if strings.HasPrefix(name, exact+".") || strings.HasPrefix(name, norm+".") {
			return name
		}
	}
	return ""
}

func (c pathResolverConfig) fnmBinDirs(home string) []string {
	roots := []string{
		filepath.Join(home, ".fnm"),
		filepath.Join(home, "Library", "Application Support", "fnm"),
		filepath.Join(home, ".local", "share", "fnm"),
	}
	var out []string
	for _, root := range roots {
		if defBin := filepath.Join(root, "aliases", "default", "bin"); c.isDir(defBin) {
			out = append(out, defBin)
		}
		versionsDir := filepath.Join(root, "node-versions")
		for _, name := range c.sortedVersionDirNames(versionsDir) {
			if binDir := filepath.Join(versionsDir, name, "installation", "bin"); c.isDir(binDir) {
				out = append(out, binDir)
			}
		}
	}
	return out
}

func (c pathResolverConfig) sortedVersionDirNames(parentDir string) []string {
	if c.readDir == nil {
		return nil
	}
	entries, err := c.readDir(parentDir)
	if err != nil || len(entries) == 0 {
		return nil
	}
	type item struct {
		name  string
		ver   Semver
		valid bool
	}
	parsed := make([]item, 0, min(len(entries), maxVersionedNodeDirs))
	for _, e := range entries {
		name := e.Name()
		if name == "" || strings.HasPrefix(name, ".") || (!e.IsDir() && !c.isDir(filepath.Join(parentDir, name))) {
			continue
		}
		sv, perr := ParseSemver(name)
		parsed = append(parsed, item{name: name, ver: sv, valid: perr == nil})
	}
	sort.Slice(parsed, func(i, j int) bool {
		if parsed[i].valid != parsed[j].valid {
			return parsed[i].valid
		}
		if parsed[i].valid {
			if cmp := CompareSemver(parsed[i].ver, parsed[j].ver); cmp != 0 {
				return cmp > 0
			}
		}
		return parsed[i].name > parsed[j].name
	})
	if len(parsed) > maxVersionedNodeDirs {
		parsed = parsed[:maxVersionedNodeDirs]
	}
	out := make([]string, len(parsed))
	for i, it := range parsed {
		out[i] = it.name
	}
	return out
}

func (c pathResolverConfig) mergePathStrings(groups ...string) string {
	sep := c.listSep()
	seen := make(map[string]struct{}, 32)
	out := make([]string, 0, 32)
	for _, g := range groups {
		if g == "" {
			continue
		}
		for _, part := range strings.Split(g, sep) {
			if len(out) >= maxPathEntries {
				return strings.Join(out, sep)
			}
			cleaned := sanitizePathEntry(part)
			if cleaned == "" {
				continue
			}
			key := c.pathKey(cleaned)
			if _, dup := seen[key]; dup {
				continue
			}
			seen[key] = struct{}{}
			out = append(out, cleaned)
		}
	}
	return strings.Join(out, sep)
}

func (c pathResolverConfig) resolvedHomeDir() string {
	if c.userHomeDir == nil {
		return ""
	}
	h, err := c.userHomeDir()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(h)
}

func (c pathResolverConfig) listSep() string {
	if c.pathListSep != "" {
		return c.pathListSep
	}
	return string(os.PathListSeparator)
}

func (c pathResolverConfig) pathKey(p string) string {
	if c.goos == "windows" {
		return strings.ToLower(p)
	}
	return p
}

func (c pathResolverConfig) isAbsPath(p string) bool {
	if c.goos == "windows" {
		return strings.HasPrefix(p, `\\`) || (len(p) >= 3 && p[1] == ':' && (p[2] == '\\' || p[2] == '/') &&
			((p[0] >= 'A' && p[0] <= 'Z') || (p[0] >= 'a' && p[0] <= 'z')))
	}
	return strings.HasPrefix(p, "/")
}

func sanitizePathEntry(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || hasPathControlChars(trimmed) {
		return ""
	}
	cleaned := filepath.Clean(trimmed)
	if cleaned == "." && trimmed != "." {
		return ""
	}
	return cleaned
}

func hasPathControlChars(s string) bool {
	for _, r := range s {
		if r < 0x20 || r == 0x7F {
			return true
		}
	}
	return false
}
