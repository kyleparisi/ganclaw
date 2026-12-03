package api

import (
	"context"
	"net/http"
	"strings"
	"testing"
	"unicode/utf8"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/kyleparisi/ganclaw/internal/store"
)

func TestMessagesAPI(t *testing.T) {
	subject := serve
	ctx := context.Background()

	t.Run("Reads the last message by default, supports limit and agent filter over the socket", func(t *testing.T) {
		db := store.NewTestStore(t)
		m1, err := db.AddAppMessage(ctx, store.AppMessage{Thread: "support", Role: store.RoleUser, Text: "first"})
		require.NoError(t, err)
		m2, err := db.AddAppMessage(ctx, store.AppMessage{Thread: "sales", Role: store.RoleAgent, Text: "second"})
		require.NoError(t, err)
		m3, err := db.AddAppMessage(ctx, store.AppMessage{Thread: "support", Role: store.RoleAgent, Text: "third"})
		require.NoError(t, err)

		client := subject(t, &Server{Store: db})

		def, err := client.Messages(ctx, "", 0)
		require.NoError(t, err)
		require.Len(t, def.Messages, 1)
		assert.Equal(t, m3.ID, def.Messages[0].ID)

		two, err := client.Messages(ctx, "", 2)
		require.NoError(t, err)
		require.Len(t, two.Messages, 2)
		assert.Equal(t, []int64{m2.ID, m3.ID}, []int64{two.Messages[0].ID, two.Messages[1].ID})

		support, err := client.Messages(ctx, "support", 5)
		require.NoError(t, err)
		require.Len(t, support.Messages, 2)
		assert.Equal(t, []int64{m1.ID, m3.ID}, []int64{support.Messages[0].ID, support.Messages[1].ID})
		assert.False(t, support.Truncated)

		whitespaceAgent, err := client.Messages(ctx, "   ", 2)
		require.NoError(t, err)
		require.Len(t, whitespaceAgent.Messages, 2)
		assert.Equal(t, []int64{m2.ID, m3.ID}, []int64{whitespaceAgent.Messages[0].ID, whitespaceAgent.Messages[1].ID})
	})

	t.Run("Rejects invalid limits and non-bare agent names with bad_request", func(t *testing.T) {
		db := store.NewTestStore(t)
		client := subject(t, &Server{Store: db})

		var apiErr *Error
		_, err := client.Messages(ctx, "", -1)
		require.ErrorAs(t, err, &apiErr)
		assert.Equal(t, CodeBadRequest, apiErr.Code)

		_, err = client.Messages(ctx, "", store.MaxRecentAppMessages+1)
		require.ErrorAs(t, err, &apiErr)
		assert.Equal(t, CodeBadRequest, apiErr.Code)

		_, err = client.Messages(ctx, "task:123", 1)
		require.ErrorAs(t, err, &apiErr)
		assert.Equal(t, CodeBadRequest, apiErr.Code)

		_, err = client.Messages(ctx, "app:support", 1)
		require.ErrorAs(t, err, &apiErr)
		assert.Equal(t, CodeBadRequest, apiErr.Code)

		// Also verify raw limit=0 and non-integer limit query params directly.
		var rawResp MessagesResponse
		err = client.do(ctx, http.MethodGet, "/v1/messages?limit=0", nil, &rawResp)
		require.ErrorAs(t, err, &apiErr)
		assert.Equal(t, CodeBadRequest, apiErr.Code)

		err = client.do(ctx, http.MethodGet, "/v1/messages?limit=abc", nil, &rawResp)
		require.ErrorAs(t, err, &apiErr)
		assert.Equal(t, CodeBadRequest, apiErr.Code)
	})

	t.Run("Truncates oversized message text cleanly on UTF-8 boundaries", func(t *testing.T) {
		db := store.NewTestStore(t)
		// Repeat a 3-byte rune so the byte cutoff lands inside a multi-byte character.
		big := strings.Repeat("€", (maxMessageTextBytes/3)+50)
		_, err := db.AddAppMessage(ctx, store.AppMessage{Thread: "support", Role: store.RoleAgent, Text: big})
		require.NoError(t, err)

		client := subject(t, &Server{Store: db})

		got, err := client.Messages(ctx, "support", 1)
		require.NoError(t, err)
		require.Len(t, got.Messages, 1)
		assert.True(t, got.Truncated)
		assert.True(t, utf8.ValidString(got.Messages[0].Text))
		assert.True(t, strings.HasSuffix(got.Messages[0].Text, "\n… [truncated]"))
		assert.Less(t, len(got.Messages[0].Text), len(big))
	})

	t.Run("Drops oldest messages when total text exceeds response budget", func(t *testing.T) {
		db := store.NewTestStore(t)
		chunk := strings.Repeat("a", maxMessageTextBytes)
		var ids []int64
		for range 12 {
			m, err := db.AddAppMessage(ctx, store.AppMessage{Thread: "support", Role: store.RoleAgent, Text: chunk})
			require.NoError(t, err)
			ids = append(ids, m.ID)
		}

		client := subject(t, &Server{Store: db})

		got, err := client.Messages(ctx, "support", 12)
		require.NoError(t, err)
		assert.True(t, got.Truncated)
		require.NotEmpty(t, got.Messages)
		assert.Less(t, len(got.Messages), 12)
		assert.Equal(t, ids[len(ids)-1], got.Messages[len(got.Messages)-1].ID, "newest message is preserved")
	})

	t.Run("Unavailable store returns unavailable error", func(t *testing.T) {
		client := subject(t, &Server{})

		_, err := client.Messages(ctx, "", 1)
		var apiErr *Error
		require.ErrorAs(t, err, &apiErr)
		assert.Equal(t, CodeUnavailable, apiErr.Code)
	})
}
