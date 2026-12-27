package proto

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"regexp"
)

const (
	// DefaultRemoteTerm is applied when RemoteTerminalOptions.Term is omitted (§2.5).
	DefaultRemoteTerm = "xterm-256color"

	maxLocaleLen = 32
)

var (
	remoteTermRe      = regexp.MustCompile(`\A[A-Za-z0-9_.+-]{1,64}\z`)
	utf8LocaleStdRe   = regexp.MustCompile(`\A[A-Za-z]{2,3}(_[A-Za-z]{2})?\.(UTF-8|utf8)\z`)
	utf8LocalePOSIXRe = regexp.MustCompile(`\A(C|POSIX)\.UTF-8\z`)
	remoteTermAllowed = map[string]struct{}{
		"term": {}, "colorterm": {}, "lang": {},
		"lc_ctype": {}, "lc_all": {}, "lc_messages": {},
		"lc_collate": {}, "lc_time": {}, "lc_numeric": {},
	}
)

// RemoteTerminalOptions is the strict allowlist of terminal launch options accepted on remote create (§2.5).
// Unknown fields (e.g. HTTP_PROXY, SSH_AUTH_SOCK, AIRTTY_HOOK_*, PATH, arbitrary LC_*) are always rejected.
type RemoteTerminalOptions struct {
	Term       string `json:"term,omitempty"`
	ColorTerm  string `json:"colorterm,omitempty"`
	Lang       string `json:"lang,omitempty"`
	LCCType    string `json:"lc_ctype,omitempty"`
	LCAll      string `json:"lc_all,omitempty"`
	LCMessages string `json:"lc_messages,omitempty"`
	LCCollate  string `json:"lc_collate,omitempty"`
	LCTime     string `json:"lc_time,omitempty"`
	LCNumeric  string `json:"lc_numeric,omitempty"`
}

// EffectiveTerm returns Term when set, or DefaultRemoteTerm ("xterm-256color") when empty.
func (o RemoteTerminalOptions) EffectiveTerm() string {
	if o.Term == "" {
		return DefaultRemoteTerm
	}
	return o.Term
}

// Validate enforces the exact §2.5 allowlist regexes for TERM, COLORTERM, LANG, and the 6 LC_* keys.
func (o RemoteTerminalOptions) Validate() error {
	if o.Term != "" && !remoteTermRe.MatchString(o.Term) {
		return fmt.Errorf("invalid remoteTerminalOptions.term %q", o.Term)
	}
	switch o.ColorTerm {
	case "", "truecolor", "24bit":
	default:
		return fmt.Errorf("invalid remoteTerminalOptions.colorterm %q", o.ColorTerm)
	}
	for _, field := range []struct {
		name string
		val  string
	}{
		{"lang", o.Lang},
		{"lc_ctype", o.LCCType},
		{"lc_all", o.LCAll},
		{"lc_messages", o.LCMessages},
		{"lc_collate", o.LCCollate},
		{"lc_time", o.LCTime},
		{"lc_numeric", o.LCNumeric},
	} {
		if field.val != "" && !ValidUTF8Locale(field.val) {
			return fmt.Errorf("invalid remoteTerminalOptions.%s %q", field.name, field.val)
		}
	}
	return nil
}

// ValidUTF8Locale enforces ^[A-Za-z]{2,3}(_[A-Za-z]{2})?\.(UTF-8|utf8)$ or ^(C|POSIX)\.UTF-8$ with len <= 32 (§2.5).
func ValidUTF8Locale(v string) bool {
	if len(v) == 0 || len(v) > maxLocaleLen {
		return false
	}
	return utf8LocaleStdRe.MatchString(v) || utf8LocalePOSIXRe.MatchString(v)
}

