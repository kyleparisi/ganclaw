package tts

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
)

// maxWSMessageBytes bounds a single Text to Dialogue WebSocket frame so large
// base64-encoded audio chunks do not hit coder/websocket's 32 KiB default limit
// while still capping memory at MaxAudioBytes (plus JSON framing overhead).
var maxWSMessageBytes = int64(base64.StdEncoding.EncodedLen(MaxAudioBytes)) + (64 << 10)

// WSConn is the minimal WebSocket connection used by ElevenLabs dialogue TTS.
type WSConn interface {
	WriteJSON(ctx context.Context, v any) error
	ReadMessage(ctx context.Context) ([]byte, error)
	Close() error
}

type coderWSConn struct {
	conn *websocket.Conn
}

func (c *coderWSConn) WriteJSON(ctx context.Context, v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return c.conn.Write(ctx, websocket.MessageText, b)
}

func (c *coderWSConn) ReadMessage(ctx context.Context) ([]byte, error) {
	msgType, data, err := c.conn.Read(ctx)
	if err != nil {
		return nil, err
	}
	if msgType != websocket.MessageText {
		return nil, fmt.Errorf("unexpected websocket message type %v", msgType)
	}
	return data, nil
}

func (c *coderWSConn) Close() error {
	return c.conn.CloseNow()
}

