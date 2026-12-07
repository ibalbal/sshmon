package aiops

import (
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"unicode/utf8"

	"sshmon/mesh/proto"
)

const (
	maxCommandBytes       = 1024
	maxCommandArgs        = 32
	maxJournalOrDockerLog = 200
	maxDUMaxDepth         = 4
)

// ErrCommandRejected is returned whenever a command violates the fail-closed read-only whitelist.
var ErrCommandRejected = errors.New("command rejected by read-only AIOps whitelist")

var (
	forbiddenShellSubstrings = []string{
		";", "&&", "||", "|", "&", "`", "$(", "${", ">", "<", "(", ")", "#", "\n", "\r", "\x00", "\\",
	}

	safeUnitNameRegex      = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9@._:-]{0,127}$`)
	safeContainerRegex     = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$`)
	safeColumnListRegex    = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9_.:]*(,[A-Za-z0-9_][A-Za-z0-9_.:]*)*$`)
	safePSColsRegex        = regexp.MustCompile(`^[A-Za-z0-9_%][A-Za-z0-9_.:%]*(,[A-Za-z0-9_%][A-Za-z0-9_.:%]*)*$`)
	safeSortListRegex      = regexp.MustCompile(`^[+-]?[A-Za-z0-9_%][A-Za-z0-9_.:%]*(,[+-]?[A-Za-z0-9_%][A-Za-z0-9_.:%]*)*$`)
	safeTimeExprRegex      = regexp.MustCompile(`^[A-Za-z0-9:._/+ -]{1,64}$`)
	safePriorityRegex      = regexp.MustCompile(`^[A-Za-z0-9]+(\.\.[A-Za-z0-9]+)?$`)
	safeDigitsCSVRegex     = regexp.MustCompile(`^[0-9]+(,[0-9]+){0,31}$`)
	safePathRegex          = regexp.MustCompile(`^[A-Za-z0-9/_.:-]{1,256}$`)
	safeDockerFilterRegex  = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9_.-]{0,31}=[A-Za-z0-9_][A-Za-z0-9_.:/-]{0,95}$`)
	safeDockerFormatRegex  = regexp.MustCompile(`^[A-Za-z0-9_.:\t {}\[\]-]{1,128}$`)
	safeDmesgLevelRegex    = regexp.MustCompile(`^[a-z0-9]+(,[a-z0-9]+)*$`)
	safeNvidiaDisplayRegex = regexp.MustCompile(`^[A-Z0-9_]+(,[A-Z0-9_]+)*$`)
	safeNvidiaFormatRegex  = regexp.MustCompile(`^(csv|noheader|nounits)(,(csv|noheader|nounits))*$`)
)

// AIOpsWhitelist validates diagnostic commands against the strict read-only allowlist.
type AIOpsWhitelist struct{}

// AllowedCommands returns the canonical read-only command families permitted by the whitelist.
func (AIOpsWhitelist) AllowedCommands() []string {
	return []string{
		"ps", "top", "free", "df", "du", "ss",
		"journalctl", "docker ps", "docker logs",
		"dmesg -T", "systemctl status", "nvidia-smi",
	}
}

// Validate parses and strictly checks raw without involving any shell interpreter.
func (AIOpsWhitelist) Validate(raw string) ([]string, error) {
	return ValidateReadOnlyCommand(raw)
}