// ToEnvMap returns the sanitized environment variable map derived strictly from validated RemoteTerminalOptions.
func (o RemoteTerminalOptions) ToEnvMap() (map[string]string, error) {
	if err := o.Validate(); err != nil {
		return nil, err
	}
	env := map[string]string{"TERM": o.EffectiveTerm()}
	if o.ColorTerm != "" {
		env["COLORTERM"] = o.ColorTerm
	}
	if o.Lang != "" {
		env["LANG"] = o.Lang
	}
	if o.LCCType != "" {
		env["LC_CTYPE"] = o.LCCType
	}
	if o.LCAll != "" {
		env["LC_ALL"] = o.LCAll
	}
	if o.LCMessages != "" {
		env["LC_MESSAGES"] = o.LCMessages
	}
	if o.LCCollate != "" {
		env["LC_COLLATE"] = o.LCCollate
	}
	if o.LCTime != "" {
		env["LC_TIME"] = o.LCTime
	}
	if o.LCNumeric != "" {
		env["LC_NUMERIC"] = o.LCNumeric
	}
	return env, nil
}

// UnmarshalJSON strictly rejects unknown/duplicate keys, JSON nulls, and explicit empty locale values (§2.5).
// Only term and colorterm may be empty strings when supplied; any present lang/lc_* must match ValidUTF8Locale.
func (o *RemoteTerminalOptions) UnmarshalJSON(data []byte) error {
	fields, err := parseStrictJSONObjectFields(data)
	if err != nil {
		return err
	}
	var out RemoteTerminalOptions
	for key, rawVal := range fields {
		if _, ok := remoteTermAllowed[key]; !ok {
			return fmt.Errorf("json: unknown field %q", key)
		}
		str, err := unmarshalStrictJSONString(rawVal, "remoteTerminalOptions."+key)
		if err != nil {
			return err
		}
		switch key {
		case "term":
			out.Term = str
		case "colorterm":
			out.ColorTerm = str
		case "lang":
			if !ValidUTF8Locale(str) {
				return fmt.Errorf("invalid remoteTerminalOptions.lang %q", str)
			}
			out.Lang = str
		case "lc_ctype":
			if !ValidUTF8Locale(str) {
				return fmt.Errorf("invalid remoteTerminalOptions.lc_ctype %q", str)
			}
			out.LCCType = str
		case "lc_all":
			if !ValidUTF8Locale(str) {
				return fmt.Errorf("invalid remoteTerminalOptions.lc_all %q", str)
			}
			out.LCAll = str
		case "lc_messages":
			if !ValidUTF8Locale(str) {
				return fmt.Errorf("invalid remoteTerminalOptions.lc_messages %q", str)
			}
			out.LCMessages = str
		case "lc_collate":
			if !ValidUTF8Locale(str) {
				return fmt.Errorf("invalid remoteTerminalOptions.lc_collate %q", str)
			}
			out.LCCollate = str
		case "lc_time":
			if !ValidUTF8Locale(str) {
				return fmt.Errorf("invalid remoteTerminalOptions.lc_time %q", str)
			}
			out.LCTime = str
		case "lc_numeric":
			if !ValidUTF8Locale(str) {
				return fmt.Errorf("invalid remoteTerminalOptions.lc_numeric %q", str)
			}
			out.LCNumeric = str
		}
	}
	if err := out.Validate(); err != nil {
		return err
	}
	*o = out
	return nil
}

func parseStrictJSONObjectFields(data []byte) (map[string]json.RawMessage, error) {
	dec := json.NewDecoder(bytes.NewReader(data))
	tok, err := dec.Token()
	if err != nil {
		return nil, err
	}
	if delim, ok := tok.(json.Delim); !ok || delim != '{' {
		return nil, errors.New("expected JSON object")
	}
	fields := make(map[string]json.RawMessage)
	for dec.More() {
		keyTok, err := dec.Token()
		if err != nil {
			return nil, err
		}
		key, ok := keyTok.(string)
		if !ok {
			return nil, errors.New("expected JSON object key")
		}
		if _, dup := fields[key]; dup {
			return nil, fmt.Errorf("duplicate JSON key %q", key)
		}
		var raw json.RawMessage
		if err := dec.Decode(&raw); err != nil {
			return nil, err
		}
		fields[key] = raw
	}
	if _, err := dec.Token(); err != nil {
		return nil, err
	}
	var trailing any
	if err := dec.Decode(&trailing); err != io.EOF {
		return nil, errors.New("unexpected trailing JSON token")
	}
	return fields, nil
}
