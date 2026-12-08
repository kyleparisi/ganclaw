package store

import (
	"context"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestParentIgnored(t *testing.T) {
	ctx := context.Background()

	t.Run("Defaults to false and toggles cleanly", func(t *testing.T) {
		st := NewTestStore(t)

		ignored, err := st.ParentIgnored(ctx, "sales")
		require.NoError(t, err)
		assert.False(t, ignored)

		all, err := st.ParentIgnoredAgents(ctx)
		require.NoError(t, err)
		assert.Empty(t, all)

		require.NoError(t, st.SetParentIgnored(ctx, "sales", true))
		require.NoError(t, st.SetParentIgnored(ctx, "alerts", true))

		ignored, err = st.ParentIgnored(ctx, "sales")
		require.NoError(t, err)
		assert.True(t, ignored)

		all, err = st.ParentIgnoredAgents(ctx)
		require.NoError(t, err)
		assert.Equal(t, map[string]bool{"sales": true, "alerts": true}, all)

		require.NoError(t, st.SetParentIgnored(ctx, "sales", false))
		ignored, err = st.ParentIgnored(ctx, "sales")
		require.NoError(t, err)
		assert.False(t, ignored)

		all, err = st.ParentIgnoredAgents(ctx)
		require.NoError(t, err)
		assert.Equal(t, map[string]bool{"alerts": true}, all)
	})
}

func TestUnreadAppMessages(t *testing.T) {
	ctx := context.Background()

	t.Run("Returns only finalized incoming conversation messages past last_read_id, oldest first", func(t *testing.T) {
		st := NewTestStore(t)

		m1, err := st.AddAppMessage(ctx, AppMessage{Thread: "sales", Role: RoleAgent, Text: "first"})
		require.NoError(t, err)
		_, err = st.AddAppMessage(ctx, AppMessage{Thread: "sales", Role: RoleUser, Text: "user reply"})
		require.NoError(t, err)
		_, err = st.AddAppMessage(ctx, AppMessage{Thread: "sales", Role: RoleAgent, Text: "scheduled", Job: "nightly"})
		require.NoError(t, err)
		_, err = st.AddQuietAppNotice(ctx, "sales", "quiet notice")
		require.NoError(t, err)
		m2, err := st.AddAppMessage(ctx, AppMessage{Thread: "sales", Role: RoleAgent, Text: "second", Job: BackgroundJob})
		require.NoError(t, err)
		m3, err := st.AddAppMessage(ctx, AppMessage{Thread: "sales", Role: RoleAgent, Text: "third"})
		require.NoError(t, err)
		_, err = st.AddAppMessage(ctx, AppMessage{Thread: "sales", Role: RoleAgent, Text: "streaming", Status: StatusStreaming})
		require.NoError(t, err)

		msgs, err := st.UnreadAppMessages(ctx, "sales", 10)
		require.NoError(t, err)
		require.Len(t, msgs, 3)
		assert.Equal(t, []int64{m1.ID, m2.ID, m3.ID}, []int64{msgs[0].ID, msgs[1].ID, msgs[2].ID})

		// Limit returns the newest N messages, still ordered oldest first.
		limited, err := st.UnreadAppMessages(ctx, "sales", 2)
		require.NoError(t, err)
		require.Len(t, limited, 2)
		assert.Equal(t, []int64{m2.ID, m3.ID}, []int64{limited[0].ID, limited[1].ID})

		// Advancing read position excludes already-read messages.
		require.NoError(t, st.MarkAppRead(ctx, "sales", m2.ID))
		after, err := st.UnreadAppMessages(ctx, "sales", 10)
		require.NoError(t, err)
		require.Len(t, after, 1)
		assert.Equal(t, m3.ID, after[0].ID)
	})
}
