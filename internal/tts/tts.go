// Package tts synthesizes spoken audio using optional external providers.
package tts

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const (
	ProviderElevenLabs  = "elevenlabs"
	DefaultBaseURL      = "https://api.elevenlabs.io"
	DefaultModel        = "eleven_flash_v2_5"
	DefaultOutputFormat = "mp3_44100_128"
	DefaultTimeout      = 15 * time.Second
	DefaultMaxTextRunes = 1000
	MaxAudioBytes       = 10 << 20 // 10 MiB cap on upstream audio responses
)

// ErrorKind classifies synthesis failures so callers can map HTTP status codes
// and decide whether to fall back or back off.
type ErrorKind string

const (
	ErrBadRequest  ErrorKind = "bad_request"
	ErrAuth        ErrorKind = "auth"
	ErrQuota       ErrorKind = "quota"
	ErrRateLimited ErrorKind = "rate_limited"
	ErrTimeout     ErrorKind = "timeout"
	ErrUpstream    ErrorKind = "upstream"
)

// Error is a classified synthesis error whose Message is safe to surface to
// clients and logs (never containing API keys or raw upstream response bodies).
type Error struct {
	Kind       ErrorKind
	StatusCode int
	Message    string
}

func (e *Error) Error() string { return e.Message }

// Audio holds synthesized speech bytes and their MIME content type.
type Audio struct {
	Data        []byte
	ContentType string
}

// Stream holds an open synthesized speech stream and its MIME content type.
// Callers must close Body when finished reading.
type Stream struct {
	Body        io.ReadCloser
	ContentType string
}

// Config configures a TTS Client. Side effects (Do, Dial) can be replaced inline in tests.
type Config struct {
	Provider     string
	APIKey       string
	VoiceID      string
	Model        string
	OutputFormat string
	BaseURL      string
	Timeout      time.Duration
	MaxTextRunes int
	Do           func(*http.Request) (*http.Response, error)
	Dial         func(ctx context.Context, rawURL string, header http.Header) (WSConn, *http.Response, error)
}

// Client synthesizes text to audio via an external TTS provider.
// Never log requests: their headers carry API credentials.
type Client struct {
	do           func(*http.Request) (*http.Response, error)
	dial         func(ctx context.Context, rawURL string, header http.Header) (WSConn, *http.Response, error)
	baseURL      string
	apiKey       string
	voiceID      string
	model        string
	outputFormat string
	timeout      time.Duration
	maxTextRunes int
}

// New validates cfg and builds a Client.
func New(cfg Config) (*Client, error) {
	if cfg.Provider != ProviderElevenLabs {
		return nil, fmt.Errorf("tts: unsupported provider %q", cfg.Provider)
	}
	apiKey := strings.TrimSpace(cfg.APIKey)
	if apiKey == "" {
		return nil, errors.New("tts: api key is required")
	}
	if !ValidToken(cfg.VoiceID) {
		return nil, errors.New("tts: voice_id must contain only letters, digits, - or _")
	}
	if cfg.OutputFormat != "" && !ValidToken(cfg.OutputFormat) {
		return nil, errors.New("tts: output_format must contain only letters, digits, - or _")
	}
	if cfg.Timeout < 0 {
		return nil, errors.New("tts: timeout must not be negative")
	}
	if cfg.MaxTextRunes < 0 {
		return nil, errors.New("tts: max text length must not be negative")
	}

	model := strings.TrimSpace(cfg.Model)
	if model == "" {
		model = DefaultModel
	}
	outputFormat := cfg.OutputFormat
	if outputFormat == "" {
		outputFormat = DefaultOutputFormat
	}
	baseURL := strings.TrimRight(cfg.BaseURL, "/")
	if baseURL == "" {
		baseURL = DefaultBaseURL
	}
	timeout := cfg.Timeout
	if timeout == 0 {
		timeout = DefaultTimeout
	}
	maxRunes := cfg.MaxTextRunes
	if maxRunes == 0 {
		maxRunes = DefaultMaxTextRunes
	}
	do := cfg.Do
	if do == nil {
		// Refuse redirects so xi-api-key is never forwarded to another host.
		httpClient := &http.Client{
			Timeout: timeout,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		}
		do = httpClient.Do
	}
	dial := cfg.Dial
	if dial == nil {
		dial = newDefaultDialer()
	}

	return &Client{
		do:           do,
		dial:         dial,
		baseURL:      baseURL,
		apiKey:       apiKey,
		voiceID:      cfg.VoiceID,
		model:        model,
		outputFormat: outputFormat,
		timeout:      timeout,
		maxTextRunes: maxRunes,
	}, nil
}

