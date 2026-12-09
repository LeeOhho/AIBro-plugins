package codex

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode"
)

const (
	defaultApplicationPath = "/Applications/ChatGPT.app"
	appCodeRequirement     = `anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2" and (identifier "com.openai.chat" or identifier "com.openai.codex")`
	codexCodeRequirement   = `anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2" and identifier "codex"`

	maxLineBytes       = 256 * 1024
	maxOutputBytes     = 1 * 1024 * 1024
	maxMessages        = 256
	messageReadTimeout = 8 * time.Second
)

var executableRelativePaths = []string{
	"Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
	"Contents/Resources/codex",
}

// QuotaWindow mirrors Swift AIBroDomain.QuotaWindow.
type QuotaWindow string

const (
	WindowFiveHour QuotaWindow = "fiveHour"
	WindowSevenDay QuotaWindow = "sevenDay"
	WindowMonthly  QuotaWindow = "monthly"
	WindowOverall  QuotaWindow = "overall"
)

// RemainingPercentPayload mirrors Swift QuotaMetric.remainingPercent associated values.
type RemainingPercentPayload struct {
	Window QuotaWindow `json:"window"`
	Amount float64     `json:"amount"`
}

// QuotaMetric mirrors Swift Codable representation of QuotaMetric.
type QuotaMetric struct {
	RemainingPercent *RemainingPercentPayload `json:"remainingPercent,omitempty"`
}

// ISO8601Date encodes as RFC3339 UTC without fractional seconds so Swift JSONDecoder(.iso8601) decodes cleanly.
type ISO8601Date time.Time

func (d ISO8601Date) MarshalJSON() ([]byte, error) {
	return json.Marshal(time.Time(d).UTC().Format(time.RFC3339))
}

// SwiftResetDates encodes map[QuotaWindow]time.Time as Swift's synthesized unkeyed alternating array
// ["fiveHour", "2026-12-06T05:00:00Z", "sevenDay", "2026-12-12T00:00:00Z"].
type SwiftResetDates map[QuotaWindow]time.Time

func (r SwiftResetDates) MarshalJSON() ([]byte, error) {
	if len(r) == 0 {
		return []byte("null"), nil
	}
	order := []QuotaWindow{WindowFiveHour, WindowSevenDay, WindowMonthly, WindowOverall}
	out := make([]string, 0, len(r)*2)
	for _, w := range order {
		if ts, ok := r[w]; ok {
			out = append(out, string(w), ts.UTC().Format(time.RFC3339))
		}
	}
	return json.Marshal(out)
}

// AccountPayload mirrors Swift CodexAccountProjection.
type AccountPayload struct {
	MaskedEmail   *string         `json:"maskedEmail,omitempty"`
	PlanType      string          `json:"planType,omitempty"`
	Quota         []QuotaMetric   `json:"quota"`
	LastCheckedAt ISO8601Date     `json:"lastCheckedAt"`
	ResetDates    SwiftResetDates `json:"resetDates,omitempty"`
}

// ReadResponse mirrors Swift CodexPluginReadResponse.
type ReadResponse struct {
	Status  string          `json:"status"`
	Account *AccountPayload `json:"account,omitempty"`
}

var (
	errComponentChanged = errors.New("component changed")
	errInvalidMessage   = errors.New("invalid message")
	errSignedOut        = errors.New("signed out")
	errFreePlan         = errors.New("free plan")
	errTimeout          = errors.New("timeout")
	errOutputLimit      = errors.New("output limit exceeded")
)

type component struct {
	applicationPath string
	executablePath  string
	directories     []string
}

type fileFingerprint struct {
	device  uint64
	inode   uint64
	mode    uint32
	size    int64
	modSec  int64
	modNsec int64
}

type verifiedCache struct {
	executablePath string
	fingerprint    []fileFingerprint
}

// Reader reads official Codex quota from a verified ChatGPT.app installation.
type Reader struct {
	applicationPath string
	clientName      string
	clientVersion   string
	verifyCode      func(path string, isDir bool, requirement string) bool

	mu       sync.Mutex
	verified *verifiedCache
}

// NewReader creates a Codex quota reader using the default /Applications/ChatGPT.app path.
func NewReader(clientName, clientVersion string) *Reader {
	return &Reader{
		applicationPath: defaultApplicationPath,
		clientName:      clientName,
		clientVersion:   clientVersion,
		verifyCode:      verifyStaticCodeIdentity,
	}
}

