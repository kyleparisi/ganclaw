package appchannel

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/kyleparisi/ganclaw/internal/provider"
	"github.com/kyleparisi/ganclaw/internal/tts"
)

func TestMeCapabilities(t *testing.T) {
	subject := newHarness

	t.Run("Reports tts false when TTS is not configured", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		h.pair()

		var resp struct {
			Device       map[string]any  `json:"device"`
			Capabilities AppCapabilities `json:"capabilities"`
		}
		require.Equal(t, http.StatusOK, h.do("GET", "/app/v1/me", nil, &resp))
		assert.NotEmpty(t, resp.Device["id"])
		assert.False(t, resp.Capabilities.TTS)
	})

	t.Run("Reports tts true when TTS is configured", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		h.ch.TTS = func(context.Context, string) (tts.Audio, error) {
			return tts.Audio{Data: []byte("mp3"), ContentType: "audio/mpeg"}, nil
		}
		h.pair()

		var resp struct {
			Capabilities AppCapabilities `json:"capabilities"`
		}
		require.Equal(t, http.StatusOK, h.do("GET", "/app/v1/me", nil, &resp))
		assert.True(t, resp.Capabilities.TTS)
	})

	t.Run("Reports tts true when TTSStream is configured", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		h.ch.TTSStream = func(context.Context, string) (tts.Stream, error) {
			return tts.Stream{Body: io.NopCloser(bytes.NewReader([]byte("mp3"))), ContentType: "audio/mpeg"}, nil
		}
		h.pair()

		var resp struct {
			Capabilities AppCapabilities `json:"capabilities"`
		}
		require.Equal(t, http.StatusOK, h.do("GET", "/app/v1/me", nil, &resp))
		assert.True(t, resp.Capabilities.TTS)
	})
}

