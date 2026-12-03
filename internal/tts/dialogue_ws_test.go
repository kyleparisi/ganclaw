package tts

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

type fakeWSConn struct {
	writeJSON   func(ctx context.Context, v any) error
	readMessage func(ctx context.Context) ([]byte, error)
	closeFn     func() error
}

func (f *fakeWSConn) WriteJSON(ctx context.Context, v any) error {
	if f.writeJSON != nil {
		return f.writeJSON(ctx, v)
	}
	return nil
}

func (f *fakeWSConn) ReadMessage(ctx context.Context) ([]byte, error) {
	if f.readMessage != nil {
		return f.readMessage(ctx)
	}
	return nil, io.EOF
}

func (f *fakeWSConn) Close() error {
	if f.closeFn != nil {
		return f.closeFn()
	}
	return nil
}

func TestSynthesizeStreamDialogueWebSocket(t *testing.T) {
	subject := (*Client).SynthesizeStream

	t.Run("Streams base64 audio chunks incrementally for eleven_v4_turbo", func(t *testing.T) {
		var sent []map[string]any
		var dialCtx context.Context
		closed := false
		readSecond := make(chan struct{})
		readIdx := 0

		frames := [][]byte{
			[]byte(`{"is_final_audio_for_turn":false}`),
			[]byte(`{"audio":"` + base64.StdEncoding.EncodeToString([]byte("chunk-1:")) + `"}`),
			[]byte(`{"audio":"` + base64.StdEncoding.EncodeToString([]byte("chunk-2")) + `"}`),
			[]byte(`{"is_final_audio_for_turn":true}`),
			[]byte(`{"is_final":true}`),
		}

		c, err := New(Config{
			Provider:     ProviderElevenLabs,
			APIKey:       "secret-ws-key",
			VoiceID:      "voice_abc",
			Model:        "eleven_v4_turbo",
			OutputFormat: "mp3_44100_128",
			BaseURL:      "https://tts.example.test/",
			Do: func(*http.Request) (*http.Response, error) {
				t.Fatal("HTTP Do should not be called for eleven_v4_turbo")
				return nil, nil
			},
			Dial: func(ctx context.Context, rawURL string, header http.Header) (WSConn, *http.Response, error) {
				dialCtx = ctx
				assert.Equal(t, "wss://tts.example.test/v1/text-to-dialogue/stream-input?model_id=eleven_v4_turbo&output_format=mp3_44100_128", rawURL)
				assert.Equal(t, "secret-ws-key", header.Get("xi-api-key"))
				return &fakeWSConn{
					writeJSON: func(_ context.Context, v any) error {
						b, err := json.Marshal(v)
						require.NoError(t, err)
						var m map[string]any
						require.NoError(t, json.Unmarshal(b, &m))
						sent = append(sent, m)
						return nil
					},
					readMessage: func(_ context.Context) ([]byte, error) {
						if readIdx == 2 {
							<-readSecond
						}
						if readIdx >= len(frames) {
							return nil, websocket.CloseError{Code: websocket.StatusNormalClosure}
						}
						msg := frames[readIdx]
						readIdx++
						return msg, nil
					},
					closeFn: func() error {
						closed = true
						return nil
					},
				}, nil, nil
			},
		})
		require.NoError(t, err)

		stream, err := subject(c, context.Background(), "  Hello from v4 turbo.  ")
		require.NoError(t, err)
		assert.Equal(t, "audio/mpeg", stream.ContentType)

		// Verify exact 3-frame TTD handshake sequence.
		require.Len(t, sent, 3)
		assert.Equal(t, map[string]any{"voices": []any{"voice_abc"}}, sent[0])
		assert.Equal(t, map[string]any{
			"inputs": []any{
				map[string]any{
					"text":     "Hello from v4 turbo.",
					"voice_id": "voice_abc",
					"new_turn": false,
				},
			},
		}, sent[1])
		assert.Equal(t, map[string]any{"close_socket": true}, sent[2])

		// First chunk is readable before the second chunk is released.
		buf := make([]byte, 32)
		n, err := stream.Body.Read(buf)
		require.NoError(t, err)
		assert.Equal(t, "chunk-1:", string(buf[:n]))

		close(readSecond)
		rest, err := io.ReadAll(stream.Body)
		require.NoError(t, err)
		assert.Equal(t, "chunk-2", string(rest))

		require.NoError(t, stream.Body.Close())
		assert.True(t, closed)
		assert.ErrorIs(t, dialCtx.Err(), context.Canceled)
	})

	t.Run("Closes connection immediately when first frame includes audio and is_final", func(t *testing.T) {
		var dialCtx context.Context
		closed := false
		c, err := New(Config{
			Provider:     ProviderElevenLabs,
			APIKey:       "k",
			VoiceID:      "v1",
			Model:        "eleven_v3_conversational",
			OutputFormat: "opus_48000_64",
			Dial: func(ctx context.Context, rawURL string, _ http.Header) (WSConn, *http.Response, error) {
				dialCtx = ctx
				assert.Contains(t, rawURL, "model_id=eleven_v3_conversational")
				assert.Contains(t, rawURL, "output_format=opus_48000_64")
				return &fakeWSConn{
					readMessage: func(_ context.Context) ([]byte, error) {
						return []byte(`{"audio":"` + base64.StdEncoding.EncodeToString([]byte("single-chunk")) + `","is_final":true}`), nil
					},
					closeFn: func() error {
						closed = true
						return nil
					},
				}, nil, nil
			},
		})
		require.NoError(t, err)

		stream, err := subject(c, context.Background(), "Done.")
		require.NoError(t, err)
		assert.Equal(t, "audio/ogg", stream.ContentType)
		assert.True(t, closed)
		assert.ErrorIs(t, dialCtx.Err(), context.Canceled)

		got, err := io.ReadAll(stream.Body)
		require.NoError(t, err)
		require.NoError(t, stream.Body.Close())
		assert.Equal(t, []byte("single-chunk"), got)
	})

	t.Run("Classifies HTTP upgrade rejection without leaking upstream body", func(t *testing.T) {
		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "sk-ws-secret",
			VoiceID:  "v1",
			Model:    "eleven_v4_turbo",
			Dial: func(context.Context, string, http.Header) (WSConn, *http.Response, error) {
				resp := httpResponse(http.StatusUnauthorized, "application/json", []byte(`{"detail":{"status":"quota_exceeded","message":"sk-ws-secret exhausted"}}`))
				return nil, resp, errors.New("handshake failed")
			},
		})
		require.NoError(t, err)

		_, err = subject(c, context.Background(), "hello")
		require.Error(t, err)
		var ttsErr *Error
		require.ErrorAs(t, err, &ttsErr)
		assert.Equal(t, ErrQuota, ttsErr.Kind)
		assert.Equal(t, http.StatusUnauthorized, ttsErr.StatusCode)
		assert.NotContains(t, ttsErr.Error(), "sk-ws-secret")
	})

	t.Run("Classifies server JSON error frame before returning stream", func(t *testing.T) {
		closed := false
		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "sk-ws-secret",
			VoiceID:  "v1",
			Model:    "eleven_v4_turbo",
			Dial: func(context.Context, string, http.Header) (WSConn, *http.Response, error) {
				return &fakeWSConn{
					readMessage: func(context.Context) ([]byte, error) {
						return []byte(`{"error":"too_many_concurrent_requests","message":"sk-ws-secret pool full","code":1008}`), nil
					},
					closeFn: func() error {
						closed = true
						return nil
					},
				}, nil, nil
			},
		})
		require.NoError(t, err)

		_, err = subject(c, context.Background(), "hello")
		require.Error(t, err)
		assert.True(t, closed)
		var ttsErr *Error
		require.ErrorAs(t, err, &ttsErr)
		assert.Equal(t, ErrRateLimited, ttsErr.Kind)
		assert.NotContains(t, ttsErr.Error(), "sk-ws-secret")
	})

	t.Run("Classifies server JSON error frame when write fails after peer rejects setup", func(t *testing.T) {
		writeCount := 0
		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "bad-key",
			VoiceID:  "v1",
			Model:    "eleven_v4_turbo",
			Dial: func(context.Context, string, http.Header) (WSConn, *http.Response, error) {
				return &fakeWSConn{
					writeJSON: func(context.Context, any) error {
						writeCount++
						if writeCount == 2 {
							return errors.New("connection closed")
						}
						return nil
					},
					readMessage: func(context.Context) ([]byte, error) {
						return []byte(`{"error":"authentication_required","message":"bad-key rejected","code":1008}`), nil
					},
				}, nil, nil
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

	t.Run("Rejects empty audio stream when is_final arrives with no audio", func(t *testing.T) {
		closed := false
		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "k",
			VoiceID:  "v1",
			Model:    "eleven_v4",
			Dial: func(context.Context, string, http.Header) (WSConn, *http.Response, error) {
				return &fakeWSConn{
					readMessage: func(context.Context) ([]byte, error) {
						return []byte(`{"is_final":true}`), nil
					},
					closeFn: func() error {
						closed = true
						return nil
					},
				}, nil, nil
			},
		})
		require.NoError(t, err)

		_, err = subject(c, context.Background(), "hello")
		require.Error(t, err)
		assert.True(t, closed)
		var ttsErr *Error
		require.ErrorAs(t, err, &ttsErr)
		assert.Equal(t, ErrUpstream, ttsErr.Kind)
		assert.Contains(t, ttsErr.Message, "empty audio")
	})

	t.Run("Enforces MaxAudioBytes cap across WebSocket audio chunks", func(t *testing.T) {
		half := make([]byte, MaxAudioBytes/2+1)
		encoded := base64.StdEncoding.EncodeToString(half)
		frame := []byte(`{"audio":"` + encoded + `"}`)
		readIdx := 0

		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "k",
			VoiceID:  "v1",
			Model:    "eleven_v4_turbo",
			Dial: func(context.Context, string, http.Header) (WSConn, *http.Response, error) {
				return &fakeWSConn{
					readMessage: func(context.Context) ([]byte, error) {
						readIdx++
						if readIdx <= 2 {
							return frame, nil
						}
						return []byte(`{"is_final":true}`), nil
					},
				}, nil, nil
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

	t.Run("Classifies timeout and propagates caller cancellation", func(t *testing.T) {
		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "k",
			VoiceID:  "v1",
			Model:    "eleven_v4_turbo",
			Timeout:  40 * time.Millisecond,
			Dial: func(ctx context.Context, _ string, _ http.Header) (WSConn, *http.Response, error) {
				<-ctx.Done()
				return nil, nil, ctx.Err()
			},
		})
		require.NoError(t, err)

		_, err = subject(c, context.Background(), "hello")
		require.Error(t, err)
		var ttsErr *Error
		require.ErrorAs(t, err, &ttsErr)
		assert.Equal(t, ErrTimeout, ttsErr.Kind)

		canceledCtx, cancel := context.WithCancel(context.Background())
		cancel()
		_, err = subject(c, canceledCtx, "hello")
		assert.ErrorIs(t, err, context.Canceled)
	})

	t.Run("Validates text before dialing WebSocket", func(t *testing.T) {
		dialed := false
		c, err := New(Config{
			Provider:     ProviderElevenLabs,
			APIKey:       "k",
			VoiceID:      "v1",
			Model:        "eleven_v4_turbo",
			MaxTextRunes: 5,
			Dial: func(context.Context, string, http.Header) (WSConn, *http.Response, error) {
				dialed = true
				return nil, nil, nil
			},
		})
		require.NoError(t, err)

		_, err = subject(c, context.Background(), "   ")
		var ttsErr *Error
		require.ErrorAs(t, err, &ttsErr)
		assert.Equal(t, ErrBadRequest, ttsErr.Kind)

		_, err = subject(c, context.Background(), "123456")
		require.ErrorAs(t, err, &ttsErr)
		assert.Equal(t, ErrBadRequest, ttsErr.Kind)
		assert.False(t, dialed)
	})

	t.Run("Returns error when WebSocket closes normally after partial audio without is_final", func(t *testing.T) {
		readIdx := 0
		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "k",
			VoiceID:  "v1",
			Model:    "eleven_v4_turbo",
			Dial: func(context.Context, string, http.Header) (WSConn, *http.Response, error) {
				return &fakeWSConn{
					readMessage: func(context.Context) ([]byte, error) {
						readIdx++
						if readIdx == 1 {
							return []byte(`{"audio":"` + base64.StdEncoding.EncodeToString([]byte("partial-audio")) + `"}`), nil
						}
						return nil, websocket.CloseError{Code: websocket.StatusNormalClosure, Reason: "closed early"}
					},
				}, nil, nil
			},
		})
		require.NoError(t, err)

		stream, err := subject(c, context.Background(), "hello")
		require.NoError(t, err)
		defer stream.Body.Close()

		data, err := io.ReadAll(stream.Body)
		require.Error(t, err)
		assert.Equal(t, []byte("partial-audio"), data)
		var ttsErr *Error
		require.ErrorAs(t, err, &ttsErr)
		assert.Equal(t, ErrUpstream, ttsErr.Kind)
	})

	t.Run("Returns promptly on zero-length Read without waiting for next frame", func(t *testing.T) {
		readCalls := 0
		blockSecond := make(chan struct{})
		defer close(blockSecond)

		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "k",
			VoiceID:  "v1",
			Model:    "eleven_v4_turbo",
			Dial: func(context.Context, string, http.Header) (WSConn, *http.Response, error) {
				return &fakeWSConn{
					readMessage: func(context.Context) ([]byte, error) {
						readCalls++
						if readCalls == 1 {
							return []byte(`{"audio":"` + base64.StdEncoding.EncodeToString([]byte("first")) + `"}`), nil
						}
						<-blockSecond
						return []byte(`{"is_final":true}`), nil
					},
				}, nil, nil
			},
		})
		require.NoError(t, err)

		stream, err := subject(c, context.Background(), "hello")
		require.NoError(t, err)
		defer stream.Body.Close()

		// Drain buffered first chunk so s.buf is empty.
		buf := make([]byte, 16)
		n, err := stream.Body.Read(buf)
		require.NoError(t, err)
		assert.Equal(t, "first", string(buf[:n]))
		assert.Equal(t, 1, readCalls)

		// Zero-length Read must return immediately without calling ReadMessage.
		n, err = stream.Body.Read(nil)
		require.NoError(t, err)
		assert.Equal(t, 0, n)
		assert.Equal(t, 1, readCalls)
	})
}