// Read executes a read-only official Codex quota query.
func (r *Reader) Read(ctx context.Context) ReadResponse {
	comp := r.locateComponent()
	if comp == nil {
		return ReadResponse{Status: "applicationMissing"}
	}
	fp := r.trustedFingerprint(comp)
	if fp == nil {
		return ReadResponse{Status: "unavailable"}
	}
	account, err := r.readTransaction(ctx, comp, fp, time.Now())
	if err != nil {
		if errors.Is(err, errSignedOut) {
			return ReadResponse{Status: "signedOut"}
		}
		if errors.Is(err, errFreePlan) {
			return ReadResponse{Status: "freePlan"}
		}
		return ReadResponse{Status: "unavailable"}
	}
	return ReadResponse{Status: "available", Account: account}
}

func (r *Reader) locateComponent() *component {
	for _, rel := range executableRelativePaths {
		execPath := filepath.Join(r.applicationPath, rel)
		var st syscall.Stat_t
		if err := syscall.Lstat(execPath, &st); err != nil {
			continue
		}
		dir := r.applicationPath
		dirs := []string{dir}
		parts := strings.Split(rel, "/")
		for _, part := range parts[:len(parts)-1] {
			dir = filepath.Join(dir, part)
			dirs = append(dirs, dir)
		}
		return &component{
			applicationPath: r.applicationPath,
			executablePath:  execPath,
			directories:     dirs,
		}
	}
	return nil
}

func (r *Reader) trustedFingerprint(comp *component) []fileFingerprint {
	r.mu.Lock()
	defer r.mu.Unlock()

	if r.verified != nil && r.verified.executablePath == comp.executablePath {
		if current := componentFingerprint(comp); fingerprintsEqual(current, r.verified.fingerprint) {
			return r.verified.fingerprint
		}
	}
	before := componentFingerprint(comp)
	if before == nil {
		return nil
	}
	if !r.verifyCode(comp.applicationPath, true, appCodeRequirement) {
		return nil
	}
	if !r.verifyCode(comp.executablePath, false, codexCodeRequirement) {
		return nil
	}
	if after := componentFingerprint(comp); !fingerprintsEqual(after, before) {
		return nil
	}
	r.verified = &verifiedCache{
		executablePath: comp.executablePath,
		fingerprint:    before,
	}
	return before
}

func statFingerprint(path string, expectedKind uint32) (fileFingerprint, bool) {
	var st syscall.Stat_t
	if err := syscall.Lstat(path, &st); err != nil {
		return fileFingerprint{}, false
	}
	if (uint32(st.Mode) & syscall.S_IFMT) != expectedKind {
		return fileFingerprint{}, false
	}
	return fileFingerprint{
		device:  uint64(st.Dev),
		inode:   uint64(st.Ino),
		mode:    uint32(st.Mode),
		size:    st.Size,
		modSec:  st.Mtimespec.Sec,
		modNsec: st.Mtimespec.Nsec,
	}, true
}

func componentFingerprint(comp *component) []fileFingerprint {
	fps := make([]fileFingerprint, 0, len(comp.directories)+1)
	for _, dir := range comp.directories {
		fp, ok := statFingerprint(dir, syscall.S_IFDIR)
		if !ok {
			return nil
		}
		fps = append(fps, fp)
	}
	execFP, ok := statFingerprint(comp.executablePath, syscall.S_IFREG)
	if !ok || execFP.mode&0o111 == 0 || execFP.mode&0o022 != 0 {
		return nil
	}
	return append(fps, execFP)
}