// ValidToken reports whether s is a non-empty identifier made of ASCII letters,
// digits, hyphens or underscores, safe for URL path and query segments.
func ValidToken(s string) bool {
	if s == "" {
		return false
	}
	for _, r := range s {
		if !(r == '-' || r == '_' || (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9')) {
			return false
		}
	}
	return true
}

type elevenLabsRequest struct {
	Text    string `json:"text"`
	ModelID string `json:"model_id"`
}

// Synthesize converts text into spoken audio bytes.
func (c *Client) Synthesize(ctx context.Context, text string) (Audio, error) {
	if usesDialogueWebSocket(c.model) {
		return c.synthesizeDialogue(ctx, text)
	}
	resp, reqCtx, cancel, err := c.sendRequest(ctx, text, false)
	if err != nil {
		return Audio{}, err
	}
	defer cancel()
	defer resp.Body.Close()

	data, err := io.ReadAll(io.LimitReader(resp.Body, MaxAudioBytes+1))
	if err != nil {
		return Audio{}, classifyReadError(ctx, reqCtx, err)
	}
	if len(data) == 0 {
		return Audio{}, &Error{Kind: ErrUpstream, Message: "TTS returned empty audio"}
	}
	if len(data) > MaxAudioBytes {
		return Audio{}, &Error{Kind: ErrUpstream, Message: "TTS response too large"}
	}

	return Audio{
		Data:        data,
		ContentType: audioContentType(resp.Header.Get("Content-Type")),
	}, nil
}

// SynthesizeStream converts text into a streaming spoken audio response using
// ElevenLabs' streaming HTTP endpoint (or the Text to Dialogue WebSocket for
// eleven_v3* and eleven_v4* models). It reads the first non-empty chunk before
// returning so empty or immediately failing upstream streams still report an
// error before HTTP response headers are written.
func (c *Client) SynthesizeStream(ctx context.Context, text string) (Stream, error) {
	if usesDialogueWebSocket(c.model) {
		return c.synthesizeDialogueStream(ctx, text)
	}
	resp, reqCtx, cancel, err := c.sendRequest(ctx, text, true)
	if err != nil {
		return Stream{}, err
	}

	var first [4096]byte
	var firstN int
	var firstErr error
	for firstN == 0 && firstErr == nil {
		firstN, firstErr = resp.Body.Read(first[:])
	}
	if firstErr != nil && firstErr != io.EOF {
		_ = resp.Body.Close()
		cancel()
		return Stream{}, classifyReadError(ctx, reqCtx, firstErr)
	}
	if firstN == 0 {
		_ = resp.Body.Close()
		cancel()
		return Stream{}, &Error{Kind: ErrUpstream, Message: "TTS returned empty audio"}
	}

	ct := audioContentType(resp.Header.Get("Content-Type"))
	if firstErr == io.EOF {
		_ = resp.Body.Close()
		cancel()
		return Stream{
			Body:        io.NopCloser(bytes.NewReader(append([]byte(nil), first[:firstN]...))),
			ContentType: ct,
		}, nil
	}

	return Stream{
		Body: &streamBody{
			prefix:    append([]byte(nil), first[:firstN]...),
			body:      resp.Body,
			remaining: int64(MaxAudioBytes - firstN),
			ctx:       ctx,
			reqCtx:    reqCtx,
			cancel:    cancel,
		},
		ContentType: ct,
	}, nil
}

func (c *Client) validateText(text string) (string, error) {
	text = strings.TrimSpace(text)
	if text == "" {
		return "", &Error{Kind: ErrBadRequest, Message: "text is required"}
	}
	if utf8.RuneCountInString(text) > c.maxTextRunes {
		return "", &Error{
			Kind:    ErrBadRequest,
			Message: fmt.Sprintf("text exceeds %d characters", c.maxTextRunes),
		}
	}
	return text, nil
}

func (c *Client) sendRequest(ctx context.Context, text string, stream bool) (*http.Response, context.Context, context.CancelFunc, error) {
	text, err := c.validateText(text)
	if err != nil {
		return nil, nil, nil, err
	}

	reqCtx, cancel := context.WithTimeout(ctx, c.timeout)

	payload, err := json.Marshal(elevenLabsRequest{
		Text:    text,
		ModelID: c.model,
	})
	if err != nil {
		cancel()
		return nil, nil, nil, &Error{Kind: ErrUpstream, Message: "TTS request encoding failed"}
	}

	path := "/v1/text-to-speech/" + url.PathEscape(c.voiceID)
	if stream {
		path += "/stream"
	}
	endpoint := c.baseURL + path + "?output_format=" + url.QueryEscape(c.outputFormat)
	req, err := http.NewRequestWithContext(reqCtx, http.MethodPost, endpoint, bytes.NewReader(payload))
	if err != nil {
		cancel()
		return nil, nil, nil, &Error{Kind: ErrUpstream, Message: "TTS request creation failed"}
	}
	req.Header.Set("xi-api-key", c.apiKey)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "audio/mpeg")

	resp, err := c.do(req)
	if err != nil {
		cancel()
		if ctx.Err() == context.Canceled && errors.Is(err, context.Canceled) {
			return nil, nil, nil, context.Canceled
		}
		if isTimeout(err, reqCtx) {
			return nil, nil, nil, &Error{Kind: ErrTimeout, Message: "TTS request timed out"}
		}
		return nil, nil, nil, &Error{Kind: ErrUpstream, Message: "TTS transport failed"}
	}

	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		_ = resp.Body.Close()
		cancel()
		return nil, nil, nil, classifyStatus(resp.StatusCode, body)
	}

	return resp, reqCtx, cancel, nil
}

