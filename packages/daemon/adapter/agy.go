package adapter

import (
	"bufio"
	"encoding/json"
	"os"
	"strings"
)

// AgyAdapter handles Antigravity CLI hook payloads and JSONL transcripts.
type AgyAdapter struct{}

// ParseStop reads a Stop hook. agy also fires Stop for subagents (which have their
// own conversation) and when a turn ends while background work is still running
// (fullyIdle false). It wakes up by itself after those, so they don't end the turn.
func (AgyAdapter) ParseStop(body []byte, isFailure bool) (StopEvent, error) {
	var p struct {
		TerminationReason  string `json:"terminationReason"`
		Error              string `json:"error"`
		TranscriptPath     string `json:"transcriptPath"`
		ConversationID     string `json:"conversationId"`
		RootConversationID string `json:"rootConversationId"`
		FullyIdle          *bool  `json:"fullyIdle"`
	}
	if err := json.Unmarshal(body, &p); err != nil {
		return StopEvent{IsFailure: isFailure}, err
	}
	failed := isFailure || p.TerminationReason == "ERROR"
	ev := StopEvent{
		Reason:         p.TerminationReason,
		TranscriptPath: p.TranscriptPath,
		IsFailure:      failed,
		SessionID:      p.ConversationID,
		Ignore: (p.RootConversationID != "" && p.RootConversationID != p.ConversationID) ||
			(p.FullyIdle != nil && !*p.FullyIdle && !failed),
	}
	if failed {
		ev.HookMessage = p.Error
	}
	return ev, nil
}

// agy has no notification or after-agent hook.
func (AgyAdapter) ParseNotification(_ []byte) (NotificationEvent, error) {
	return NotificationEvent{}, nil
}
func (AgyAdapter) ParseAfterAgent(_ []byte) (AfterAgentEvent, error) { return AfterAgentEvent{}, nil }

// ExtractTranscript returns the last text the model wrote in the current turn:
// one step per line, {"type":"PLANNER_RESPONSE","content":"…"}. An earlier turn's
// reply is never returned for a turn that ended without text.
func (AgyAdapter) ExtractTranscript(path string) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	last := ""
	reader := bufio.NewReader(f)
	for {
		line, err := reader.ReadBytes('\n')
		var step struct {
			Type    string `json:"type"`
			Content string `json:"content"`
		}
		if json.Unmarshal(line, &step) == nil {
			switch step.Type {
			case "USER_INPUT":
				last = ""
			case "PLANNER_RESPONSE":
				if text := strings.TrimSpace(step.Content); text != "" {
					last = text
				}
			}
		}
		if err != nil {
			return last
		}
	}
}