// ValidateReadOnlyCommand splits raw into argv without a shell and enforces a strict fail-closed
// read-only diagnostic whitelist. Any shell metacharacter, redirection, chaining, subshell,
// tilde/variable expansion, path traversal, or non-allowlisted command/flag is rejected.
func ValidateReadOnlyCommand(raw string) ([]string, error) {
	if !utf8.ValidString(raw) {
		return nil, fmt.Errorf("%w: invalid UTF-8", ErrCommandRejected)
	}
	if len(raw) > maxCommandBytes {
		return nil, fmt.Errorf("%w: command exceeds %d bytes", ErrCommandRejected, maxCommandBytes)
	}
	for _, r := range raw {
		if r == 0 || (r < 0x20 && r != ' ' && r != '\t') || r == 0x7f || (r >= 0x80 && r <= 0x9f) || r == '\u2028' || r == '\u2029' {
			return nil, fmt.Errorf("%w: disallowed control character", ErrCommandRejected)
		}
	}
	for _, bad := range forbiddenShellSubstrings {
		if strings.Contains(raw, bad) {
			return nil, fmt.Errorf("%w: forbidden shell syntax %q", ErrCommandRejected, bad)
		}
	}
	if strings.ContainsAny(raw, "$!*?") {
		return nil, fmt.Errorf("%w: shell expansion or glob character is forbidden", ErrCommandRejected)
	}

	argv, err := splitArgvNoShell(raw)
	if err != nil {
		return nil, err
	}
	if len(argv) == 0 {
		return nil, fmt.Errorf("%w: empty command", ErrCommandRejected)
	}
	if len(argv) > maxCommandArgs {
		return nil, fmt.Errorf("%w: too many arguments (%d > %d)", ErrCommandRejected, len(argv), maxCommandArgs)
	}

	for _, tok := range argv {
		if tok == "" {
			return nil, fmt.Errorf("%w: empty argument token", ErrCommandRejected)
		}
		if strings.HasPrefix(tok, "~") || strings.Contains(tok, "=~") || strings.Contains(tok, "/~") {
			return nil, fmt.Errorf("%w: tilde expansion is forbidden", ErrCommandRejected)
		}
		if containsPathTraversal(tok) {
			return nil, fmt.Errorf("%w: path traversal token %q is forbidden", ErrCommandRejected, proto.RedactPreview(tok, 48))
		}
	}

	bin := argv[0]
	if strings.ContainsAny(bin, "/\\") {
		return nil, fmt.Errorf("%w: qualified executable path %q is forbidden", ErrCommandRejected, proto.RedactPreview(bin, 48))
	}
	args := argv[1:]

	switch bin {
	case "ps":
		err = validatePS(args)
	case "top":
		err = validateTop(args)
	case "free":
		err = validateFree(args)
	case "df":
		err = validateDF(args)
	case "du":
		err = validateDU(args)
	case "ss":
		err = validateSS(args)
	case "journalctl":
		err = validateJournalctl(args)
	case "docker":
		err = validateDocker(args)
	case "dmesg":
		err = validateDmesg(args)
	case "systemctl":
		err = validateSystemctl(args)
	case "nvidia-smi":
		err = validateNvidiaSMI(args)
	default:
		return nil, fmt.Errorf("%w: executable %q is not allowlisted", ErrCommandRejected, proto.RedactPreview(bin, 32))
	}
	if err != nil {
		return nil, err
	}
	return argv, nil
}

func splitArgvNoShell(raw string) ([]string, error) {
	var out []string
	var cur strings.Builder
	inToken := false
	var quote rune

	for _, r := range raw {
		if quote != 0 {
			if r == quote {
				quote = 0
				continue
			}
			cur.WriteRune(r)
			continue
		}
		switch r {
		case ' ', '\t':
			if inToken {
				out = append(out, cur.String())
				cur.Reset()
				inToken = false
			}
		case '\'', '"':
			quote = r
			inToken = true
		default:
			cur.WriteRune(r)
			inToken = true
		}
	}
	if quote != 0 {
		return nil, fmt.Errorf("%w: unclosed quote", ErrCommandRejected)
	}
	if inToken {
		out = append(out, cur.String())
	}
	return out, nil
}

func containsPathTraversal(tok string) bool {
	if tok == ".." || strings.HasPrefix(tok, "../") || strings.HasSuffix(tok, "/..") || strings.Contains(tok, "/../") {
		return true
	}
	if eq := strings.IndexByte(tok, '='); eq >= 0 && eq < len(tok)-1 {
		v := tok[eq+1:]
		if v == ".." || strings.HasPrefix(v, "../") || strings.HasSuffix(v, "/..") || strings.Contains(v, "/../") {
			return true
		}
	}
	return false
}