func fingerprintsEqual(a, b []fileFingerprint) bool {
	if len(a) == 0 || len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func (r *Reader) readTransaction(ctx context.Context, comp *component, expectedFP []fileFingerprint, now time.Time) (*AccountPayload, error) {
	if !fingerprintsEqual(componentFingerprint(comp), expectedFP) {
		return nil, errComponentChanged
	}

	cmd := exec.Command(comp.executablePath, "app-server", "--stdio")
	cmd.Dir = "/"
	cmd.Env = boundedEnvironment()
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	devNull, err := os.OpenFile(os.DevNull, os.O_WRONLY, 0)
	if err == nil {
		cmd.Stderr = devNull
		defer devNull.Close()
	}

	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		_ = stdin.Close()
		return nil, err
	}

	if err := cmd.Start(); err != nil {
		_ = stdin.Close()
		_ = stdout.Close()
		return nil, err
	}

	waitDone := make(chan struct{})
	go func() {
		_ = cmd.Wait()
		close(waitDone)
	}()

	stopProcess := func() {
		_ = stdin.Close()
		_ = stdout.Close()
		if cmd.Process == nil {
			return
		}
		pid := cmd.Process.Pid
		if pid > 0 {
			_ = syscall.Kill(-pid, syscall.SIGTERM)
			select {
			case <-waitDone:
				return
			case <-time.After(200 * time.Millisecond):
			}
			_ = syscall.Kill(-pid, syscall.SIGKILL)
			select {
			case <-waitDone:
			case <-time.After(500 * time.Millisecond):
			}
		}
	}
	defer stopProcess()

	if !fingerprintsEqual(componentFingerprint(comp), expectedFP) {
		return nil, errComponentChanged
	}

	reader := newBoundedLineReader(stdout)

	if err := sendJSONLine(stdin, map[string]any{
		"id":     "init",
		"method": "initialize",
		"params": map[string]any{
			"clientInfo": map[string]any{
				"name":    r.clientName,
				"title":   "AI Bro",
				"version": r.clientVersion,
			},
			"capabilities": map[string]any{
				"experimentalApi":    true,
				"requestAttestation": false,
				"optOutNotificationMethods": []string{
					"command/exec/outputDelta",
					"item/agentMessage/delta",
					"item/plan/delta",
					"item/fileChange/outputDelta",
					"item/reasoning/summaryTextDelta",
					"item/reasoning/textDelta",
				},
			},
		},
	}); err != nil {
		return nil, err
	}

	initMsg, err := reader.readMessage(ctx, "init")
	if err != nil || initMsg["error"] != nil {
		return nil, errInvalidMessage
	}
	if err := sendJSONLine(stdin, map[string]any{"method": "initialized"}); err != nil {
		return nil, err
	}
	if err := sendJSONLine(stdin, map[string]any{
		"id":     "account",
		"method": "account/read",
		"params": map[string]any{"refreshToken": false},
	}); err != nil {
		return nil, err
	}

	accountMsg, err := reader.readMessage(ctx, "account")
	if err != nil {
		return nil, err
	}
	if accountMsg["error"] != nil {
		return nil, errSignedOut
	}
	resultMap, _ := accountMsg["result"].(map[string]any)
	accountMap, _ := resultMap["account"].(map[string]any)
	accountType, _ := normalizedString(accountMap["type"])
	if strings.ToLower(accountType) != "chatgpt" {
		return nil, errSignedOut
	}
	email, _ := normalizedString(accountMap["email"])
	planType := extractPlanType(accountMap)
	if IsFreePlan(planType) {
		return nil, errFreePlan
	}

	if err := sendJSONLine(stdin, map[string]any{
		"id":     "quota",
		"method": "account/rateLimits/read",
	}); err != nil {
		return nil, err
	}

	quotaMsg, err := reader.readMessage(ctx, "quota")
	if err != nil {
		return nil, err
	}
	if quotaMsg["error"] != nil {
		return nil, errInvalidMessage
	}
	quotaResult, _ := quotaMsg["result"].(map[string]any)
	payload := ProjectQuota(quotaResult, email, now)
	if payload == nil {
		quotaPlan := extractPlanTypeFromQuotaResult(quotaResult)
		if IsFreePlan(quotaPlan) {
			return nil, errFreePlan
		}
		return nil, errInvalidMessage
	}
	if payload.PlanType == "" {
		payload.PlanType = planType
	} else if planType != "" && IsFreePlan(planType) {
		payload.PlanType = planType
	}
	if IsFreePlan(payload.PlanType) {
		return nil, errFreePlan
	}
	return payload, nil
}

func boundedEnvironment() []string {
	home, _ := os.UserHomeDir()
	envMap := map[string]string{
		"HOME":        home,
		"PATH":        "/usr/bin:/bin:/usr/sbin:/sbin",
		"NO_COLOR":    "1",
		"FORCE_COLOR": "0",
	}
	for _, key := range []string{"LANG", "LC_ALL", "LOGNAME", "TMPDIR", "USER"} {
		if val, ok := os.LookupEnv(key); ok && len(val) <= 4096 && !strings.ContainsRune(val, 0) {
			envMap[key] = val
		}
	}
	env := make([]string, 0, len(envMap))
	for k, v := range envMap {
		env = append(env, k+"="+v)
	}
	return env
}

