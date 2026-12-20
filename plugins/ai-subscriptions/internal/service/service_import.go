package service

import (
	"context"
	"fmt"
	"strings"
)

// The current page contains only display data and a random, session-bound row ID.
// Addresses and keys for the transaction always come from the original local pair.
func localServicePicker(session *scanSession, banner *statusBanner, en bool) PageDocument {
	page := PageDocument{Title: tr(en, "从本机导入", "Import from Mac"),
		HeaderActions: []UIAction{{ID: "service.back", Title: tr(en, "返回", "Back"), Style: "quiet", SystemImage: "chevron.left"}}}
	if banner != nil && banner.Tone == "warning" {
		page.Blocks = append(page.Blocks, simpleNote("import-notice", banner.Title, "warning"))
	}
	rows := []map[string]any{}
	for _, c := range session.Candidates {
		for _, k := range c.Keys {
			if k.AlreadyImported || k.MaskedHint == "" {
				continue
			}
			hint := k.MaskedHint
			if len(k.Sources) > 0 {
				hint = strings.Join(k.Sources, " / ") + " · " + hint
			}
			title := c.BaseURL
			if len(title) > 480 {
				title = hostDisplayName(title)
			}
			row := map[string]any{"id": k.KeyID, "title": title, "subtitle": hint, "systemImage": "key.horizontal",
				"actions": []UIAction{{ID: "service.import", Title: tr(en, "导入", "Import"), Style: "secondary",
					Payload: map[string]string{"candidateId": k.KeyID}}}}
			if k.Issue != "" {
				row["subtitle"] = hint + " · " + k.Issue
				row["tone"] = "warning"
			}
			rows = append(rows, row)
		}
	}
	if len(rows) == 0 {
		page.Blocks = append(page.Blocks, UIBlock{Type: "empty", ID: "no-new-services", Title: tr(en, "未找到新的服务或 Key", "No new services or keys found"),
			SystemImage: "key.horizontal", Action: &UIAction{ID: "service.discover", Title: tr(en, "重新扫描", "Scan again"), Style: "quiet"}})
	}
	for i := 0; len(rows) > 0; i++ {
		n := min(len(rows), 128)
		page.Blocks = append(page.Blocks, UIBlock{Type: "instrument", ID: fmt.Sprintf("imports-%d", i), Panel: map[string]any{"layout": "rows", "items": rows[:n]}})
		rows = rows[n:]
	}
	return page
}

// serviceMu serializes selection, manual edits and a new scan. Never hold the
// state lock during an origin request or a vault write.
func (e *Engine) importSelectedService(ctx context.Context, id string, en bool) string {
	e.mu.Lock()
	session := e.scanSession
	if session == nil || !session.perKey || !e.now().Before(session.ExpiresAt) {
		e.clearScanSessionLocked()
		e.mu.Unlock()
		return tr(en, "请重新选择「从本机导入」。", "Choose Import from Mac again.")
	}
	var input map[string]any
	var selected *scanKeyCandidate
	for _, c := range session.Candidates {
		for i := range c.Keys {
			k := &c.Keys[i]
			if id != "" && k.KeyID == id && !k.AlreadyImported && k.RawKey != "" {
				input = map[string]any{"baseURL": c.BaseURL, "apiKey": k.RawKey, "selectedModel": k.SuggestedModel}
				selected = k
				break
			}
		}
		if selected != nil {
			break
		}
	}
	e.mu.Unlock()
	if selected == nil {
		return ""
	}
	if msg := e.addService(ctx, input, en, true); msg != "" {
		return msg
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.scanSession != session {
		return ""
	}
	selected.RawKey = ""
	selected.AlreadyImported = true
	for _, candidate := range session.Candidates {
		if candidate.newKeyCount() > 0 {
			return ""
		}
	}
	e.clearScanSessionLocked()
	return ""
}