func validateSafePathArg(tok string) error {
	if strings.HasPrefix(tok, "-") || strings.ContainsAny(tok, "*?[]") || containsPathTraversal(tok) {
		return fmt.Errorf("%w: unsafe path argument %q", ErrCommandRejected, proto.RedactPreview(tok, 48))
	}
	if !safePathRegex.MatchString(tok) {
		return fmt.Errorf("%w: invalid path characters in %q", ErrCommandRejected, proto.RedactPreview(tok, 48))
	}
	return nil
}

func parseBoundedInt(s string, minVal, maxVal int) (int, error) {
	if len(s) == 0 || len(s) > 6 {
		return 0, errors.New("integer out of range")
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return 0, errors.New("non-digit")
		}
	}
	v, err := strconv.Atoi(s)
	if err != nil || v < minVal || v > maxVal {
		return 0, errors.New("out of bounds")
	}
	return v, nil
}

func validateShortFlagCluster(tok, allowedChars string) bool {
	if len(tok) < 2 || tok[0] != '-' || strings.HasPrefix(tok, "--") {
		return false
	}
	for i := 1; i < len(tok); i++ {
		if !strings.ContainsRune(allowedChars, rune(tok[i])) {
			return false
		}
	}
	return true
}

func validatePS(args []string) error {
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch {
		// Un-hyphenated BSD flags strictly exclude 'e' because BSD `ps e` / `ps ef` dumps
		// full process environment variables (/proc/<pid>/environ).
		case a == "aux" || a == "ax" || a == "axo" || a == "--no-headers" || a == "-ww" || a == "--forest":
			if a == "axo" {
				if i+1 >= len(args) || len(args[i+1]) > 128 || !safePSColsRegex.MatchString(args[i+1]) {
					return fmt.Errorf("%w: ps axo requires safe column spec", ErrCommandRejected)
				}
				i++
			}
		case a == "-o" || a == "--format" || a == "-eo" || a == "-ao":
			if i+1 >= len(args) || len(args[i+1]) > 128 || !safePSColsRegex.MatchString(args[i+1]) {
				return fmt.Errorf("%w: ps %s requires safe column spec", ErrCommandRejected, a)
			}
			i++
		case strings.HasPrefix(a, "--sort="):
			val := strings.TrimPrefix(a, "--sort=")
			if len(val) > 128 || !safeSortListRegex.MatchString(val) {
				return fmt.Errorf("%w: invalid ps --sort value", ErrCommandRejected)
			}
		case a == "--sort":
			if i+1 >= len(args) || len(args[i+1]) > 128 || !safeSortListRegex.MatchString(args[i+1]) {
				return fmt.Errorf("%w: invalid ps --sort value", ErrCommandRejected)
			}
			i++
		case a == "-p" || a == "--pid":
			if i+1 >= len(args) || !safeDigitsCSVRegex.MatchString(args[i+1]) {
				return fmt.Errorf("%w: ps %s requires numeric pid list", ErrCommandRejected, a)
			}
			i++
		// Strictly POSIX hyphenated short flags (never mix 'e' with BSD 'u'/'x' which triggers
		// BSD personality fallback on procps-ng and dumps process environments).
		case validateShortFlagCluster(a, "efawH"):
		default:
			return fmt.Errorf("%w: disallowed ps argument %q", ErrCommandRejected, proto.RedactPreview(a, 48))
		}
	}
	return nil
}