func sendJSONLine(w io.Writer, value map[string]any) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	if len(data) > maxLineBytes {
		return errOutputLimit
	}
	data = append(data, '\n')
	_, err = w.Write(data)
	return err
}

type lineResult struct {
	line []byte
	err  error
}

type boundedLineReader struct {
	lines        chan lineResult
	messageCount int
}

func newBoundedLineReader(r io.Reader) *boundedLineReader {
	ch := make(chan lineResult, 16)
	go func() {
		defer close(ch)
		br := bufio.NewReaderSize(r, 16*1024)
		totalBytes := 0
		var lineBuf bytes.Buffer
		for {
			fragment, isPrefix, err := br.ReadLine()
			if len(fragment) > 0 {
				totalBytes += len(fragment)
				if totalBytes > maxOutputBytes {
					ch <- lineResult{err: errOutputLimit}
					return
				}
				if lineBuf.Len()+len(fragment) > maxLineBytes {
					ch <- lineResult{err: errOutputLimit}
					return
				}
				_, _ = lineBuf.Write(fragment)
			}
			if err != nil {
				if err == io.EOF && lineBuf.Len() > 0 {
					out := append([]byte(nil), lineBuf.Bytes()...)
					ch <- lineResult{line: out}
					return
				}
				ch <- lineResult{err: errInvalidMessage}
				return
			}
			if isPrefix {
				continue
			}
			out := append([]byte(nil), lineBuf.Bytes()...)
			lineBuf.Reset()
			if len(out) == 0 {
				ch <- lineResult{err: errOutputLimit}
				return
			}
			ch <- lineResult{line: out}
		}
	}()
	return &boundedLineReader{lines: ch}
}

func (r *boundedLineReader) readMessage(ctx context.Context, expectedID string) (map[string]any, error) {
	for r.messageCount < maxMessages {
		timer := time.NewTimer(messageReadTimeout)
		var res lineResult
		var ok bool
		select {
		case <-ctx.Done():
			timer.Stop()
			return nil, ctx.Err()
		case <-timer.C:
			return nil, errTimeout
		case res, ok = <-r.lines:
			timer.Stop()
			if !ok {
				return nil, errInvalidMessage
			}
		}
		if res.err != nil {
			return nil, res.err
		}
		r.messageCount++
		dec := json.NewDecoder(bytes.NewReader(res.line))
		dec.UseNumber()
		var value map[string]any
		if err := dec.Decode(&value); err != nil {
			continue
		}
		id, ok := normalizedString(value["id"])
		if !ok || id != expectedID {
			continue
		}
		return value, nil
	}
	return nil, errOutputLimit
}

// ProjectQuota transforms a Codex account/rateLimits/read JSON result into AccountPayload.
func ProjectQuota(result map[string]any, email string, now time.Time) *AccountPayload {
	rateLimits := preferredRateLimits(result)
	if rateLimits == nil {
		return nil
	}
	windows := make(map[QuotaWindow]float64)
	resetDates := make(SwiftResetDates)

	for _, key := range []string{"primary", "secondary"} {
		raw, exists := rateLimits[key]
		if !exists || raw == nil {
			continue
		}
		windowMap, ok := raw.(map[string]any)
		if !ok {
			return nil
		}
		win, remaining, ok := parseQuotaWindow(windowMap)
		if !ok {
			return nil
		}
		if existing, exists := windows[win]; exists && existing != remaining {
			return nil
		}
		windows[win] = remaining
		if ts, ok := parseResetTimestamp(windowMap["resetsAt"]); ok {
			resetDates[win] = ts
		}
	}
	if len(windows) == 0 {
		return nil
	}

	order := []QuotaWindow{WindowFiveHour, WindowSevenDay}
	quota := make([]QuotaMetric, 0, len(windows))
	for _, w := range order {
		if amount, ok := windows[w]; ok {
			quota = append(quota, QuotaMetric{
				RemainingPercent: &RemainingPercentPayload{
					Window: w,
					Amount: amount,
				},
			})
		}
	}

	var masked *string
	if m := MaskedEmail(email); m != "" {
		masked = &m
	}
	var resets SwiftResetDates
	if len(resetDates) > 0 {
		resets = resetDates
	}
	planType := extractPlanType(rateLimits)
	if planType == "" {
		planType = extractPlanTypeFromQuotaResult(result)
	}
	return &AccountPayload{
		MaskedEmail:   masked,
		PlanType:      planType,
		Quota:         quota,
		LastCheckedAt: ISO8601Date(now.UTC()),
		ResetDates:    resets,
	}
}

