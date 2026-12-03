package tts

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func httpResponse(status int, contentType string, body []byte) *http.Response {
	h := http.Header{}
	if contentType != "" {
		h.Set("Content-Type", contentType)
	}
	return &http.Response{
		StatusCode: status,
		Header:     h,
		Body:       io.NopCloser(bytes.NewReader(body)),
	}
}

func TestNew(t *testing.T) {
	subject := New

	t.Run("Applies defaults for ElevenLabs", func(t *testing.T) {
		c, err := subject(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "  test-key  ",
			VoiceID:  "voice_123",
			Do:       func(*http.Request) (*http.Response, error) { return nil, nil },
		})

		require.NoError(t, err)
		assert.Equal(t, DefaultBaseURL, c.baseURL)
		assert.Equal(t, "test-key", c.apiKey)
		assert.Equal(t, "voice_123", c.voiceID)
		assert.Equal(t, DefaultModel, c.model)
		assert.Equal(t, DefaultOutputFormat, c.outputFormat)
		assert.Equal(t, DefaultTimeout, c.timeout)
		assert.Equal(t, DefaultMaxTextRunes, c.maxTextRunes)
	})

	t.Run("Rejects unsupported provider", func(t *testing.T) {
		_, err := subject(Config{Provider: "other", APIKey: "k", VoiceID: "v"})
		assert.ErrorContains(t, err, `unsupported provider "other"`)
	})

	t.Run("Rejects missing API key", func(t *testing.T) {
		_, err := subject(Config{Provider: ProviderElevenLabs, APIKey: "   ", VoiceID: "v"})
		assert.ErrorContains(t, err, "api key is required")
	})

	t.Run("Rejects invalid voice_id", func(t *testing.T) {
		_, err := subject(Config{Provider: ProviderElevenLabs, APIKey: "k", VoiceID: "../admin"})
		assert.ErrorContains(t, err, "voice_id")
	})

	t.Run("Rejects invalid output_format", func(t *testing.T) {
		_, err := subject(Config{Provider: ProviderElevenLabs, APIKey: "k", VoiceID: "v1", OutputFormat: "mp3&x=1"})
		assert.ErrorContains(t, err, "output_format")
	})

	t.Run("Rejects negative timeout", func(t *testing.T) {
		_, err := subject(Config{Provider: ProviderElevenLabs, APIKey: "k", VoiceID: "v1", Timeout: -time.Second})
		assert.ErrorContains(t, err, "timeout")
	})
}