// validateTop enforces non-interactive single-snapshot invocations only:
// Linux: `top -b -n 1` (or `-bn1`), macOS: `top -l 1` (optional `-n 1..50` in any order).
func validateTop(args []string) error {
	if len(args) == 0 {
		return fmt.Errorf("%w: top requires '-b -n 1' or '-l 1'", ErrCommandRejected)
	}
	hasBatch := false
	hasL1 := false
	hasN := false
	nVal := 0
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch a {
		case "-b":
			if hasBatch {
				return fmt.Errorf("%w: duplicate top -b flag", ErrCommandRejected)
			}
			hasBatch = true
		case "-bn1":
			if hasBatch || hasN {
				return fmt.Errorf("%w: duplicate top -b/-n flag", ErrCommandRejected)
			}
			hasBatch = true
			hasN = true
			nVal = 1
		case "-c", "-H":
		case "-n":
			if hasN {
				return fmt.Errorf("%w: duplicate top -n flag", ErrCommandRejected)
			}
			if i+1 >= len(args) {
				return fmt.Errorf("%w: top -n requires count", ErrCommandRejected)
			}
			i++
			v, err := parseBoundedInt(args[i], 1, 50)
			if err != nil {
				return fmt.Errorf("%w: invalid top -n value", ErrCommandRejected)
			}
			hasN = true
			nVal = v
		case "-l":
			if hasL1 {
				return fmt.Errorf("%w: duplicate top -l flag", ErrCommandRejected)
			}
			if i+1 >= len(args) || args[i+1] != "1" {
				return fmt.Errorf("%w: top -l must be strictly 1", ErrCommandRejected)
			}
			i++
			hasL1 = true
		case "-s":
			if i+1 >= len(args) || args[i+1] != "0" {
				return fmt.Errorf("%w: top -s only allows 0", ErrCommandRejected)
			}
			i++
		case "-o":
			if i+1 >= len(args) || len(args[i+1]) > 128 || !safeSortListRegex.MatchString(args[i+1]) {
				return fmt.Errorf("%w: invalid top -o column", ErrCommandRejected)
			}
			i++
		case "-w":
			if i+1 >= len(args) {
				return fmt.Errorf("%w: top -w requires width", ErrCommandRejected)
			}
			i++
			if _, err := parseBoundedInt(args[i], 40, 512); err != nil {
				return fmt.Errorf("%w: invalid top -w width", ErrCommandRejected)
			}
		default:
			return fmt.Errorf("%w: disallowed top argument %q", ErrCommandRejected, proto.RedactPreview(a, 48))
		}
	}
	if hasBatch && hasL1 {
		return fmt.Errorf("%w: top cannot combine -b and -l modes", ErrCommandRejected)
	}
	if hasBatch && hasN && nVal == 1 {
		return nil
	}
	if hasL1 && (!hasN || (nVal >= 1 && nVal <= 50)) {
		return nil
	}
	return fmt.Errorf("%w: top must specify '-b -n 1' or '-l 1'", ErrCommandRejected)
}

func validateFree(args []string) error {
	for _, a := range args {
		switch {
		case a == "--human" || a == "--mega" || a == "--giga" || a == "--kilo" || a == "--bytes" || a == "--total" || a == "--wide" || a == "--si" || a == "--mebi" || a == "--gibi":
		case validateShortFlagCluster(a, "hmgkbtw"):
		default:
			return fmt.Errorf("%w: disallowed free argument %q", ErrCommandRejected, proto.RedactPreview(a, 48))
		}
	}
	return nil
}

func validateDF(args []string) error {
	pathCount := 0
	for _, a := range args {
		switch {
		case a == "--human-readable" || a == "--print-type" || a == "--inodes" || a == "--portability" || a == "--local" || a == "--total":
		case strings.HasPrefix(a, "--output="):
			cols := strings.TrimPrefix(a, "--output=")
			if len(cols) > 128 || !safeColumnListRegex.MatchString(cols) {
				return fmt.Errorf("%w: invalid df --output spec", ErrCommandRejected)
			}
		case validateShortFlagCluster(a, "hTiPkmal"):
		default:
			if strings.HasPrefix(a, "-") {
				return fmt.Errorf("%w: disallowed df flag %q", ErrCommandRejected, proto.RedactPreview(a, 48))
			}
			if err := validateSafePathArg(a); err != nil {
				return err
			}
			pathCount++
			if pathCount > 8 {
				return fmt.Errorf("%w: too many df paths", ErrCommandRejected)
			}
		}
	}
	return nil
}