func preferredRateLimits(result map[string]any) map[string]any {
	if byID, ok := result["rateLimitsByLimitId"].(map[string]any); ok {
		keys := sortedKeys(byID)
		for _, k := range keys {
			if !isCodexLimit(k) {
				continue
			}
			if candidate, ok := byID[k].(map[string]any); ok && containsQuotaWindow(candidate) {
				return candidate
			}
		}
	}
	if rlMap, ok := result["rateLimits"].(map[string]any); ok {
		if containsQuotaWindow(rlMap) {
			return rlMap
		}
		for _, k := range sortedKeys(rlMap) {
			if !isCodexLimit(k) {
				continue
			}
			if candidate, ok := rlMap[k].(map[string]any); ok && containsQuotaWindow(candidate) {
				return candidate
			}
		}
	}
	if items, ok := result["rateLimits"].([]any); ok {
		for _, raw := range items {
			item, ok := raw.(map[string]any)
			if !ok {
				continue
			}
			identifier, ok := normalizedString(item["limitId"])
			if !ok {
				identifier, ok = normalizedString(item["limit_id"])
			}
			if !ok {
				identifier, ok = normalizedString(item["id"])
			}
			if ok && isCodexLimit(identifier) && containsQuotaWindow(item) {
				return item
			}
		}
	}
	return nil
}

func sortedKeys(m map[string]any) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

func containsQuotaWindow(m map[string]any) bool {
	_, hasPrimary := m["primary"].(map[string]any)
	_, hasSecondary := m["secondary"].(map[string]any)
	return hasPrimary || hasSecondary
}

func parseQuotaWindow(m map[string]any) (QuotaWindow, float64, bool) {
	remaining, hasRemaining := parsePercentage(m["remainingPercent"])
	used, hasUsed := parsePercentage(m["usedPercent"])
	if hasRemaining && hasUsed && remaining != 100-used {
		return "", 0, false
	}
	var resolved float64
	if hasRemaining {
		resolved = remaining
	} else if hasUsed {
		resolved = 100 - used
	} else {
		return "", 0, false
	}

	durationKeys := []string{
		"windowDurationMins", "window_duration_mins",
		"windowMinutes", "window_minutes",
		"durationMinutes", "duration_minutes",
	}
	seen := make(map[int]struct{})
	var duration int
	for _, k := range durationKeys {
		if val, ok := parsePositiveInt(m[k]); ok {
			seen[val] = struct{}{}
			duration = val
		}
	}
	if len(seen) != 1 {
		return "", 0, false
	}
	switch duration {
	case 300:
		return WindowFiveHour, resolved, true
	case 10_080:
		return WindowSevenDay, resolved, true
	default:
		return "", 0, false
	}
}

func parsePercentage(raw any) (float64, bool) {
	var num float64
	switch v := raw.(type) {
	case json.Number:
		f, err := v.Float64()
		if err != nil {
			return 0, false
		}
		num = f
	case float64:
		num = v
	case int:
		num = float64(v)
	case int64:
		num = float64(v)
	case string:
		trimmed := strings.Trim(v, "%")
		f, err := strconv.ParseFloat(strings.TrimSpace(trimmed), 64)
		if err != nil {
			return 0, false
		}
		num = f
	default:
		return 0, false
	}
	if math.IsNaN(num) || math.IsInf(num, 0) || num < 0 || num > 100 {
		return 0, false
	}
	return math.Round(num), true
}

func parsePositiveInt(raw any) (int, bool) {
	switch v := raw.(type) {
	case json.Number:
		f, err := v.Float64()
		if err != nil || math.IsNaN(f) || math.IsInf(f, 0) || f <= 0 || f != math.Round(f) {
			return 0, false
		}
		return int(f), true
	case float64:
		if math.IsNaN(v) || math.IsInf(v, 0) || v <= 0 || v != math.Round(v) {
			return 0, false
		}
		return int(v), true
	case int:
		if v <= 0 {
			return 0, false
		}
		return v, true
	case int64:
		if v <= 0 {
			return 0, false
		}
		return int(v), true
	case string:
		n, err := strconv.Atoi(strings.TrimSpace(v))
		if err != nil || n <= 0 {
			return 0, false
		}
		return n, true
	default:
		return 0, false
	}
}

