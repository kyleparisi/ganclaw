package codex

import "encoding/json"

// Hand-written subset of the codex app-server protocol. The full JSON Schema
// lives in ./schema (regenerate with `codex app-server generate-json-schema`).

type clientInfo struct {
	Name    string `json:"name"`
	Title   string `json:"title,omitempty"`
	Version string `json:"version"`
}

type clientCapabilities struct {
	ExperimentalAPI bool `json:"experimentalApi,omitempty"`
}

type initializeParams struct {
	ClientInfo   clientInfo          `json:"clientInfo"`
	Capabilities *clientCapabilities `json:"capabilities,omitempty"`
}

type initializeResponse struct {
	CodexHome string `json:"codexHome"`
	UserAgent string `json:"userAgent"`
}

type threadParams struct {
	ThreadID              string         `json:"threadId,omitempty"` // resume only
	Cwd                   string         `json:"cwd,omitempty"`
	Model                 string         `json:"model,omitempty"`
	DeveloperInstructions string         `json:"developerInstructions,omitempty"`
	ApprovalPolicy        string         `json:"approvalPolicy,omitempty"` // untrusted | on-request | never
	Sandbox               string         `json:"sandbox,omitempty"`        // read-only | workspace-write | danger-full-access
	Config                map[string]any `json:"config,omitempty"`         // per-thread config overrides
	ServiceName           string         `json:"serviceName,omitempty"`    // start only
	ExcludeTurns          bool           `json:"excludeTurns,omitempty"`   // resume only
}

type configReadParams struct {
	Cwd string `json:"cwd,omitempty"`
}

type configReadResponse struct {
	Config struct {
		MCPServers map[string]json.RawMessage `json:"mcp_servers"`
	} `json:"config"`
}

type threadResponse struct {
	Thread struct {
		ID string `json:"id"`
	} `json:"thread"`
	Model string `json:"model"`
}

type userInput struct {
	Type string `json:"type"`           // "text" | "localImage"
	Text string `json:"text,omitempty"` // text
	Path string `json:"path,omitempty"` // localImage
}

type turnStartParams struct {
	ThreadID string      `json:"threadId"`
	Input    []userInput `json:"input"`
	Model    string      `json:"model,omitempty"`
}

type turnInterruptParams struct {
	ThreadID string `json:"threadId"`
	TurnID   string `json:"turnId"`
}

type turn struct {
	ID     string     `json:"id"`
	Status string     `json:"status"` // completed | interrupted | failed | inProgress
	Error  *turnError `json:"error"`
}

type turnStartResponse struct {
	Turn turn `json:"turn"`
}

type turnError struct {
	Message           string          `json:"message"`
	AdditionalDetails string          `json:"additionalDetails"`
	CodexErrorInfo    json.RawMessage `json:"codexErrorInfo"`
}

// Code returns the error code: either the plain string form
// ("usageLimitExceeded") or the single key of the object form
// ({"httpConnectionFailed": {...}}).
func (e *turnError) Code() string {
	if e == nil || len(e.CodexErrorInfo) == 0 {
		return ""
	}
	var s string
	if json.Unmarshal(e.CodexErrorInfo, &s) == nil {
		return s
	}
	var m map[string]json.RawMessage
	if json.Unmarshal(e.CodexErrorInfo, &m) == nil {
		for k := range m {
			return k
		}
	}
	return ""
}

// account/rateLimits/read

type rateLimitsResponse struct {
	OrdinaryUsageAllowed *bool             `json:"ordinaryUsageAllowed"`
	RateLimits           rateLimitSnapshot `json:"rateLimits"`
}

type rateLimitSnapshot struct {
	LimitID              string           `json:"limitId"`
	Primary              *rateLimitWindow `json:"primary"`
	Secondary            *rateLimitWindow `json:"secondary"`
	PlanType             string           `json:"planType"`
	RateLimitReachedType *string          `json:"rateLimitReachedType"`
	Credits              *struct {
		HasCredits bool   `json:"hasCredits"`
		Unlimited  bool   `json:"unlimited"`
		Balance    string `json:"balance"`
	} `json:"credits"`
}

type rateLimitWindow struct {
	UsedPercent        float64 `json:"usedPercent"`
	WindowDurationMins int64   `json:"windowDurationMins"`
	ResetsAt           int64   `json:"resetsAt"` // unix seconds
}

// thread/realtime/* (experimental v3 WebRTC)

type realtimeTransport struct {
	Type string `json:"type"`          // "webrtc"
	SDP  string `json:"sdp,omitempty"` // client SDP offer
}

type threadRealtimeStartParams struct {
	ThreadID                  string            `json:"threadId"`
	OutputModality            string            `json:"outputModality"` // "audio"
	Version                   string            `json:"version,omitempty"`
	Voice                     string            `json:"voice,omitempty"`
	Transport                 realtimeTransport `json:"transport"`
	DelegationAckFiller       *bool             `json:"delegationAckFiller,omitempty"`
	RealtimeStartInstructions string            `json:"realtimeStartInstructions,omitempty"`
}

type threadRealtimeStopParams struct {
	ThreadID string `json:"threadId"`
}

type threadRealtimeStartedNotification struct {
	ThreadID          string `json:"threadId"`
	RealtimeSessionID string `json:"realtimeSessionId"`
	Version           string `json:"version"`
}

type threadRealtimeSDPNotification struct {
	ThreadID string `json:"threadId"`
	SDP      string `json:"sdp"`
}

type threadRealtimeTranscriptDeltaNotification struct {
	ThreadID string `json:"threadId"`
	Role     string `json:"role"`
	Delta    string `json:"delta"`
}

type threadRealtimeTranscriptDoneNotification struct {
	ThreadID string `json:"threadId"`
	Role     string `json:"role"`
	Text     string `json:"text"`
}

type threadRealtimeErrorNotification struct {
	ThreadID string `json:"threadId"`
	Message  string `json:"message"`
}

type threadRealtimeClosedNotification struct {
	ThreadID string `json:"threadId"`
	Reason   string `json:"reason"`
}

// Notifications.

type agentMessageDelta struct {
	ThreadID string `json:"threadId"`
	TurnID   string `json:"turnId"`
	ItemID   string `json:"itemId"`
	Delta    string `json:"delta"`
}

type itemNotification struct {
	ThreadID string     `json:"threadId"`
	TurnID   string     `json:"turnId"`
	Item     threadItem `json:"item"`
}

type threadItem struct {
	ID    string `json:"id"`
	Type  string `json:"type"`
	Text  string `json:"text"`  // agentMessage
	Phase string `json:"phase"` // agentMessage: commentary | final_answer | "" (unknown)
}

type turnCompleted struct {
	ThreadID string `json:"threadId"`
	Turn     turn   `json:"turn"`
}

type errorNotification struct {
	ThreadID  string    `json:"threadId"`
	TurnID    string    `json:"turnId"`
	Error     turnError `json:"error"`
	WillRetry bool      `json:"willRetry"`
}