func validateDU(args []string) error {
	pathCount := 0
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch {
		case a == "--summarize" || a == "--human-readable" || a == "--one-file-system" || a == "--total":
		case a == "-d" || a == "--max-depth":
			if i+1 >= len(args) {
				return fmt.Errorf("%w: du %s requires depth", ErrCommandRejected, a)
			}
			i++
			if _, err := parseBoundedInt(args[i], 0, maxDUMaxDepth); err != nil {
				return fmt.Errorf("%w: du max-depth must be 0..%d", ErrCommandRejected, maxDUMaxDepth)
			}
		case strings.HasPrefix(a, "--max-depth="):
			val := strings.TrimPrefix(a, "--max-depth=")
			if _, err := parseBoundedInt(val, 0, maxDUMaxDepth); err != nil {
				return fmt.Errorf("%w: du max-depth must be 0..%d", ErrCommandRejected, maxDUMaxDepth)
			}
		case validateShortFlagCluster(a, "shkmcx"):
		default:
			if strings.HasPrefix(a, "-") {
				return fmt.Errorf("%w: disallowed du flag %q", ErrCommandRejected, proto.RedactPreview(a, 48))
			}
			if err := validateSafePathArg(a); err != nil {
				return err
			}
			pathCount++
			if pathCount > 8 {
				return fmt.Errorf("%w: too many du paths", ErrCommandRejected)
			}
		}
	}
	return nil
}

func validateSS(args []string) error {
	for _, a := range args {
		switch {
		case a == "--tcp" || a == "--udp" || a == "--listening" || a == "--numeric" || a == "--all" ||
			a == "--processes" || a == "--summary" || a == "--no-header" || a == "--ipv4" || a == "--ipv6":
		case validateShortFlagCluster(a, "tulnaps46H"):
		default:
			return fmt.Errorf("%w: disallowed ss argument %q", ErrCommandRejected, proto.RedactPreview(a, 48))
		}
	}
	return nil
}

func validateJournalctl(args []string) error {
	hasLines := false
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch {
		case a == "--no-pager" || a == "-k" || a == "--dmesg" || a == "-r" || a == "--reverse" || a == "-x" || a == "-e" || a == "--utc" || a == "--user" || a == "--system" || a == "-b" || a == "--boot":
		case a == "-n" || a == "--lines":
			if i+1 >= len(args) {
				return fmt.Errorf("%w: journalctl %s requires line count", ErrCommandRejected, a)
			}
			i++
			if _, err := parseBoundedInt(args[i], 1, maxJournalOrDockerLog); err != nil {
				return fmt.Errorf("%w: journalctl lines must be 1..%d", ErrCommandRejected, maxJournalOrDockerLog)
			}
			hasLines = true
		case strings.HasPrefix(a, "--lines="):
			val := strings.TrimPrefix(a, "--lines=")
			if _, err := parseBoundedInt(val, 1, maxJournalOrDockerLog); err != nil {
				return fmt.Errorf("%w: journalctl lines must be 1..%d", ErrCommandRejected, maxJournalOrDockerLog)
			}
			hasLines = true
		case strings.HasPrefix(a, "-n") && len(a) > 2:
			if _, err := parseBoundedInt(a[2:], 1, maxJournalOrDockerLog); err != nil {
				return fmt.Errorf("%w: journalctl lines must be 1..%d", ErrCommandRejected, maxJournalOrDockerLog)
			}
			hasLines = true
		case a == "-u" || a == "--unit":
			if i+1 >= len(args) || !safeUnitNameRegex.MatchString(args[i+1]) {
				return fmt.Errorf("%w: invalid journalctl unit name", ErrCommandRejected)
			}
			i++
		case strings.HasPrefix(a, "--unit="):
			if !safeUnitNameRegex.MatchString(strings.TrimPrefix(a, "--unit=")) {
				return fmt.Errorf("%w: invalid journalctl unit name", ErrCommandRejected)
			}
		case a == "-p" || a == "--priority":
			if i+1 >= len(args) || !safePriorityRegex.MatchString(args[i+1]) {
				return fmt.Errorf("%w: invalid journalctl priority", ErrCommandRejected)
			}
			i++
		case strings.HasPrefix(a, "--priority="):
			if !safePriorityRegex.MatchString(strings.TrimPrefix(a, "--priority=")) {
				return fmt.Errorf("%w: invalid journalctl priority", ErrCommandRejected)
			}
		case a == "--since" || a == "--until":
			if i+1 >= len(args) || !safeTimeExprRegex.MatchString(args[i+1]) {
				return fmt.Errorf("%w: invalid journalctl %s value", ErrCommandRejected, a)
			}
			i++
		case strings.HasPrefix(a, "--since=") || strings.HasPrefix(a, "--until="):
			eq := strings.IndexByte(a, '=')
			if !safeTimeExprRegex.MatchString(a[eq+1:]) {
				return fmt.Errorf("%w: invalid journalctl time value", ErrCommandRejected)
			}
		case a == "-o" || a == "--output":
			if i+1 >= len(args) || !isSafeJournalOutput(args[i+1]) {
				return fmt.Errorf("%w: disallowed journalctl output format", ErrCommandRejected)
			}
			i++
		case strings.HasPrefix(a, "--output="):
			if !isSafeJournalOutput(strings.TrimPrefix(a, "--output=")) {
				return fmt.Errorf("%w: disallowed journalctl output format", ErrCommandRejected)
			}
		default:
			return fmt.Errorf("%w: disallowed journalctl argument %q", ErrCommandRejected, proto.RedactPreview(a, 48))
		}
	}
	if !hasLines {
		return fmt.Errorf("%w: journalctl requires -n/--lines (1..%d)", ErrCommandRejected, maxJournalOrDockerLog)
	}
	return nil
}