func parseResetTimestamp(raw any) (time.Time, bool) {
	var num float64
	switch v := raw.(type) {
	case bool:
		return time.Time{}, false
	case json.Number:
		f, err := v.Float64()
		if err != nil {
			return time.Time{}, false
		}
		num = f
	case float64:
		num = v
	case int64:
		num = float64(v)
	case int:
		num = float64(v)
	default:
		return time.Time{}, false
	}
	if math.IsNaN(num) || math.IsInf(num, 0) || num <= 0 || num >= 32_503_680_000 {
		return time.Time{}, false
	}
	sec := int64(num)
	return time.Unix(sec, 0).UTC(), true
}

func normalizedString(raw any) (string, bool) {
	s, ok := raw.(string)
	if !ok {
		return "", false
	}
	trimmed := strings.TrimSpace(s)
	if trimmed == "" {
		return "", false
	}
	return trimmed, true
}

func isCodexLimit(value string) bool {
	lower := strings.ToLower(value)
	return lower == "codex" || strings.HasPrefix(lower, "codex_") || strings.HasPrefix(lower, "codex-")
}

func extractPlanType(m map[string]any) string {
	if m == nil {
		return ""
	}
	for _, k := range []string{"planType", "plan_type", "chatgpt_plan_type", "plan"} {
		if s, ok := normalizedString(m[k]); ok {
			return NormalizePlanType(s)
		}
	}
	return ""
}

func extractPlanTypeFromQuotaResult(result map[string]any) string {
	if result == nil {
		return ""
	}
	if p := extractPlanType(preferredRateLimits(result)); p != "" {
		return p
	}
	if rl, ok := result["rateLimits"].(map[string]any); ok {
		if p := extractPlanType(rl); p != "" {
			return p
		}
	}
	return extractPlanType(result)
}

// NormalizePlanType canonicalizes a ChatGPT/Codex subscription plan identifier (e.g. "free", "plus", "pro").
func NormalizePlanType(raw string) string {
	return strings.ToLower(strings.TrimSpace(raw))
}

// IsFreePlan reports whether planType represents a free/unsubscribed tier whose quota should be hidden.
func IsFreePlan(planType string) bool {
	p := NormalizePlanType(planType)
	if p == "" {
		return false
	}
	return p == "free" || strings.HasPrefix(p, "free_") || strings.HasPrefix(p, "free-") ||
		p == "none" || p == "unsubscribed"
}

// FormatPlanLabel converts a normalized Codex plan type into a concise silk-screen display label.
func FormatPlanLabel(planType string) string {
	p := NormalizePlanType(planType)
	switch p {
	case "":
		return ""
	case "free":
		return "Free"
	case "go":
		return "Go"
	case "plus":
		return "Plus"
	case "pro":
		return "Pro"
	case "team":
		return "Team"
	case "business":
		return "Business"
	case "enterprise":
		return "Enterprise"
	case "edu":
		return "Edu"
	default:
		if IsFreePlan(p) {
			return "Free"
		}
		r := []rune(p)
		if len(r) == 0 || len(r) > 16 {
			return ""
		}
		r[0] = unicode.ToUpper(r[0])
		return string(r)
	}
}

// MaskedEmail obscures the local part of an email address while preserving at most 2 prefix characters.
func MaskedEmail(value string) string {
	trimmed := strings.TrimSpace(value)
	at := strings.IndexByte(trimmed, '@')
	if at <= 0 {
		return ""
	}
	domain := trimmed[at+1:]
	hasNonSpace := false
	for _, r := range domain {
		if !unicode.IsSpace(r) {
			hasNonSpace = true
			break
		}
	}
	if !hasNonSpace {
		return ""
	}
	localRunes := []rune(trimmed[:at])
	prefixLen := 2
	if len(localRunes) < prefixLen {
		prefixLen = len(localRunes)
	}
	return string(localRunes[:prefixLen]) + "***" + trimmed[at:]
}
