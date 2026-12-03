package store

import (
	"context"
	"database/sql"
	"path/filepath"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestAppReadStates(t *testing.T) {
	subject := (*Store).AppReadStates
	t.Run("Counts incoming finalized messages and preserves monotonic positions", func(t *testing.T) {
		s := NewTestStore(t)
		ctx := context.Background()
		first, err := s.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleAgent, Text: "Hello"})
		require.NoError(t, err)
		_, err = s.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleUser, Text: "Question"})
		require.NoError(t, err)
		second, err := s.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleSystem, Status: StatusError, Text: "Failed", Job: "daily"})
		require.NoError(t, err)
		_, err = s.AddAppMessage(ctx, AppMessage{Thread: "task:example", Role: RoleAgent, Text: "Hidden"})
		require.NoError(t, err)
		states, err := subject(s, ctx)
		require.NoError(t, err)
		assert.Equal(t, 1, states["support"].UnreadCount)
		assert.NotContains(t, states, "task:example")
		require.NoError(t, s.MarkAppRead(ctx, "support", second.ID))
		require.NoError(t, s.MarkAppRead(ctx, "support", first.ID))
		states, err = subject(s, ctx)
		require.NoError(t, err)
		assert.Equal(t, second.ID, states["support"].LastReadID)
		assert.Zero(t, states["support"].UnreadCount)
		assert.Error(t, s.MarkAppRead(ctx, "sales", first.ID))
		assert.Error(t, s.MarkAppRead(ctx, "support", second.ID+100))
	})
	t.Run("A streaming reply remains unread when it finishes", func(t *testing.T) {
		s := NewTestStore(t)
		ctx := context.Background()
		draft, err := s.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleAgent, Status: StatusStreaming})
		require.NoError(t, err)
		last, err := s.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleUser, Text: "Another question"})
		require.NoError(t, err)
		require.NoError(t, s.MarkAppRead(ctx, "support", last.ID))
		states, err := subject(s, ctx)
		require.NoError(t, err)
		assert.Less(t, states["support"].LastReadID, draft.ID)
		assert.Zero(t, states["support"].UnreadCount)
		draft.Status = StatusDone
		draft.Text = "Reply"
		_, err = s.UpdateAppMessage(ctx, draft)
		require.NoError(t, err)
		states, err = subject(s, ctx)
		require.NoError(t, err)
		assert.Equal(t, 1, states["support"].UnreadCount)
	})
	t.Run("Upgrading marks existing history read once", func(t *testing.T) {
		path := filepath.Join(t.TempDir(), "upgrade.db")
		s, err := Open(path)
		require.NoError(t, err)
		ctx := context.Background()
		_, err = s.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleAgent, Text: "Old report"})
		require.NoError(t, err)
		_, err = s.db.Exec(`DROP TABLE app_reads`) // a database from before read state
		require.NoError(t, err)
		require.NoError(t, s.Close())

		s, err = Open(path)
		require.NoError(t, err)
		defer s.Close()
		states, err := subject(s, ctx)
		require.NoError(t, err)
		assert.Zero(t, states["support"].UnreadCount, "old history isn't suddenly unread")
		_, err = s.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleAgent, Text: "New report"})
		require.NoError(t, err)
		_, err = s.AddAppMessage(ctx, AppMessage{Thread: "sales", Role: RoleAgent, Text: "First"})
		require.NoError(t, err)
		require.NoError(t, s.Close())
		s, err = Open(path) // later restarts don't mark anything read
		require.NoError(t, err)
		defer s.Close()
		states, err = subject(s, ctx)
		require.NoError(t, err)
		assert.Equal(t, 1, states["support"].UnreadCount)
		assert.Equal(t, 1, states["sales"].UnreadCount)
		one, err := s.AppReadState(ctx, "support")
		require.NoError(t, err)
		assert.Equal(t, states["support"], one)
	})
	t.Run("Read positions survive reopening the database", func(t *testing.T) {
		path := filepath.Join(t.TempDir(), "read.db")
		s, err := Open(path)
		require.NoError(t, err)
		ctx := context.Background()
		m, err := s.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleAgent, Text: "Report"})
		require.NoError(t, err)
		require.NoError(t, s.MarkAppRead(ctx, "support", m.ID))
		require.NoError(t, s.Close())
		s, err = Open(path)
		require.NoError(t, err)
		defer s.Close()
		states, err := subject(s, ctx)
		require.NoError(t, err)
		assert.Equal(t, m.ID, states["support"].LastReadID)
		assert.Zero(t, states["support"].UnreadCount)
	})
}

