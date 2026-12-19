package reading

import "testing"

func TestReadingFormats(t *testing.T) {
	for _, raw := range []any{nil, "", "NaN", "Inf", false, "12,34", "100%%", "12%", "1..1", "1_0", "0x1.8p2"} {
		if _, ok := Number(raw); ok {
			t.Errorf("number accepted %v", raw)
		}
	}
	for _, raw := range []any{-1, 101, "garbage", "NaN%", "0%%", true} {
		if _, ok := Percent(raw); ok {
			t.Errorf("percent accepted %v", raw)
		}
	}
	if n, ok := Number("1,024.5"); !ok || n != 1024.5 {
		t.Fatalf("grouped decimal %v", n)
	}
	for _, raw := range []any{1798761600, int64(1798761600000), "1798761600000", "2027-01-01T08:00:00+08:00"} {
		if ts := Timestamp(raw); ts != "2027-01-01T00:00:00Z" {
			t.Errorf("wrong UTC %s", ts)
		}
	}
	for _, raw := range []any{"tomorrow", 0, -1, 32503680000.0, "1e30", true} {
		if ts := Timestamp(raw); ts != "" {
			t.Errorf("false reset %s", ts)
		}
	}
}
func TestMiniMaxPlanReadingMatrix(t *testing.T) {
	for _, tc := range []struct {
		body   string
		window string
		amount float64
	}{
		{`{"model_remains":[{"model_name":"general","current_interval_used_percent":"8%","current_interval_total_percent":"100%","current_interval_status":1}]}`, "fiveHour", 92},
		{`{"data":{"model_remains":[{"model_name":"MiniMax-M3","current_weekly_used_percent":"20%","current_weekly_total_percent":"125%"}]}}`, "sevenDay", 84},
		{`{"model_remains":[{"model_name":"general","current_interval_status":3,"current_weekly_used_percent":"60%","weekly_boost_permille":1500}]}`, "sevenDay", 60},
		{`{"model_remains":[{"model_name":"general","current_interval_status":2,"current_weekly_status":3}]}`, "fiveHour", 0},
		{`{"model_remains":[{"model_name":"general","current_interval_status":3,"current_weekly_remaining_percent":"0%"}]}`, "sevenDay", 0},
		{`{"model_remains":[{"model_name":"MiniMax-M2","current_interval_remaining_percent":5},{"model_name":"general","current_weekly_remaining_percent":"70%"}]}`, "sevenDay", 70},
		{`{"model_remains":[{"model_name":"video","current_interval_remaining_percent":5}]}`, "", 0},
		{`{"model_remains":[{"model_name":"general","current_interval_used_percent":8,"current_interval_total_percent":0}]}`, "", 0},
		{`{"model_remains":[{"model_name":"general","current_weekly_remaining_percent":42,"current_weekly_total_percent":0}]}`, "", 0},
		{`{"model_remains":[{"model_name":"general","current_weekly_used_percent":10,"current_weekly_remaining_percent":10}]}`, "", 0},
		{`{"model_remains":[{"model_name":"general","current_interval_used_percent":20,"current_interval_remaining_percent":80}]}`, "fiveHour", 80},
		{`{"model_remains":[{"model_name":"general","current_weekly_used_percent":25,"current_weekly_total_percent":125,"current_weekly_remaining_percent":80}]}`, "sevenDay", 80},
		{`{"base_resp":{"status_code":"1008"},"model_remains":[{"model_name":"general","current_weekly_remaining_percent":25}]}`, "", 0},
	} {
		w := MiniMaxPlan([]byte(tc.body))
		if tc.window == "" {
			if len(w) != 0 {
				t.Errorf("unexpected window %+v", w)
			}
			continue
		}
		if len(w) != 1 || w[0].Window != tc.window || w[0].Remaining != tc.amount {
			t.Errorf("%s got %+v", tc.body, w)
		}
	}
}