func TestSynthesize(t *testing.T) {
	subject := (*Client).Synthesize

	t.Run("Sends ElevenLabs request and returns audio bytes", func(t *testing.T) {
		wantAudio := []byte("ID3fake-mp3-bytes")
		c, err := New(Config{
			Provider:     ProviderElevenLabs,
			APIKey:       "secret-api-key",
			VoiceID:      "voice_abc",
			Model:        "eleven_flash_v2_5",
			OutputFormat: "mp3_44100_128",
			BaseURL:      "https://tts.example.test/",
			Do: func(req *http.Request) (*http.Response, error) {
				assert.Equal(t, http.MethodPost, req.Method)
				assert.Equal(t, "https://tts.example.test/v1/text-to-speech/voice_abc?output_format=mp3_44100_128", req.URL.String())
				assert.Equal(t, "secret-api-key", req.Header.Get("xi-api-key"))
				assert.Equal(t, "application/json", req.Header.Get("Content-Type"))
				assert.Equal(t, "audio/mpeg", req.Header.Get("Accept"))

				var body elevenLabsRequest
				require.NoError(t, json.NewDecoder(req.Body).Decode(&body))
				assert.Equal(t, "All systems are green.", body.Text)
				assert.Equal(t, "eleven_flash_v2_5", body.ModelID)

				return httpResponse(http.StatusOK, "audio/mpeg; charset=binary", wantAudio), nil
			},
		})
		require.NoError(t, err)

		audio, err := subject(c, context.Background(), "  All systems are green.  ")
		require.NoError(t, err)
		assert.Equal(t, wantAudio, audio.Data)
		assert.Equal(t, "audio/mpeg", audio.ContentType)
	})

	t.Run("Rejects empty text without calling upstream", func(t *testing.T) {
		called := false
		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "k",
			VoiceID:  "v1",
			Do: func(*http.Request) (*http.Response, error) {
				called = true
				return nil, nil
			},
		})
		require.NoError(t, err)

		_, err = subject(c, context.Background(), "   \n\t ")
		require.Error(t, err)
		var ttsErr *Error
		require.ErrorAs(t, err, &ttsErr)
		assert.Equal(t, ErrBadRequest, ttsErr.Kind)
		assert.False(t, called)
	})

	t.Run("Rejects text exceeding max length", func(t *testing.T) {
		called := false
		c, err := New(Config{
			Provider:     ProviderElevenLabs,
			APIKey:       "k",
			VoiceID:      "v1",
			MaxTextRunes: 10,
			Do: func(*http.Request) (*http.Response, error) {
				called = true
				return nil, nil
			},
		})
		require.NoError(t, err)

		_, err = subject(c, context.Background(), strings.Repeat("a", 11))
		require.Error(t, err)
		var ttsErr *Error
		require.ErrorAs(t, err, &ttsErr)
		assert.Equal(t, ErrBadRequest, ttsErr.Kind)
		assert.False(t, called)
	})

	t.Run("Classifies ElevenLabs 401 quota_exceeded as ErrQuota without leaking body", func(t *testing.T) {
		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "sk-super-secret",
			VoiceID:  "v1",
			Do: func(*http.Request) (*http.Response, error) {
				body := []byte(`{"detail":{"status":"quota_exceeded","message":"sk-super-secret has 0 credits left"}}`)
				return httpResponse(http.StatusUnauthorized, "application/json", body), nil
			},
		})
		require.NoError(t, err)

		_, err = subject(c, context.Background(), "hello")
		require.Error(t, err)
		var ttsErr *Error
		require.ErrorAs(t, err, &ttsErr)
		assert.Equal(t, ErrQuota, ttsErr.Kind)
		assert.Equal(t, http.StatusUnauthorized, ttsErr.StatusCode)
		assert.NotContains(t, ttsErr.Error(), "sk-super-secret")
	})

	t.Run("Classifies 401 invalid_api_key as ErrAuth", func(t *testing.T) {
		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "bad-key",
			VoiceID:  "v1",
			Do: func(*http.Request) (*http.Response, error) {
				body := []byte(`{"detail":{"status":"invalid_api_key","message":"Invalid API key"}}`)
				return httpResponse(http.StatusUnauthorized, "application/json", body), nil
			},
		})
		require.NoError(t, err)

		_, err = subject(c, context.Background(), "hello")
		require.Error(t, err)
		var ttsErr *Error
		require.ErrorAs(t, err, &ttsErr)
		assert.Equal(t, ErrAuth, ttsErr.Kind)
		assert.NotContains(t, ttsErr.Error(), "bad-key")
	})

	t.Run("Classifies 429 rate_limit_exceeded as ErrRateLimited", func(t *testing.T) {
		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "k",
			VoiceID:  "v1",
			Do: func(*http.Request) (*http.Response, error) {
				body := []byte(`{"detail":{"status":"concurrent_limit_exceeded","message":"Too many requests"}}`)
				return httpResponse(http.StatusTooManyRequests, "application/json", body), nil
			},
		})
		require.NoError(t, err)

		_, err = subject(c, context.Background(), "hello")
		require.Error(t, err)
		var ttsErr *Error
		require.ErrorAs(t, err, &ttsErr)
		assert.Equal(t, ErrRateLimited, ttsErr.Kind)
	})

	t.Run("Classifies 500 server failure as ErrUpstream", func(t *testing.T) {
		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "k",
			VoiceID:  "v1",
			Do: func(*http.Request) (*http.Response, error) {
				return httpResponse(http.StatusInternalServerError, "text/plain", []byte("internal trace")), nil
			},
		})
		require.NoError(t, err)

		_, err = subject(c, context.Background(), "hello")
		require.Error(t, err)
		var ttsErr *Error
		require.ErrorAs(t, err, &ttsErr)
		assert.Equal(t, ErrUpstream, ttsErr.Kind)
		assert.NotContains(t, ttsErr.Error(), "internal trace")
	})

	t.Run("Classifies deadline exceeded as ErrTimeout", func(t *testing.T) {
		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "k",
			VoiceID:  "v1",
			Timeout:  50 * time.Millisecond,
			Do: func(req *http.Request) (*http.Response, error) {
				<-req.Context().Done()
				return nil, req.Context().Err()
			},
		})
		require.NoError(t, err)

		_, err = subject(c, context.Background(), "hello")
		require.Error(t, err)
		var ttsErr *Error
		require.ErrorAs(t, err, &ttsErr)
		assert.Equal(t, ErrTimeout, ttsErr.Kind)
	})

	t.Run("Propagates caller cancellation", func(t *testing.T) {
		ctx, cancel := context.WithCancel(context.Background())
		cancel()
		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "k",
			VoiceID:  "v1",
			Do: func(req *http.Request) (*http.Response, error) {
				return nil, req.Context().Err()
			},
		})
		require.NoError(t, err)

		_, err = subject(c, ctx, "hello")
		assert.True(t, errors.Is(err, context.Canceled))
	})

	t.Run("Rejects empty audio response", func(t *testing.T) {
		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "k",
			VoiceID:  "v1",
			Do: func(*http.Request) (*http.Response, error) {
				return httpResponse(http.StatusOK, "audio/mpeg", nil), nil
			},
		})
		require.NoError(t, err)

		_, err = subject(c, context.Background(), "hello")
		require.Error(t, err)
		var ttsErr *Error
		require.ErrorAs(t, err, &ttsErr)
		assert.Equal(t, ErrUpstream, ttsErr.Kind)
	})

	t.Run("Handles non-object detail field cleanly", func(t *testing.T) {
		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "k",
			VoiceID:  "v1",
			Do: func(*http.Request) (*http.Response, error) {
				return httpResponse(http.StatusUnprocessableEntity, "application/json", []byte(`{"detail":[{"msg":"invalid"}]}`)), nil
			},
		})
		require.NoError(t, err)

		_, err = subject(c, context.Background(), "hello")
		require.Error(t, err)
		var ttsErr *Error
		require.ErrorAs(t, err, &ttsErr)
		assert.Equal(t, ErrUpstream, ttsErr.Kind)
	})
}

