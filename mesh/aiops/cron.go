// Package aiops implements strictly read-only, policy-gated AIOps triage bots,
// 5-field cron parsing, fail-closed command whitelisting, 30m flapping alert dedup,
// HMAC-SHA256 inbound webhook verification, outbound redacted webhook formatting,
// and symlink-safe flat SOUL.md / MEMORY.md storage (Master Plan M4).
package aiops

import (
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

const (
	maxCronExprBytes   = 256
	maxCronFieldParts  = 32
	maxCronSearchYears = 4
	maxCronSearchSteps = 60 * 24 * 366 * maxCronSearchYears
)

// ErrInvalidCron is returned when a 5-field cron expression fails strict syntax or bounds validation.
var ErrInvalidCron = errors.New("invalid cron expression")

type cronField struct {
	bits     uint64
	wildcard bool
}

func (f cronField) has(v int) bool {
	if v < 0 || v >= 64 {
		return false
	}
	return f.bits&(uint64(1)<<uint(v)) != 0
}

// CronSchedule represents a validated 5-field cron schedule (minute hour dom month dow).
type CronSchedule struct {
	raw    string
	minute cronField // 0..59
	hour   cronField // 0..23
	dom    cronField // 1..31
	month  cronField // 1..12
	dow    cronField // 0..6 (Sunday=0; 7 normalized to 0)
}

// String returns the trimmed original 5-field expression.
func (s *CronSchedule) String() string {
	if s == nil {
		return ""
	}
	return s.raw
}

// ParseCron strictly parses a standard 5-field cron expression:
// "<minute 0-59> <hour 0-23> <day-of-month 1-31> <month 1-12> <day-of-week 0-7>".
// Supports single numbers, "*", "*/n", "a-b", "a-b/n", and comma lists with DoS bounds.
func ParseCron(expr string) (*CronSchedule, error) {
	if !utf8.ValidString(expr) {
		return nil, fmt.Errorf("%w: invalid UTF-8", ErrInvalidCron)
	}
	for _, r := range expr {
		if r < 0x20 || r == 0x7f {
			return nil, fmt.Errorf("%w: control characters are not allowed", ErrInvalidCron)
		}
	}
	trimmed := strings.TrimSpace(expr)
	if trimmed == "" {
		return nil, fmt.Errorf("%w: empty expression", ErrInvalidCron)
	}
	if len(trimmed) > maxCronExprBytes {
		return nil, fmt.Errorf("%w: exceeds %d byte limit", ErrInvalidCron, maxCronExprBytes)
	}
	fields := strings.Fields(trimmed)
	if len(fields) != 5 {
		return nil, fmt.Errorf("%w: expected 5 fields, got %d", ErrInvalidCron, len(fields))
	}

	minF, err := parseCronField(fields[0], 0, 59, false, "minute")
	if err != nil {
		return nil, err
	}
	hourF, err := parseCronField(fields[1], 0, 23, false, "hour")
	if err != nil {
		return nil, err
	}
	domF, err := parseCronField(fields[2], 1, 31, false, "day-of-month")
	if err != nil {
		return nil, err
	}
	monthF, err := parseCronField(fields[3], 1, 12, false, "month")
	if err != nil {
		return nil, err
	}
	dowF, err := parseCronField(fields[4], 0, 7, true, "day-of-week")
	if err != nil {
		return nil, err
	}

	return &CronSchedule{
		raw:    strings.Join(fields, " "),
		minute: minF,
		hour:   hourF,
		dom:    domF,
		month:  monthF,
		dow:    dowF,
	}, nil
}

func parseCronField(raw string, minVal, maxVal int, foldSevenToZero bool, name string) (cronField, error) {
	if raw == "" {
		return cronField{}, fmt.Errorf("%w: empty %s field", ErrInvalidCron, name)
	}
	parts := strings.Split(raw, ",")
	if len(parts) > maxCronFieldParts {
		return cronField{}, fmt.Errorf("%w: %s exceeds %d list items", ErrInvalidCron, name, maxCronFieldParts)
	}
	out := cronField{wildcard: raw == "*"}
	span := maxVal - minVal + 1

	for _, part := range parts {
		if part == "" {
			return cronField{}, fmt.Errorf("%w: empty item in %s field", ErrInvalidCron, name)
		}
		step := 1
		rangeSpec := part
		if slash := strings.IndexByte(part, '/'); slash >= 0 {
			if strings.IndexByte(part[slash+1:], '/') >= 0 {
				return cronField{}, fmt.Errorf("%w: duplicate '/' in %s field %q", ErrInvalidCron, name, part)
			}
			rangeSpec = part[:slash]
			stepStr := part[slash+1:]
			sv, err := parseStrictUint(stepStr)
			if err != nil || sv <= 0 || sv > span {
				return cronField{}, fmt.Errorf("%w: invalid step %q in %s field", ErrInvalidCron, stepStr, name)
			}
			step = sv
		}

		var start, end int
		switch {
		case rangeSpec == "*":
			start = minVal
			end = maxVal
			if foldSevenToZero {
				end = 6
			}
		case strings.ContainsRune(rangeSpec, '-'):
			dash := strings.IndexByte(rangeSpec, '-')
			if dash <= 0 || dash >= len(rangeSpec)-1 || strings.IndexByte(rangeSpec[dash+1:], '-') >= 0 {
				return cronField{}, fmt.Errorf("%w: invalid range %q in %s field", ErrInvalidCron, rangeSpec, name)
			}
			a, err1 := parseStrictUint(rangeSpec[:dash])
			b, err2 := parseStrictUint(rangeSpec[dash+1:])
			if err1 != nil || err2 != nil || a < minVal || b > maxVal || a > b {
				return cronField{}, fmt.Errorf("%w: range %q out of bounds [%d..%d] in %s field", ErrInvalidCron, rangeSpec, minVal, maxVal, name)
			}
			start, end = a, b
		default:
			if strings.ContainsRune(part, '/') {
				return cronField{}, fmt.Errorf("%w: step requires wildcard or range in %s field (%q)", ErrInvalidCron, name, part)
			}
			v, err := parseStrictUint(rangeSpec)
			if err != nil || v < minVal || v > maxVal {
				return cronField{}, fmt.Errorf("%w: value %q out of bounds [%d..%d] in %s field", ErrInvalidCron, rangeSpec, minVal, maxVal, name)
			}
			start, end = v, v
		}

		for v := start; v <= end; v += step {
			bitVal := v
			if foldSevenToZero && bitVal == 7 {
				bitVal = 0
			}
			out.bits |= uint64(1) << uint(bitVal)
		}
	}
	if out.bits == 0 {
		return cronField{}, fmt.Errorf("%w: empty value set in %s field", ErrInvalidCron, name)
	}
	return out, nil
}

func parseStrictUint(s string) (int, error) {
	if len(s) == 0 || len(s) > 4 {
		return 0, errors.New("invalid integer length")
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return 0, errors.New("non-digit character")
		}
	}
	return strconv.Atoi(s)
}

