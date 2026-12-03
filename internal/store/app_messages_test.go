package store

import (
	"context"
	"fmt"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestRecentAppMessages(t *testing.T) {
	subject := (*Store).RecentAppMessages
	ctx := context.Background()

	t.Run("Returns an empty slice when no messages exist", func(t *testing.T) {
		db := NewTestStore(t)

		msgs, err := subject(db, ctx, "", 1)

		require.NoError(t, err)
		assert.NotNil(t, msgs)
		assert.Empty(t, msgs)
	})

	t.Run("Returns the newest messages across threads or for one agent, oldest first", func(t *testing.T) {
		db := NewTestStore(t)
		m1, err := db.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleUser, Text: "first"})
		require.NoError(t, err)
		m2, err := db.AddAppMessage(ctx, AppMessage{Thread: "sales", Role: RoleAgent, Text: "second"})
		require.NoError(t, err)
		m3, err := db.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleAgent, Text: "third"})
		require.NoError(t, err)

		lastOne, err := subject(db, ctx, "", 1)
		require.NoError(t, err)
		require.Len(t, lastOne, 1)
		assert.Equal(t, m3.ID, lastOne[0].ID)

		lastTwoAll, err := subject(db, ctx, "", 2)
		require.NoError(t, err)
		require.Len(t, lastTwoAll, 2)
		assert.Equal(t, []int64{m2.ID, m3.ID}, []int64{lastTwoAll[0].ID, lastTwoAll[1].ID})

		supportTwo, err := subject(db, ctx, "support", 2)
		require.NoError(t, err)
		require.Len(t, supportTwo, 2)
		assert.Equal(t, []int64{m1.ID, m3.ID}, []int64{supportTwo[0].ID, supportTwo[1].ID})

		salesOnly, err := subject(db, ctx, "sales", 5)
		require.NoError(t, err)
		require.Len(t, salesOnly, 1)
		assert.Equal(t, m2.ID, salesOnly[0].ID)
	})

	t.Run("Excludes scheduled jobs, task mirrors, quiet notices, and streaming placeholders", func(t *testing.T) {
		db := NewTestStore(t)
		normal, err := db.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleUser, Text: "question"})
		require.NoError(t, err)
		bg, err := db.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleAgent, Text: "handoff reply", Job: BackgroundJob})
		require.NoError(t, err)
		errored, err := db.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleAgent, Text: "failed turn", Status: StatusError})
		require.NoError(t, err)
		_, err = db.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleAgent, Text: "daily report", Job: "daily-summary"})
		require.NoError(t, err)
		_, err = db.AddAppMessage(ctx, AppMessage{Thread: "task:abc", Role: RoleAgent, Text: "private task mirror"})
		require.NoError(t, err)
		_, err = db.AddQuietAppNotice(ctx, "support", "ganclaw restarted")
		require.NoError(t, err)
		_, err = db.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleAgent, Text: "", Status: StatusStreaming})
		require.NoError(t, err)

		got, err := subject(db, ctx, "", 10)
		require.NoError(t, err)
		require.Len(t, got, 3)
		assert.Equal(t, []int64{normal.ID, bg.ID, errored.ID}, []int64{got[0].ID, got[1].ID, got[2].ID})

		taskThread, err := subject(db, ctx, "task:abc", 10)
		require.NoError(t, err)
		assert.Empty(t, taskThread)
	})

	t.Run("Clamps non-positive limit to 1 and excessive limit to MaxRecentAppMessages", func(t *testing.T) {
		db := NewTestStore(t)
		for i := range MaxRecentAppMessages + 5 {
			_, err := db.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleUser, Text: fmt.Sprintf("msg %d", i)})
			require.NoError(t, err)
		}

		zero, err := subject(db, ctx, "support", 0)
		require.NoError(t, err)
		assert.Len(t, zero, 1)

		tooMany, err := subject(db, ctx, "support", MaxRecentAppMessages+10)
		require.NoError(t, err)
		assert.Len(t, tooMany, MaxRecentAppMessages)
		assert.Equal(t, fmt.Sprintf("msg %d", MaxRecentAppMessages+4), tooMany[len(tooMany)-1].Text)
	})
}
