// Package reading shares the wire formats used by local readers and API probes.
// A missing or malformed value is never evidence of a full or empty allowance.
package reading

import (
	"encoding/json"
	"math"
	"regexp"
	"strconv"
	"strings"
	"time"
)

var decimal = regexp.MustCompile(`^[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?$`)
var grouped = regexp.MustCompile("^[+-]?[0-9]{1,3}(,[0-9]{3})+(\\.[0-9]+)?$")

func Number(raw any) (float64, bool) {
	var n float64
	switch v := raw.(type) {
	case float64:
		n = v
	case int:
		n = float64(v)
	case int64:
		n = float64(v)
	case json.Number:
		if !decimal.MatchString(v.String()) {
			return 0, false
		}
		f, err := v.Float64()
		if err != nil {
			return 0, false
		}
		n = f
	case string:
		v = strings.TrimSpace(v)
		if strings.Contains(v, ",") {
			if !grouped.MatchString(v) {
				return 0, false
			}
			v = strings.ReplaceAll(v, ",", "")
		}
		if !decimal.MatchString(v) {
			return 0, false
		}
		f, err := strconv.ParseFloat(v, 64)
		if err != nil {
			return 0, false
		}
		n = f
	default:
		return 0, false
	}
	if math.IsNaN(n) || math.IsInf(n, 0) {
		return 0, false
	}
	return n, true
}

// PercentNumber accepts values such as "8%" on percentage fields only.
// Boosted plans may have a total above 100, so apply the denominator first.
func PercentNumber(raw any) (float64, bool) {
	if v, ok := raw.(string); ok {
		raw = strings.TrimSuffix(strings.TrimSpace(v), "%")
	}
	n, ok := Number(raw)
	return n, ok && n >= 0
}

func Percent(raw any) (float64, bool) { n, ok := PercentNumber(raw); return n, ok && n <= 100 }

func Time(raw any) (time.Time, bool) {
	if v, ok := raw.(string); ok {
		if ts, err := time.Parse(time.RFC3339Nano, strings.TrimSpace(v)); err == nil && ts.Unix() > 0 && ts.Year() < 3000 {
			return ts.UTC(), true
		}
	}
	n, ok := Number(raw)
	if !ok || n <= 0 {
		return time.Time{}, false
	}
	if n >= 1e11 {
		n /= 1000
	}
	if n < 1 || n >= 32503680000 {
		return time.Time{}, false
	}
	return time.Unix(int64(n), 0).UTC(), true
}

func Timestamp(raw any) string {
	if ts, ok := Time(raw); ok {
		return ts.Format(time.RFC3339)
	}
	return ""
}

// Only spans represented by the UI are labelled. Never guess a 5h window
// from an arbitrary short rate limit or a month from an unknown unit.
func Window(seconds int64) string {
	const day = 24 * 3600
	switch seconds {
	case 5 * 3600:
		return "fiveHour"
	case day:
		return "daily"
	case 7 * day:
		return "sevenDay"
	case 28 * day, 29 * day, 30 * day, 31 * day:
		return "monthly"
	}
	return ""
}

// Remaining returns a percentage only for comparable counters. A missing
// counter is not the same as a reported zero. Over-budget usage is exhausted.
func Remaining(total, used, left any) (float64, bool) {
	limit, ok := Number(total)
	if !ok || limit <= 0 {
		return 0, false
	}
	if left != nil {
		n, ok := Number(left)
		if !ok || n < 0 || n > limit {
			return 0, false
		}
		if used != nil {
			u, ok := Number(used)
			if !ok || u < 0 || math.Abs(n-math.Max(0, limit-u)) > 1e-7*math.Max(1, limit) {
				return 0, false
			}
		}
		return n / limit * 100, true
	}
	n, ok := Number(used)
	if !ok || n < 0 {
		return 0, false
	}
	return math.Max(0, (limit-n)/limit*100), true
}

func Reset(row map[string]any, keys ...string) string {
	for _, k := range keys {
		if ts := Timestamp(row[k]); ts != "" {
			return ts
		}
	}
	return ""
}

// ErrorEnvelope rejects failed replies even when a provider also fills in
// quota or catalog fields. Some services use a boolean or a text success code.
func ErrorEnvelope(row map[string]any) bool {
	if v := row["error"]; v != nil && v != false && v != "" {
		return true
	}
	for _, field := range []string{"success", "ok", "isValid", "is_valid", "code"} {
		if row[field] == false {
			return true
		}
	}
	if code, ok := Number(row["code"]); ok {
		if code >= 400 || code < 0 {
			return true
		}
	} else if code, ok := row["code"].(string); ok {
		switch strings.ToLower(strings.TrimSpace(code)) {
		case "", "ok", "success":
		default:
			return true
		}
	}
	for _, field := range []string{"status", "state"} {
		if status, ok := row[field].(string); ok {
			switch strings.ToLower(strings.TrimSpace(status)) {
			case "error", "failed", "failure", "unauthorized", "forbidden", "denied":
				return true
			}
		}
	}
	return false
}
