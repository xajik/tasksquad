package adapter

import (
	"encoding/json"
	"os"
	"strings"
)

// OpenCodeAdapter handles sst/opencode hook payloads.
// The tasksquad.ts plugin delivers the clean assistant text in the "message"
// field of the stop hook, so ExtractTranscript is a fallback-only path.
// When transcript_path is present it is a single JSON document.
type OpenCodeAdapter struct{}

func (OpenCodeAdapter) ParseStop(body []byte, isFailure bool) (StopEvent, error) {
	var p struct {
		StopReason     string `json:"stop_reason"`
		Message        string `json:"message"`
		TranscriptPath string `json:"transcript_path"`
		SessionID      string `json:"session_id"`
	}
	if err := json.Unmarshal(body, &p); err != nil {
		return StopEvent{IsFailure: isFailure}, err
	}
	return StopEvent{
		Reason:         p.StopReason,
		TranscriptPath: p.TranscriptPath,
		HookMessage:    p.Message, // plugin delivers final text here
		IsFailure:      isFailure || p.StopReason == "error",
		SessionID:      p.SessionID, // the plugin's main (non-subagent) session
	}, nil
}

func (OpenCodeAdapter) ParseNotification(body []byte) (NotificationEvent, error) {
	var p struct {
		Message        string `json:"message"`
		TranscriptPath string `json:"transcript_path"`
	}
	err := json.Unmarshal(body, &p)
	return NotificationEvent{Message: p.Message, TranscriptPath: p.TranscriptPath}, err
}

func (OpenCodeAdapter) ParseAfterAgent(_ []byte) (AfterAgentEvent, error) {
	return AfterAgentEvent{}, nil
}

// ExtractTranscript reads the JSON the TaskSquad plugin writes:
// {"messages": [{"type": "assistant", "content": "..."}, ...]}
// content can be a string or an array of text blocks.
func (OpenCodeAdapter) ExtractTranscript(path string) string {
	data, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	var doc struct {
		Messages []struct {
			Type    string `json:"type"`
			Content any    `json:"content"`
		} `json:"messages"`
	}
	if json.Unmarshal(data, &doc) != nil || len(doc.Messages) == 0 {
		return ""
	}
	for i := len(doc.Messages) - 1; i >= 0; i-- {
		m := doc.Messages[i]
		if m.Type != "gemini" && m.Type != "assistant" {
			continue
		}
		if s, ok := m.Content.(string); ok {
			return strings.TrimSpace(s)
		}
		if list, ok := m.Content.([]any); ok {
			var parts []string
			for _, block := range list {
				if b, ok := block.(map[string]any); ok {
					if text, ok := b["text"].(string); ok && text != "" {
						parts = append(parts, text)
					}
				}
			}
			if len(parts) > 0 {
				return strings.TrimSpace(strings.Join(parts, "\n"))
			}
		}
	}
	return ""
}