func TestScheduledJobSeparation(t *testing.T) {
	subject := (*Store).AppMessages
	t.Run("Existing receipts results and failures remain in Jobs without changing inbox", func(t *testing.T) {
		s := NewTestStore(t)
		ctx := context.Background()
		ordinary, err := s.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleAgent, Text: "Hello"})
		require.NoError(t, err)
		_, err = s.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleAgent, Job: "daily", Text: "Completed"})
		require.NoError(t, err)
		_, err = s.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleAgent, Job: "daily", Text: "Useful result", Status: StatusError})
		require.NoError(t, err)
		_, err = s.AddAppMessage(ctx, AppMessage{Thread: "sales", Role: RoleAgent, Job: "daily", Text: "Completed"})
		require.NoError(t, err)
		msgs, err := subject(s, ctx, "support", 0, 1)
		require.NoError(t, err)
		require.Len(t, msgs, 1)
		assert.Equal(t, ordinary.ID, msgs[0].ID)
		last, err := s.LastAppMessages(ctx)
		require.NoError(t, err)
		assert.Equal(t, ordinary.ID, last["support"].ID)
		assert.NotContains(t, last, "sales")
		reads, err := s.AppReadStates(ctx)
		require.NoError(t, err)
		assert.Equal(t, 1, reads["support"].UnreadCount)
		assert.NotContains(t, reads, "sales")
		runs, err := s.AppJobRuns(ctx, "daily", 10)
		require.NoError(t, err)
		require.Len(t, runs, 3)
		assert.Equal(t, StatusError, runs[1].Status)
		background, err := s.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleAgent, Job: "background", Text: "Task result"})
		require.NoError(t, err)
		msgs, err = subject(s, ctx, "support", 0, 10)
		require.NoError(t, err)
		require.Len(t, msgs, 2)
		assert.Equal(t, background.ID, msgs[1].ID)
	})
}

