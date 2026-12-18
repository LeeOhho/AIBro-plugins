package reading

import (
	"encoding/json"
	"math"
	"strings"
	"time"
)

// PlanWindow contains only the spendable fraction and that bucket's reset.
type PlanWindow struct {
	Window    string
	Remaining float64
	ResetAt   string
}

// MiniMaxPlan handles both the older remaining fields and the M Plan used
// fields. The general bucket is shared by models, never a sum of model rows.
func MiniMaxPlan(body []byte) []PlanWindow {
	var root map[string]any
	if json.Unmarshal(body, &root) != nil || !validPlanEnvelope(root) {
		return nil
	}
	if data, ok := root["data"].(map[string]any); ok {
		if !validPlanEnvelope(data) {
			return nil
		}
		if data["model_remains"] != nil {
			root = data
		}
	}
	rows, _ := root["model_remains"].([]any)
	var plan, legacy map[string]any
	for _, v := range rows {
		m, ok := v.(map[string]any)
		if !ok {
			continue
		}
		name, _ := m["model_name"].(string)
		name = strings.ToLower(strings.TrimSpace(name))
		if name == "general" {
			plan = m
			break
		}
		if legacy == nil && (name == "" && len(rows) == 1 || strings.HasPrefix(name, "minimax-m") || strings.HasPrefix(name, "text-")) {
			legacy = m
		}
	}
	if plan == nil {
		plan = legacy
	}
	var out []PlanWindow
	for _, m := range []struct{ prefix, stamp, window string }{
		{"current_interval_", "", "fiveHour"}, {"current_weekly_", "weekly_", "sevenDay"},
	} {
		rem, ok := miniMaxRemaining(plan, m.prefix)
		if !ok {
			continue
		}
		reset := Timestamp(plan[m.stamp+"end_time"])
		if start, ok := Time(plan[m.stamp+"start_time"]); ok {
			if end, ok := Time(plan[m.stamp+"end_time"]); ok {
				span := end.Sub(start) / time.Second
				if Window(int64(span)) != m.window {
					continue
				}
			}
		}
		out = append(out, PlanWindow{m.window, rem, reset})
	}
	return out
}

func validPlanEnvelope(root map[string]any) bool {
	if root == nil || root["error"] != nil || root["success"] == false {
		return false
	}
	if raw := root["base_resp"]; raw != nil {
		resp, ok := raw.(map[string]any)
		if !ok {
			return false
		}
		if resp["status_code"] != nil {
			code, ok := Number(resp["status_code"])
			return ok && code == 0
		}
	}
	return true
}

func miniMaxRemaining(m map[string]any, prefix string) (float64, bool) {
	if raw := m[prefix+"status"]; raw != nil {
		status, ok := Number(raw)
		if !ok {
			return 0, false
		}
		switch status {
		case 2:
			return 0, true
		case 0, 1:
		default:
			return 0, false // 3 = no active constraint
		}
	}
	total := 100.0
	if raw := m[prefix+"total_percent"]; raw != nil {
		var ok bool
		total, ok = PercentNumber(raw)
		if !ok || total <= 0 {
			return 0, false
		}
	} else if boost, ok := Number(m["weekly_boost_permille"]); prefix == "current_weekly_" && ok && boost > 1000 {
		total = boost / 10
	}
	// Older responses express remaining as an already normalized percentage.
	left := m[prefix+"remaining_percent"]
	raw := m[prefix+"used_percent"]
	if raw == nil {
		return Percent(left)
	}
	used, ok := PercentNumber(raw)
	if !ok {
		return 0, false
	}
	remaining := math.Max(0, 100-used/total*100)
	if left != nil {
		reported, ok := Percent(left)
		// The legacy field can be rounded to a whole percentage point.
		if !ok || math.Abs(reported-remaining) > 0.5 {
			return 0, false
		}
	}
	return remaining, true
}
