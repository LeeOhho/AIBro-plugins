package localsubs

import "testing"

// A weekly-only response is valid. An omitted pool is not zero usage.
func TestClaudeWeeklyWithoutFiveHourWindow(t *testing.T) {
	for _, raw := range []string{
		`{"seven_day":{"utilization":37}}`,
		`{"five_hour":null,"seven_day":{"utilization":37}}`,
		`{"five_hour":{},"seven_day":{"utilization":37}}`,
	} {
		got := parseClaudeOAuthUsage([]byte(raw))
		if len(got) != 1 || got[0].Window != "sevenDay" || got[0].Amount != 63 {
			t.Fatalf("weekly-only quote: %+v", got)
		}
	}
	got := parseClaudeOAuthUsage([]byte(`{"five_hour":{"utilization":0},"seven_day":{"utilization":100}}`))
	if len(got) != 2 || got[0].Amount != 100 || got[1].Amount != 0 {
		t.Fatalf("real extremes: %+v", got)
	}
}