func TestQuietAppNotices(t *testing.T) {
	subject := (*Store).AddQuietAppNotice

	t.Run("Appears in thread history without changing unread counts or inbox previews", func(t *testing.T) {
		s := NewTestStore(t)
		ctx := context.Background()
		supportMsg, err := s.AddAppMessage(ctx, AppMessage{
			Thread:  "support",
			Role:    RoleAgent,
			Text:    "Ship it?",
			Actions: []string{"Yes", "No"},
		})
		require.NoError(t, err)
		require.NoError(t, s.MarkAppRead(ctx, "support", supportMsg.ID))
		salesMsg, err := s.AddAppMessage(ctx, AppMessage{
			Thread: "sales",
			Role:   RoleAgent,
			Text:   "Follow-up ready",
		})
		require.NoError(t, err)

		supportNotice, err := subject(s, ctx, "support", "ganclaw restarted")
		require.NoError(t, err)
		salesNotice, err := subject(s, ctx, "sales", "ganclaw restarted")
		require.NoError(t, err)
		assert.Equal(t, RoleSystem, supportNotice.Role)
		assert.Equal(t, StatusDone, supportNotice.Status)
		assert.True(t, supportNotice.Quiet)

		msgs, err := s.AppMessages(ctx, "support", 0, 10)
		require.NoError(t, err)
		require.Len(t, msgs, 2)
		assert.Equal(t, supportNotice.ID, msgs[1].ID)
		assert.Equal(t, "ganclaw restarted", msgs[1].Text)

		last, err := s.LastAppMessages(ctx)
		require.NoError(t, err)
		assert.Equal(t, supportMsg.ID, last["support"].ID)
		assert.Equal(t, []string{"Yes", "No"}, last["support"].Actions)
		assert.Equal(t, salesMsg.ID, last["sales"].ID)

		reads, err := s.AppReadStates(ctx)
		require.NoError(t, err)
		assert.Equal(t, supportMsg.ID, reads["support"].LastReadID)
		assert.Zero(t, reads["support"].UnreadCount)
		assert.Zero(t, reads["sales"].LastReadID)
		assert.Equal(t, 1, reads["sales"].UnreadCount)

		require.NoError(t, s.MarkAppRead(ctx, "support", supportNotice.ID))
		require.NoError(t, s.MarkAppRead(ctx, "sales", salesNotice.ID))
		reads, err = s.AppReadStates(ctx)
		require.NoError(t, err)
		assert.Equal(t, supportNotice.ID, reads["support"].LastReadID)
		assert.Zero(t, reads["support"].UnreadCount)
		assert.Equal(t, salesNotice.ID, reads["sales"].LastReadID)
		assert.Zero(t, reads["sales"].UnreadCount)
	})

	t.Run("Consecutive identical notices refresh in place instead of stacking", func(t *testing.T) {
		s := NewTestStore(t)
		ctx := context.Background()
		_, err := s.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleAgent, Text: "Hello"})
		require.NoError(t, err)

		first, err := subject(s, ctx, "support", "ganclaw restarted")
		require.NoError(t, err)
		_, err = s.db.ExecContext(ctx, `UPDATE app_messages SET created_at = '2020-01-01T00:00:00.000Z', updated_at = '2020-01-01T00:00:00.000Z' WHERE id = ?`, first.ID)
		require.NoError(t, err)
		// Scheduled job records live outside conversation history and must not cause duplicate notices.
		_, err = s.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleAgent, Job: "daily", Text: "OK"})
		require.NoError(t, err)

		refreshed, err := subject(s, ctx, "support", "ganclaw restarted")
		require.NoError(t, err)
		assert.Equal(t, first.ID, refreshed.ID)
		assert.True(t, refreshed.Created.After(time.Date(2020, 1, 2, 0, 0, 0, 0, time.UTC)))
		assert.True(t, refreshed.Updated.After(time.Date(2020, 1, 2, 0, 0, 0, 0, time.UTC)))

		msgs, err := s.AppMessages(ctx, "support", 0, 10)
		require.NoError(t, err)
		require.Len(t, msgs, 2)

		_, err = s.AddAppMessage(ctx, AppMessage{Thread: "support", Role: RoleUser, Text: "Still there?"})
		require.NoError(t, err)
		second, err := subject(s, ctx, "support", "ganclaw restarted")
		require.NoError(t, err)
		assert.Greater(t, second.ID, first.ID)

		msgs, err = s.AppMessages(ctx, "support", 0, 10)
		require.NoError(t, err)
		require.Len(t, msgs, 4)
		assert.Equal(t, second.ID, msgs[3].ID)
	})

	t.Run("Upgrading a database without the quiet column adds it with default false", func(t *testing.T) {
		path := filepath.Join(t.TempDir(), "legacy.db")
		rawDB, err := sql.Open("sqlite", "file:"+path)
		require.NoError(t, err)
		_, err = rawDB.Exec(`CREATE TABLE app_messages (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			thread TEXT NOT NULL,
			role TEXT NOT NULL,
			text TEXT NOT NULL DEFAULT '',
			files TEXT NOT NULL DEFAULT '[]',
			actions TEXT NOT NULL DEFAULT '[]',
			answer TEXT NOT NULL DEFAULT '',
			status TEXT NOT NULL DEFAULT 'done',
			job TEXT NOT NULL DEFAULT '',
			reply_to INTEGER,
			provider TEXT NOT NULL DEFAULT '',
			created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
			updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
		);
		INSERT INTO app_messages (thread, role, text) VALUES ('support', 'agent', 'Before upgrade');`)
		require.NoError(t, err)
		require.NoError(t, rawDB.Close())

		s, err := Open(path)
		require.NoError(t, err)
		defer s.Close()

		ctx := context.Background()
		msgs, err := s.AppMessages(ctx, "support", 0, 10)
		require.NoError(t, err)
		require.Len(t, msgs, 1)
		assert.Equal(t, "Before upgrade", msgs[0].Text)
		assert.False(t, msgs[0].Quiet)

		notice, err := subject(s, ctx, "support", "ganclaw restarted")
		require.NoError(t, err)
		assert.True(t, notice.Quiet)

		last, err := s.LastAppMessages(ctx)
		require.NoError(t, err)
		assert.Equal(t, msgs[0].ID, last["support"].ID)
	})
}