func newDefaultDialer() func(context.Context, string, http.Header) (WSConn, *http.Response, error) {
	// Refuse redirects so xi-api-key is never forwarded to another host.
	// Leave Timeout unset on HTTPClient: coder/websocket bounds dialing and I/O
	// via the request context instead.
	httpClient := &http.Client{
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	return func(ctx context.Context, rawURL string, header http.Header) (WSConn, *http.Response, error) {
		conn, resp, err := websocket.Dial(ctx, rawURL, &websocket.DialOptions{
			HTTPClient: httpClient,
			HTTPHeader: header,
		})
		if err != nil {
			return nil, resp, err
		}
		conn.SetReadLimit(maxWSMessageBytes)
		return &coderWSConn{conn: conn}, resp, nil
	}
}

// usesDialogueWebSocket reports whether an ElevenLabs model requires the Text
// to Dialogue WebSocket (/v1/text-to-dialogue/stream-input) rather than the
// HTTP /v1/text-to-speech endpoint.
func usesDialogueWebSocket(model string) bool {
	return strings.HasPrefix(model, "eleven_v4") || strings.HasPrefix(model, "eleven_v3")
}

type ttdInitMessage struct {
	Voices []string `json:"voices"`
}

type ttdVoiceInput struct {
	Text    string `json:"text"`
	VoiceID string `json:"voice_id"`
	NewTurn bool   `json:"new_turn"`
}

type ttdInputsMessage struct {
	Inputs []ttdVoiceInput `json:"inputs"`
}

type ttdCloseMessage struct {
	CloseSocket bool `json:"close_socket"`
}

type ttdServerMessage struct {
	Audio               string `json:"audio"`
	IsFinal             bool   `json:"is_final"`
	IsFinalAudioForTurn bool   `json:"is_final_audio_for_turn"`
	Error               string `json:"error"`
	Message             string `json:"message"`
	Code                int    `json:"code"`
}

func (c *Client) dialogueEndpoint() (string, error) {
	u, err := url.Parse(c.baseURL)
	if err != nil || u.Host == "" {
		return "", &Error{Kind: ErrUpstream, Message: "TTS request creation failed"}
	}
	switch strings.ToLower(u.Scheme) {
	case "https":
		u.Scheme = "wss"
	case "http":
		u.Scheme = "ws"
	case "wss", "ws":
		// Keep explicit WebSocket schemes unchanged.
	default:
		return "", &Error{Kind: ErrUpstream, Message: "TTS request creation failed"}
	}
	u.Path = strings.TrimRight(u.Path, "/") + "/v1/text-to-dialogue/stream-input"
	q := u.Query()
	q.Set("model_id", c.model)
	q.Set("output_format", c.outputFormat)
	u.RawQuery = q.Encode()
	return u.String(), nil
}

func (c *Client) synthesizeDialogue(ctx context.Context, text string) (Audio, error) {
	stream, err := c.synthesizeDialogueStream(ctx, text)
	if err != nil {
		return Audio{}, err
	}
	defer stream.Body.Close()

	data, err := io.ReadAll(stream.Body)
	if err != nil {
		return Audio{}, err
	}
	if len(data) == 0 {
		return Audio{}, &Error{Kind: ErrUpstream, Message: "TTS returned empty audio"}
	}
	return Audio{
		Data:        data,
		ContentType: stream.ContentType,
	}, nil
}

func (c *Client) synthesizeDialogueStream(ctx context.Context, text string) (Stream, error) {
	text, err := c.validateText(text)
	if err != nil {
		return Stream{}, err
	}
	endpoint, err := c.dialogueEndpoint()
	if err != nil {
		return Stream{}, err
	}

	reqCtx, cancel := context.WithTimeout(ctx, c.timeout)

	header := http.Header{}
	header.Set("xi-api-key", c.apiKey)

	conn, resp, err := c.dial(reqCtx, endpoint, header)
	if err != nil {
		var statusCode int
		var body []byte
		if resp != nil {
			statusCode = resp.StatusCode
			if resp.Body != nil {
				body, _ = io.ReadAll(io.LimitReader(resp.Body, 4096))
				_ = resp.Body.Close()
			}
		}
		cancel()
		if statusCode != 0 && statusCode != http.StatusSwitchingProtocols {
			return Stream{}, classifyStatus(statusCode, body)
		}
		return Stream{}, classifyTransportError(ctx, reqCtx, err)
	}
	if resp != nil && resp.Body != nil {
		_ = resp.Body.Close()
	}

	frames := []any{
		ttdInitMessage{Voices: []string{c.voiceID}},
		ttdInputsMessage{Inputs: []ttdVoiceInput{{
			Text:    text,
			VoiceID: c.voiceID,
			NewTurn: false,
		}}},
		ttdCloseMessage{CloseSocket: true},
	}
	for _, frame := range frames {
		if err := conn.WriteJSON(reqCtx, frame); err != nil {
			err = classifyWSWriteError(ctx, reqCtx, conn, err)
			_ = conn.Close()
			cancel()
			return Stream{}, err
		}
	}

	body := &wsStreamBody{
		conn:      conn,
		remaining: MaxAudioBytes,
		ctx:       ctx,
		reqCtx:    reqCtx,
		cancel:    cancel,
	}

	chunk, final, err := body.nextFrame()
	if err != nil {
		_ = body.Close()
		return Stream{}, err
	}
	if len(chunk) == 0 {
		_ = body.Close()
		return Stream{}, &Error{Kind: ErrUpstream, Message: "TTS returned empty audio"}
	}

	ct := contentTypeForOutputFormat(c.outputFormat)
	if final {
		_ = body.Close()
		return Stream{
			Body:        io.NopCloser(bytes.NewReader(chunk)),
			ContentType: ct,
		}, nil
	}

	body.buf = chunk
	return Stream{
		Body:        body,
		ContentType: ct,
	}, nil
}

type wsStreamBody struct {
	conn      WSConn
	buf       []byte
	done      bool
	remaining int64
	ctx       context.Context
	reqCtx    context.Context
	cancel    context.CancelFunc
	closeOnce sync.Once
}

func (s *wsStreamBody) Read(p []byte) (int, error) {
	if len(s.buf) > 0 {
		n := copy(p, s.buf)
		s.buf = s.buf[n:]
		return n, nil
	}
	if s.done {
		return 0, io.EOF
	}
	if len(p) == 0 {
		return 0, nil
	}
	chunk, final, err := s.nextFrame()
	if err != nil {
		return 0, err
	}
	if final {
		s.done = true
	}
	if len(chunk) == 0 {
		return 0, io.EOF
	}
	n := copy(p, chunk)
	if n < len(chunk) {
		s.buf = chunk[n:]
		return n, nil
	}
	if s.done {
		return n, io.EOF
	}
	return n, nil
}

func (s *wsStreamBody) nextFrame() ([]byte, bool, error) {
	for {
		raw, err := s.conn.ReadMessage(s.reqCtx)
		if err != nil {
			return nil, false, classifyReadError(s.ctx, s.reqCtx, err)
		}
		var msg ttdServerMessage
		if err := json.Unmarshal(raw, &msg); err != nil {
			return nil, false, &Error{Kind: ErrUpstream, Message: "TTS response decode failed"}
		}
		if msg.Error != "" {
			return nil, false, classifyWSError(msg.Error)
		}
		var chunk []byte
		if msg.Audio != "" {
			decoded, err := base64.StdEncoding.DecodeString(msg.Audio)
			if err != nil {
				return nil, false, &Error{Kind: ErrUpstream, Message: "TTS audio decode failed"}
			}
			chunk = decoded
		}
		if len(chunk) > 0 {
			if int64(len(chunk)) > s.remaining {
				return nil, false, &Error{Kind: ErrUpstream, Message: "TTS response too large"}
			}
			s.remaining -= int64(len(chunk))
			return chunk, msg.IsFinal, nil
		}
		if msg.IsFinal {
			return nil, true, nil
		}
	}
}

func (s *wsStreamBody) Close() error {
	var err error
	s.closeOnce.Do(func() {
		err = s.conn.Close()
		s.cancel()
	})
	return err
}

func classifyTransportError(ctx, reqCtx context.Context, err error) error {
	if ctx.Err() == context.Canceled && errors.Is(err, context.Canceled) {
		return context.Canceled
	}
	if isTimeout(err, reqCtx) {
		return &Error{Kind: ErrTimeout, Message: "TTS request timed out"}
	}
	return &Error{Kind: ErrUpstream, Message: "TTS transport failed"}
}

func classifyWSWriteError(ctx, reqCtx context.Context, conn WSConn, writeErr error) error {
	if ctx.Err() == context.Canceled && errors.Is(writeErr, context.Canceled) {
		return context.Canceled
	}
	if isTimeout(writeErr, reqCtx) {
		return &Error{Kind: ErrTimeout, Message: "TTS request timed out"}
	}
	// If the server sent a structured error frame before closing the socket,
	// classify that error instead of reporting a generic transport failure.
	// Bound the probe so a wedged peer never stalls the full request timeout.
	readCtx, readCancel := context.WithTimeout(reqCtx, 250*time.Millisecond)
	defer readCancel()
	if raw, err := conn.ReadMessage(readCtx); err == nil {
		var msg ttdServerMessage
		if json.Unmarshal(raw, &msg) == nil && msg.Error != "" {
			return classifyWSError(msg.Error)
		}
	}
	return &Error{Kind: ErrUpstream, Message: "TTS transport failed"}
}

func classifyWSError(code string) *Error {
	switch strings.ToLower(strings.TrimSpace(code)) {
	case "quota_exceeded", "insufficient_credits":
		return &Error{Kind: ErrQuota, Message: "TTS quota exceeded"}
	case "rate_limit_exceeded", "concurrent_limit_exceeded", "too_many_concurrent_requests", "system_busy":
		return &Error{Kind: ErrRateLimited, Message: "TTS rate limited"}
	case "authentication_required", "invalid_api_key", "missing_permissions", "unauthorized", "unauthenticated", "invalid_authorization":
		return &Error{Kind: ErrAuth, Message: "TTS authentication failed"}
	case "text_too_long":
		return &Error{Kind: ErrBadRequest, Message: "TTS text is too long"}
	case "invalid_request", "validation_error", "bad_request", "invalid_voice", "invalid_model":
		return &Error{Kind: ErrBadRequest, Message: "TTS request rejected"}
	case "input_timeout_exceeded", "timeout":
		return &Error{Kind: ErrTimeout, Message: "TTS request timed out"}
	default:
		return &Error{Kind: ErrUpstream, Message: "TTS upstream error"}
	}
}

func contentTypeForOutputFormat(format string) string {
	f := strings.ToLower(strings.TrimSpace(format))
	switch {
	case strings.HasPrefix(f, "mp3_"):
		return "audio/mpeg"
	case strings.HasPrefix(f, "pcm_"):
		return "audio/pcm"
	case strings.HasPrefix(f, "ulaw_"):
		return "audio/basic"
	case strings.HasPrefix(f, "alaw_"):
		return "audio/alaw"
	case strings.HasPrefix(f, "opus_"):
		return "audio/ogg"
	case strings.HasPrefix(f, "wav_"):
		return "audio/wav"
	default:
		return "audio/mpeg"
	}
}