func isSafeJournalOutput(s string) bool {
	switch s {
	case "short", "short-iso", "short-precise", "short-monotonic", "cat", "json":
		return true
	default:
		return false
	}
}

func validateDocker(args []string) error {
	if len(args) == 0 {
		return fmt.Errorf("%w: docker requires 'ps' or 'logs'", ErrCommandRejected)
	}
	sub := args[0]
	rest := args[1:]
	switch sub {
	case "ps":
		for i := 0; i < len(rest); i++ {
			a := rest[i]
			switch {
			case a == "-a" || a == "--all" || a == "-q" || a == "--quiet" || a == "--no-trunc" || a == "-s" || a == "--size":
			case validateShortFlagCluster(a, "aqs"):
			case a == "-n" || a == "--last":
				if i+1 >= len(rest) {
					return fmt.Errorf("%w: docker ps %s requires count", ErrCommandRejected, a)
				}
				i++
				if _, err := parseBoundedInt(rest[i], 1, maxJournalOrDockerLog); err != nil {
					return fmt.Errorf("%w: invalid docker ps count", ErrCommandRejected)
				}
			case a == "-f" || a == "--filter":
				if i+1 >= len(rest) || !safeDockerFilterRegex.MatchString(rest[i+1]) {
					return fmt.Errorf("%w: invalid docker ps filter", ErrCommandRejected)
				}
				i++
			case strings.HasPrefix(a, "--filter="):
				if !safeDockerFilterRegex.MatchString(strings.TrimPrefix(a, "--filter=")) {
					return fmt.Errorf("%w: invalid docker ps filter", ErrCommandRejected)
				}
			case a == "--format":
				if i+1 >= len(rest) || !safeDockerFormatRegex.MatchString(rest[i+1]) {
					return fmt.Errorf("%w: invalid docker ps format", ErrCommandRejected)
				}
				i++
			case strings.HasPrefix(a, "--format="):
				if !safeDockerFormatRegex.MatchString(strings.TrimPrefix(a, "--format=")) {
					return fmt.Errorf("%w: invalid docker ps format", ErrCommandRejected)
				}
			default:
				return fmt.Errorf("%w: disallowed docker ps argument %q", ErrCommandRejected, proto.RedactPreview(a, 48))
			}
		}
		return nil

	case "logs":
		hasTail := false
		containerCount := 0
		for i := 0; i < len(rest); i++ {
			a := rest[i]
			switch {
			case a == "-t" || a == "--timestamps" || a == "--details":
			case a == "--tail" || a == "-n":
				if i+1 >= len(rest) {
					return fmt.Errorf("%w: docker logs %s requires line count", ErrCommandRejected, a)
				}
				i++
				if _, err := parseBoundedInt(rest[i], 1, maxJournalOrDockerLog); err != nil {
					return fmt.Errorf("%w: docker logs tail must be 1..%d", ErrCommandRejected, maxJournalOrDockerLog)
				}
				hasTail = true
			case strings.HasPrefix(a, "--tail="):
				if _, err := parseBoundedInt(strings.TrimPrefix(a, "--tail="), 1, maxJournalOrDockerLog); err != nil {
					return fmt.Errorf("%w: docker logs tail must be 1..%d", ErrCommandRejected, maxJournalOrDockerLog)
				}
				hasTail = true
			case a == "--since" || a == "--until":
				if i+1 >= len(rest) || !safeTimeExprRegex.MatchString(rest[i+1]) {
					return fmt.Errorf("%w: invalid docker logs %s value", ErrCommandRejected, a)
				}
				i++
			case strings.HasPrefix(a, "--since=") || strings.HasPrefix(a, "--until="):
				eq := strings.IndexByte(a, '=')
				if !safeTimeExprRegex.MatchString(a[eq+1:]) {
					return fmt.Errorf("%w: invalid docker logs time value", ErrCommandRejected)
				}
			default:
				if strings.HasPrefix(a, "-") {
					return fmt.Errorf("%w: disallowed docker logs flag %q", ErrCommandRejected, proto.RedactPreview(a, 48))
				}
				if !safeContainerRegex.MatchString(a) {
					return fmt.Errorf("%w: invalid docker container identifier %q", ErrCommandRejected, proto.RedactPreview(a, 48))
				}
				containerCount++
				if containerCount > 1 {
					return fmt.Errorf("%w: docker logs accepts exactly one container", ErrCommandRejected)
				}
			}
		}
		if containerCount != 1 {
			return fmt.Errorf("%w: docker logs requires a single container name or id", ErrCommandRejected)
		}
		if !hasTail {
			return fmt.Errorf("%w: docker logs requires --tail (1..%d)", ErrCommandRejected, maxJournalOrDockerLog)
		}
		return nil

	default:
		return fmt.Errorf("%w: docker subcommand %q is forbidden", ErrCommandRejected, proto.RedactPreview(sub, 32))
	}
}