// Matches reports whether t (evaluated at minute granularity in t's location) matches the schedule.
func (s *CronSchedule) Matches(t time.Time) bool {
	if s == nil {
		return false
	}
	if !s.month.has(int(t.Month())) || !s.hour.has(t.Hour()) || !s.minute.has(t.Minute()) {
		return false
	}
	domMatch := s.dom.has(t.Day())
	dowMatch := s.dow.has(int(t.Weekday()))
	if !s.dom.wildcard && !s.dow.wildcard {
		return domMatch || dowMatch
	}
	return domMatch && dowMatch
}

// NextAfter returns the earliest minute strictly after after that matches the schedule,
// bounded to 4 calendar years to prevent DoS on impossible dates (e.g. Feb 31).
func (s *CronSchedule) NextAfter(after time.Time) (time.Time, error) {
	if s == nil {
		return time.Time{}, fmt.Errorf("%w: nil schedule", ErrInvalidCron)
	}
	cur := after.Truncate(time.Minute).Add(time.Minute)
	deadline := cur.AddDate(maxCronSearchYears, 0, 0)

	steps := 0
	for cur.Before(deadline) {
		steps++
		if steps > maxCronSearchSteps {
			break
		}
		if !s.month.has(int(cur.Month())) {
			cur = time.Date(cur.Year(), cur.Month()+1, 1, 0, 0, 0, 0, cur.Location())
			continue
		}
		domMatch := s.dom.has(cur.Day())
		dowMatch := s.dow.has(int(cur.Weekday()))
		dayOK := domMatch && dowMatch
		if !s.dom.wildcard && !s.dow.wildcard {
			dayOK = domMatch || dowMatch
		}
		if !dayOK {
			cur = time.Date(cur.Year(), cur.Month(), cur.Day()+1, 0, 0, 0, 0, cur.Location())
			continue
		}
		if !s.hour.has(cur.Hour()) {
			cur = time.Date(cur.Year(), cur.Month(), cur.Day(), cur.Hour()+1, 0, 0, 0, cur.Location())
			continue
		}
		if !s.minute.has(cur.Minute()) {
			cur = cur.Add(time.Minute)
			continue
		}
		return cur, nil
	}
	return time.Time{}, fmt.Errorf("%w: no matching time within %d years", ErrInvalidCron, maxCronSearchYears)
}