func TestTTSEndpoint(t *testing.T) {
	subject := newHarness

	postRaw := func(t *testing.T, h *harness, body any) (*http.Response, []byte) {
		t.Helper()
		b, err := json.Marshal(body)
		require.NoError(t, err)
		req, err := http.NewRequest(http.MethodPost, h.srv.URL+"/app/v1/tts", bytes.NewReader(b))
		require.NoError(t, err)
		if h.token != "" {
			req.Header.Set("Authorization", "Bearer "+h.token)
		}
		req.Header.Set("Content-Type", "application/json")
		resp, err := http.DefaultClient.Do(req)
		require.NoError(t, err)
		data, err := io.ReadAll(resp.Body)
		resp.Body.Close()
		require.NoError(t, err)
		return resp, data
	}

	t.Run("Requires device authentication", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		h.ch.TTS = func(context.Context, string) (tts.Audio, error) {
			t.Fatal("TTS should not be called without auth")
			return tts.Audio{}, nil
		}

		resp, _ := postRaw(t, h, map[string]string{"text": "Hello"})
		assert.Equal(t, http.StatusUnauthorized, resp.StatusCode)
	})

	t.Run("Returns 501 tts_disabled when server TTS is not configured", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		h.pair()

		var errBody struct {
			Error struct {
				Code    string `json:"code"`
				Message string `json:"message"`
			} `json:"error"`
		}
		require.Equal(t, http.StatusNotImplemented, h.do("POST", "/app/v1/tts", map[string]string{"text": "Hello"}, &errBody))
		assert.Equal(t, "tts_disabled", errBody.Error.Code)
	})

	t.Run("Returns synthesized audio bytes with safe headers", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		wantBytes := []byte("ID3synthesized-audio")
		var gotText string
		h.ch.TTS = func(_ context.Context, text string) (tts.Audio, error) {
			gotText = text
			return tts.Audio{Data: wantBytes, ContentType: "audio/mpeg"}, nil
		}
		h.pair()

		resp, data := postRaw(t, h, map[string]string{"text": "  Deploy succeeded.  "})
		assert.Equal(t, http.StatusOK, resp.StatusCode)
		assert.Equal(t, "audio/mpeg", resp.Header.Get("Content-Type"))
		assert.Equal(t, "no-store", resp.Header.Get("Cache-Control"))
		assert.Equal(t, "nosniff", resp.Header.Get("X-Content-Type-Options"))
		assert.Equal(t, wantBytes, data)
		assert.Equal(t, "Deploy succeeded.", gotText)
	})

	t.Run("Rejects empty text and unknown JSON fields", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		h.ch.TTS = func(context.Context, string) (tts.Audio, error) {
			t.Fatal("TTS should not be called for invalid requests")
			return tts.Audio{}, nil
		}
		h.pair()

		assert.Equal(t, http.StatusBadRequest, h.do("POST", "/app/v1/tts", map[string]string{"text": "   "}, nil))
		assert.Equal(t, http.StatusBadRequest, h.do("POST", "/app/v1/tts", map[string]any{"text": "hi", "extra": 1}, nil))
	})

	t.Run("Maps quota errors to 429 tts_quota_exceeded", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		h.ch.TTS = func(context.Context, string) (tts.Audio, error) {
			return tts.Audio{}, &tts.Error{Kind: tts.ErrQuota, StatusCode: 401, Message: "TTS quota exceeded"}
		}
		h.pair()

		var errBody struct {
			Error struct {
				Code string `json:"code"`
			} `json:"error"`
		}
		require.Equal(t, http.StatusTooManyRequests, h.do("POST", "/app/v1/tts", map[string]string{"text": "Hello"}, &errBody))
		assert.Equal(t, "tts_quota_exceeded", errBody.Error.Code)
	})

	t.Run("Maps rate limit errors to 429 tts_rate_limited", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		h.ch.TTS = func(context.Context, string) (tts.Audio, error) {
			return tts.Audio{}, &tts.Error{Kind: tts.ErrRateLimited, StatusCode: 429, Message: "TTS rate limited"}
		}
		h.pair()

		var errBody struct {
			Error struct {
				Code string `json:"code"`
			} `json:"error"`
		}
		require.Equal(t, http.StatusTooManyRequests, h.do("POST", "/app/v1/tts", map[string]string{"text": "Hello"}, &errBody))
		assert.Equal(t, "tts_rate_limited", errBody.Error.Code)
	})

	t.Run("Maps timeout errors to 504 tts_timeout", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		h.ch.TTS = func(context.Context, string) (tts.Audio, error) {
			return tts.Audio{}, &tts.Error{Kind: tts.ErrTimeout, Message: "TTS request timed out"}
		}
		h.pair()

		var errBody struct {
			Error struct {
				Code string `json:"code"`
			} `json:"error"`
		}
		require.Equal(t, http.StatusGatewayTimeout, h.do("POST", "/app/v1/tts", map[string]string{"text": "Hello"}, &errBody))
		assert.Equal(t, "tts_timeout", errBody.Error.Code)
	})

	t.Run("Maps auth and opaque errors to 502 without leaking secrets", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		h.ch.TTS = func(context.Context, string) (tts.Audio, error) {
			return tts.Audio{}, errors.New("raw error containing sk_secret_key_value")
		}
		h.pair()

		resp, body := postRaw(t, h, map[string]string{"text": "Hello"})
		assert.Equal(t, http.StatusBadGateway, resp.StatusCode)
		assert.Contains(t, string(body), "tts_unavailable")
		assert.NotContains(t, string(body), "sk_secret_key_value")
	})

	t.Run("Maps bad request from TTS client to 400", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		h.ch.TTS = func(context.Context, string) (tts.Audio, error) {
			return tts.Audio{}, &tts.Error{Kind: tts.ErrBadRequest, Message: "text exceeds 1000 characters"}
		}
		h.pair()

		var errBody struct {
			Error struct {
				Code    string `json:"code"`
				Message string `json:"message"`
			} `json:"error"`
		}
		require.Equal(t, http.StatusBadRequest, h.do("POST", "/app/v1/tts", map[string]string{"text": "too long"}, &errBody))
		assert.Equal(t, "bad_request", errBody.Error.Code)
		assert.Equal(t, "text exceeds 1000 characters", errBody.Error.Message)
	})

	t.Run("Streams audio chunks incrementally when TTSStream is configured", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		pr, pw := io.Pipe()
		releaseSecond := make(chan struct{})
		var gotText string
		h.ch.TTSStream = func(_ context.Context, text string) (tts.Stream, error) {
			gotText = text
			go func() {
				_, _ = pw.Write([]byte("chunk-one:"))
				<-releaseSecond
				_, _ = pw.Write([]byte("chunk-two"))
				_ = pw.Close()
			}()
			return tts.Stream{Body: pr, ContentType: "audio/mpeg"}, nil
		}
		h.pair()

		reqBody, err := json.Marshal(map[string]string{"text": "  Build green.  "})
		require.NoError(t, err)
		req, err := http.NewRequest(http.MethodPost, h.srv.URL+"/app/v1/tts", bytes.NewReader(reqBody))
		require.NoError(t, err)
		req.Header.Set("Authorization", "Bearer "+h.token)
		req.Header.Set("Content-Type", "application/json")

		resp, err := http.DefaultClient.Do(req)
		require.NoError(t, err)
		defer resp.Body.Close()

		assert.Equal(t, http.StatusOK, resp.StatusCode)
		assert.Equal(t, "audio/mpeg", resp.Header.Get("Content-Type"))
		assert.Equal(t, "no-store", resp.Header.Get("Cache-Control"))
		assert.Equal(t, "nosniff", resp.Header.Get("X-Content-Type-Options"))
		assert.Empty(t, resp.Header.Get("Content-Length"))

		first := make([]byte, len("chunk-one:"))
		_, err = io.ReadFull(resp.Body, first)
		require.NoError(t, err)
		assert.Equal(t, "chunk-one:", string(first))

		close(releaseSecond)
		rest, err := io.ReadAll(resp.Body)
		require.NoError(t, err)
		assert.Equal(t, "chunk-two", string(rest))
		assert.Equal(t, "Build green.", gotText)
	})

	t.Run("Maps TTSStream errors before writing response headers", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		h.ch.TTSStream = func(context.Context, string) (tts.Stream, error) {
			return tts.Stream{}, &tts.Error{Kind: tts.ErrQuota, StatusCode: 401, Message: "TTS quota exceeded"}
		}
		h.pair()

		var errBody struct {
			Error struct {
				Code string `json:"code"`
			} `json:"error"`
		}
		require.Equal(t, http.StatusTooManyRequests, h.do("POST", "/app/v1/tts", map[string]string{"text": "Hello"}, &errBody))
		assert.Equal(t, "tts_quota_exceeded", errBody.Error.Code)
	})

	t.Run("Aborts HTTP stream when upstream fails mid-response", func(t *testing.T) {
		h := subject(t, func(provider.Request) string { return "ok" })
		pr, pw := io.Pipe()
		h.ch.TTSStream = func(context.Context, string) (tts.Stream, error) {
			go func() {
				_, _ = pw.Write([]byte("partial-mp3"))
				_ = pw.CloseWithError(errors.New("upstream dropped"))
			}()
			return tts.Stream{Body: pr, ContentType: "audio/mpeg"}, nil
		}
		h.pair()

		reqBody, err := json.Marshal(map[string]string{"text": "Hello"})
		require.NoError(t, err)
		req, err := http.NewRequest(http.MethodPost, h.srv.URL+"/app/v1/tts", bytes.NewReader(reqBody))
		require.NoError(t, err)
		req.Header.Set("Authorization", "Bearer "+h.token)
		req.Header.Set("Content-Type", "application/json")

		resp, err := http.DefaultClient.Do(req)
		require.NoError(t, err)
		defer resp.Body.Close()

		_, err = io.ReadAll(resp.Body)
		require.Error(t, err)
	})
}