func validateDmesg(args []string) error {
	hasT := false
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch {
		case a == "-T" || a == "--ctime":
			hasT = true
		case a == "-H" || a == "--human" || a == "--nopager" || a == "-x" || a == "-k" || a == "-u":
		case validateShortFlagCluster(a, "THxku"):
			if strings.ContainsRune(a, 'T') {
				hasT = true
			}
		case a == "-l" || a == "--level":
			if i+1 >= len(args) || len(args[i+1]) > 64 || !safeDmesgLevelRegex.MatchString(args[i+1]) {
				return fmt.Errorf("%w: invalid dmesg level", ErrCommandRejected)
			}
			i++
		case strings.HasPrefix(a, "--level="):
			val := strings.TrimPrefix(a, "--level=")
			if len(val) > 64 || !safeDmesgLevelRegex.MatchString(val) {
				return fmt.Errorf("%w: invalid dmesg level", ErrCommandRejected)
			}
		default:
			return fmt.Errorf("%w: disallowed dmesg argument %q", ErrCommandRejected, proto.RedactPreview(a, 48))
		}
	}
	if !hasT {
		return fmt.Errorf("%w: dmesg requires -T", ErrCommandRejected)
	}
	return nil
}

func validateSystemctl(args []string) error {
	if len(args) == 0 || args[0] != "status" {
		return fmt.Errorf("%w: only 'systemctl status' is permitted", ErrCommandRejected)
	}
	units := 0
	for i := 1; i < len(args); i++ {
		a := args[i]
		switch {
		case a == "--no-pager" || a == "-l" || a == "--full" || a == "--user" || a == "--system" || a == "--failed":
		case a == "-n" || a == "--lines":
			if i+1 >= len(args) {
				return fmt.Errorf("%w: systemctl status %s requires count", ErrCommandRejected, a)
			}
			i++
			if _, err := parseBoundedInt(args[i], 0, maxJournalOrDockerLog); err != nil {
				return fmt.Errorf("%w: systemctl status lines must be 0..%d", ErrCommandRejected, maxJournalOrDockerLog)
			}
		case strings.HasPrefix(a, "--lines="):
			if _, err := parseBoundedInt(strings.TrimPrefix(a, "--lines="), 0, maxJournalOrDockerLog); err != nil {
				return fmt.Errorf("%w: systemctl status lines must be 0..%d", ErrCommandRejected, maxJournalOrDockerLog)
			}
		default:
			if strings.HasPrefix(a, "-") {
				return fmt.Errorf("%w: disallowed systemctl status flag %q", ErrCommandRejected, proto.RedactPreview(a, 48))
			}
			if !safeUnitNameRegex.MatchString(a) {
				return fmt.Errorf("%w: invalid systemd unit %q", ErrCommandRejected, proto.RedactPreview(a, 48))
			}
			units++
			if units > 8 {
				return fmt.Errorf("%w: too many systemd units", ErrCommandRejected)
			}
		}
	}
	return nil
}