type zeroReader struct{}

func (zeroReader) Read(p []byte) (int, error) {
	clear(p)
	return len(p), nil
}

type oneReadEOFBody struct {
	data   []byte
	closed bool
}

func (b *oneReadEOFBody) Read(p []byte) (int, error) {
	n := copy(p, b.data)
	b.data = b.data[n:]
	return n, io.EOF
}

func (b *oneReadEOFBody) Close() error {
	b.closed = true
	return nil
}

func TestSynthesizeStream(t *testing.T) {
	subject := (*Client).SynthesizeStream

	t.Run("Streams chunks incrementally from the ElevenLabs stream endpoint", func(t *testing.T) {
		pr, pw := io.Pipe()
		var reqCtx context.Context
		c, err := New(Config{
			Provider:     ProviderElevenLabs,
			APIKey:       "secret-stream-key",
			VoiceID:      "voice_abc",
			Model:        "eleven_flash_v2_5",
			OutputFormat: "mp3_44100_128",
			BaseURL:      "https://tts.example.test",
			Do: func(req *http.Request) (*http.Response, error) {
				reqCtx = req.Context()
				assert.Equal(t, http.MethodPost, req.Method)
				assert.Equal(t, "https://tts.example.test/v1/text-to-speech/voice_abc/stream?output_format=mp3_44100_128", req.URL.String())
				assert.Equal(t, "secret-stream-key", req.Header.Get("xi-api-key"))
				assert.Equal(t, "application/json", req.Header.Get("Content-Type"))
				assert.Equal(t, "audio/mpeg", req.Header.Get("Accept"))

				var body elevenLabsRequest
				require.NoError(t, json.NewDecoder(req.Body).Decode(&body))
				assert.Equal(t, "Streamed audio.", body.Text)
				assert.Equal(t, "eleven_flash_v2_5", body.ModelID)

				h := http.Header{}
				h.Set("Content-Type", "audio/mpeg; charset=binary")
				return &http.Response{StatusCode: http.StatusOK, Header: h, Body: pr}, nil
			},
		})
		require.NoError(t, err)

		writeSecond := make(chan struct{})
		go func() {
			_, _ = pw.Write([]byte("chunk-1:"))
			<-writeSecond
			_, _ = pw.Write([]byte("chunk-2"))
			_ = pw.Close()
		}()

		stream, err := subject(c, context.Background(), "  Streamed audio.  ")
		require.NoError(t, err)
		assert.Equal(t, "audio/mpeg", stream.ContentType)

		// First chunk is readable before the second chunk is even written.
		buf := make([]byte, 32)
		n, err := stream.Body.Read(buf)
		require.NoError(t, err)
		assert.Equal(t, "chunk-1:", string(buf[:n]))

		close(writeSecond)
		rest, err := io.ReadAll(stream.Body)
		require.NoError(t, err)
		assert.Equal(t, "chunk-2", string(rest))

		require.NoError(t, stream.Body.Close())
		assert.ErrorIs(t, reqCtx.Err(), context.Canceled)
	})

	t.Run("Returns single-chunk audio cleanly when first read returns EOF", func(t *testing.T) {
		var reqCtx context.Context
		upstreamBody := &oneReadEOFBody{data: []byte("tiny-mp3")}
		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "k",
			VoiceID:  "v1",
			Do: func(req *http.Request) (*http.Response, error) {
				reqCtx = req.Context()
				h := http.Header{}
				h.Set("Content-Type", "audio/mpeg")
				return &http.Response{StatusCode: http.StatusOK, Header: h, Body: upstreamBody}, nil
			},
		})
		require.NoError(t, err)

		stream, err := subject(c, context.Background(), "hello")
		require.NoError(t, err)
		assert.True(t, upstreamBody.closed)
		assert.ErrorIs(t, reqCtx.Err(), context.Canceled)
		got, err := io.ReadAll(stream.Body)
		require.NoError(t, err)
		require.NoError(t, stream.Body.Close())
		assert.Equal(t, []byte("tiny-mp3"), got)
	})

	t.Run("Rejects empty stream before returning", func(t *testing.T) {
		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "k",
			VoiceID:  "v1",
			Do: func(*http.Request) (*http.Response, error) {
				return httpResponse(http.StatusOK, "audio/mpeg", nil), nil
			},
		})
		require.NoError(t, err)

		_, err = subject(c, context.Background(), "hello")
		require.Error(t, err)
		var ttsErr *Error
		require.ErrorAs(t, err, &ttsErr)
		assert.Equal(t, ErrUpstream, ttsErr.Kind)
	})

	t.Run("Enforces MaxAudioBytes cap during streaming", func(t *testing.T) {
		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "k",
			VoiceID:  "v1",
			Do: func(*http.Request) (*http.Response, error) {
				h := http.Header{}
				h.Set("Content-Type", "audio/mpeg")
				return &http.Response{
					StatusCode: http.StatusOK,
					Header:     h,
					Body:       io.NopCloser(io.LimitReader(zeroReader{}, MaxAudioBytes+1)),
				}, nil
			},
		})
		require.NoError(t, err)

		stream, err := subject(c, context.Background(), "hello")
		require.NoError(t, err)
		defer stream.Body.Close()

		_, err = io.Copy(io.Discard, stream.Body)
		require.Error(t, err)
		var ttsErr *Error
		require.ErrorAs(t, err, &ttsErr)
		assert.Equal(t, ErrUpstream, ttsErr.Kind)
		assert.Contains(t, ttsErr.Message, "too large")
	})

	t.Run("Classifies upstream errors before returning stream", func(t *testing.T) {
		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "k",
			VoiceID:  "v1",
			Do: func(*http.Request) (*http.Response, error) {
				return httpResponse(http.StatusUnauthorized, "application/json", []byte(`{"detail":{"status":"quota_exceeded"}}`)), nil
			},
		})
		require.NoError(t, err)

		_, err = subject(c, context.Background(), "hello")
		require.Error(t, err)
		var ttsErr *Error
		require.ErrorAs(t, err, &ttsErr)
		assert.Equal(t, ErrQuota, ttsErr.Kind)
	})
}