func classifyReadError(ctx, reqCtx context.Context, err error) error {
	if ctx.Err() == context.Canceled && errors.Is(err, context.Canceled) {
		return context.Canceled
	}
	if isTimeout(err, reqCtx) {
		return &Error{Kind: ErrTimeout, Message: "TTS response timed out"}
	}
	return &Error{Kind: ErrUpstream, Message: "TTS audio read failed"}
}

type streamBody struct {
	prefix    []byte
	body      io.ReadCloser
	remaining int64
	ctx       context.Context
	reqCtx    context.Context
	cancel    context.CancelFunc
	closeOnce sync.Once
}

func (s *streamBody) Read(p []byte) (int, error) {
	if len(s.prefix) > 0 {
		n := copy(p, s.prefix)
		s.prefix = s.prefix[n:]
		return n, nil
	}
	if s.remaining <= 0 {
		var probe [1]byte
		n, err := s.body.Read(probe[:])
		if n > 0 {
			return 0, &Error{Kind: ErrUpstream, Message: "TTS response too large"}
		}
		if err == nil {
			return 0, nil
		}
		if err == io.EOF {
			return 0, io.EOF
		}
		return 0, classifyReadError(s.ctx, s.reqCtx, err)
	}
	if int64(len(p)) > s.remaining {
		p = p[:s.remaining]
	}
	n, err := s.body.Read(p)
	s.remaining -= int64(n)
	if err != nil && err != io.EOF {
		return n, classifyReadError(s.ctx, s.reqCtx, err)
	}
	return n, err
}

func (s *streamBody) Close() error {
	var err error
	s.closeOnce.Do(func() {
		// Close body before cancelling reqCtx so net/http can return the
		// keep-alive connection to the pool when the stream reached EOF.
		err = s.body.Close()
		s.cancel()
	})
	return err
}

func isTimeout(err error, reqCtx context.Context) bool {
	if errors.Is(err, context.DeadlineExceeded) || errors.Is(reqCtx.Err(), context.DeadlineExceeded) {
		return true
	}
	var netErr net.Error
	return errors.As(err, &netErr) && netErr.Timeout()
}

func audioContentType(header string) string {
	if header != "" {
		if mediaType, _, err := mime.ParseMediaType(header); err == nil && strings.HasPrefix(mediaType, "audio/") {
			return mediaType
		}
	}
	return "audio/mpeg"
}

// classifyStatus maps ElevenLabs HTTP status codes and structured detail.status
// values into safe Error kinds. ElevenLabs commonly reports quota_exceeded with
// HTTP 401 or 403, so the response detail is checked before treating 401 as auth.
func classifyStatus(statusCode int, body []byte) *Error {
	detailStatus := parseDetailStatus(body)
	switch detailStatus {
	case "quota_exceeded":
		return &Error{Kind: ErrQuota, StatusCode: statusCode, Message: "TTS quota exceeded"}
	case "rate_limit_exceeded", "concurrent_limit_exceeded", "too_many_concurrent_requests", "system_busy":
		return &Error{Kind: ErrRateLimited, StatusCode: statusCode, Message: "TTS rate limited"}
	case "text_too_long":
		return &Error{Kind: ErrBadRequest, StatusCode: statusCode, Message: "TTS text is too long"}
	case "invalid_api_key", "missing_permissions":
		return &Error{Kind: ErrAuth, StatusCode: statusCode, Message: "TTS authentication failed"}
	}

	switch statusCode {
	case http.StatusPaymentRequired:
		return &Error{Kind: ErrQuota, StatusCode: statusCode, Message: "TTS quota exceeded"}
	case http.StatusTooManyRequests:
		return &Error{Kind: ErrRateLimited, StatusCode: statusCode, Message: "TTS rate limited"}
	case http.StatusUnauthorized, http.StatusForbidden:
		return &Error{Kind: ErrAuth, StatusCode: statusCode, Message: "TTS authentication failed"}
	case http.StatusRequestTimeout, http.StatusGatewayTimeout:
		return &Error{Kind: ErrTimeout, StatusCode: statusCode, Message: "TTS request timed out"}
	default:
		return &Error{
			Kind:       ErrUpstream,
			StatusCode: statusCode,
			Message:    fmt.Sprintf("TTS upstream error (HTTP %d)", statusCode),
		}
	}
}

func parseDetailStatus(body []byte) string {
	var envelope struct {
		Detail json.RawMessage `json:"detail"`
	}
	if err := json.Unmarshal(body, &envelope); err != nil || len(envelope.Detail) == 0 {
		return ""
	}
	var detail struct {
		Status string `json:"status"`
	}
	if err := json.Unmarshal(envelope.Detail, &detail); err != nil {
		return ""
	}
	return strings.ToLower(strings.TrimSpace(detail.Status))
}