func validateNvidiaSMI(args []string) error {
	if len(args) == 0 {
		return nil
	}
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch {
		case a == "-L" || a == "--list-gpus" || a == "-q" || a == "--query" || a == "-x" || a == "--xml-format":
		case a == "-i" || a == "--id":
			if i+1 >= len(args) || !safeDigitsCSVRegex.MatchString(args[i+1]) {
				return fmt.Errorf("%w: nvidia-smi %s requires numeric GPU id list", ErrCommandRejected, a)
			}
			i++
		case strings.HasPrefix(a, "--id="):
			if !safeDigitsCSVRegex.MatchString(strings.TrimPrefix(a, "--id=")) {
				return fmt.Errorf("%w: invalid nvidia-smi --id", ErrCommandRejected)
			}
		case strings.HasPrefix(a, "--query-gpu="):
			val := strings.TrimPrefix(a, "--query-gpu=")
			if len(val) > 128 || !safeColumnListRegex.MatchString(val) {
				return fmt.Errorf("%w: invalid nvidia-smi --query-gpu fields", ErrCommandRejected)
			}
		case strings.HasPrefix(a, "--query-compute-apps="):
			val := strings.TrimPrefix(a, "--query-compute-apps=")
			if len(val) > 128 || !safeColumnListRegex.MatchString(val) {
				return fmt.Errorf("%w: invalid nvidia-smi --query-compute-apps fields", ErrCommandRejected)
			}
		case strings.HasPrefix(a, "--format="):
			val := strings.TrimPrefix(a, "--format=")
			if !safeNvidiaFormatRegex.MatchString(val) {
				return fmt.Errorf("%w: invalid nvidia-smi --format", ErrCommandRejected)
			}
		case a == "-d" || a == "--display":
			if i+1 >= len(args) || len(args[i+1]) > 128 || !safeNvidiaDisplayRegex.MatchString(args[i+1]) {
				return fmt.Errorf("%w: invalid nvidia-smi --display section", ErrCommandRejected)
			}
			i++
		case strings.HasPrefix(a, "--display="):
			val := strings.TrimPrefix(a, "--display=")
			if len(val) > 128 || !safeNvidiaDisplayRegex.MatchString(val) {
				return fmt.Errorf("%w: invalid nvidia-smi --display section", ErrCommandRejected)
			}
		default:
			return fmt.Errorf("%w: disallowed nvidia-smi argument %q", ErrCommandRejected, proto.RedactPreview(a, 48))
		}
	}
	return nil
}