func TestSynthesizeDialogueWebSocketLoopback(t *testing.T) {
	subject := (*Client).Synthesize

	t.Run("Dials real WebSocket server with default dialer and handles chunks larger than 32 KiB", func(t *testing.T) {
		largeChunk := []byte(strings.Repeat("A", 48*1024))
		tailChunk := []byte("tail-bytes")

		var (
			mu          sync.Mutex
			gotPath     string
			gotQuery    string
			gotAPIKey   string
			clientMsgs  []map[string]any
			serverError error
		)

		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			mu.Lock()
			gotPath = r.URL.Path
			gotQuery = r.URL.RawQuery
			gotAPIKey = r.Header.Get("xi-api-key")
			mu.Unlock()

			conn, err := websocket.Accept(w, r, nil)
			if err != nil {
				mu.Lock()
				serverError = err
				mu.Unlock()
				return
			}
			defer conn.CloseNow()

			for range 3 {
				_, data, err := conn.Read(r.Context())
				if err != nil {
					mu.Lock()
					serverError = err
					mu.Unlock()
					return
				}
				var m map[string]any
				if err := json.Unmarshal(data, &m); err != nil {
					mu.Lock()
					serverError = err
					mu.Unlock()
					return
				}
				mu.Lock()
				clientMsgs = append(clientMsgs, m)
				mu.Unlock()
			}

			for _, payload := range []any{
				map[string]any{"audio": base64.StdEncoding.EncodeToString(largeChunk)},
				map[string]any{"audio": base64.StdEncoding.EncodeToString(tailChunk)},
				map[string]any{"is_final": true},
			} {
				b, _ := json.Marshal(payload)
				if err := conn.Write(r.Context(), websocket.MessageText, b); err != nil {
					return
				}
			}
			_ = conn.Close(websocket.StatusNormalClosure, "done")
		}))
		defer srv.Close()

		c, err := New(Config{
			Provider:     ProviderElevenLabs,
			APIKey:       "loopback-secret-key",
			VoiceID:      "voice_loopback",
			Model:        "eleven_v4_turbo",
			OutputFormat: "mp3_44100_128",
			BaseURL:      srv.URL,
		})
		require.NoError(t, err)

		audio, err := subject(c, context.Background(), "Drive mode audio over WebSocket.")
		require.NoError(t, err)
		assert.Equal(t, "audio/mpeg", audio.ContentType)
		assert.Equal(t, append(largeChunk, tailChunk...), audio.Data)

		mu.Lock()
		defer mu.Unlock()
		require.NoError(t, serverError)
		assert.Equal(t, "/v1/text-to-dialogue/stream-input", gotPath)
		assert.Equal(t, "model_id=eleven_v4_turbo&output_format=mp3_44100_128", gotQuery)
		assert.Equal(t, "loopback-secret-key", gotAPIKey)
		require.Len(t, clientMsgs, 3)
		assert.Equal(t, map[string]any{"voices": []any{"voice_loopback"}}, clientMsgs[0])
		assert.Equal(t, map[string]any{"close_socket": true}, clientMsgs[2])
	})

	t.Run("Refuses HTTP redirects on WebSocket dial so API key is not forwarded", func(t *testing.T) {
		forwarded := false
		target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			forwarded = true
			w.WriteHeader(http.StatusOK)
		}))
		defer target.Close()

		redirectSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			http.Redirect(w, r, target.URL, http.StatusFound)
		}))
		defer redirectSrv.Close()

		c, err := New(Config{
			Provider: ProviderElevenLabs,
			APIKey:   "do-not-forward-key",
			VoiceID:  "v1",
			Model:    "eleven_v4_turbo",
			BaseURL:  redirectSrv.URL,
		})
		require.NoError(t, err)

		_, err = subject(c, context.Background(), "hello")
		require.Error(t, err)
		assert.False(t, forwarded)
		var ttsErr *Error
		require.ErrorAs(t, err, &ttsErr)
		assert.Equal(t, ErrUpstream, ttsErr.Kind)
		assert.Equal(t, http.StatusFound, ttsErr.StatusCode)
	})
}
