package store

import (
	"context"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestAppInbox(t *testing.T) {
	subject := (*Store).AddAppInboxMessage
	t.Run("Messages remain pending until handed to a turn", func(t *testing.T) {
		ctx := context.Background()
		db := NewTestStore(t)
		first, err := subject(db, ctx, AppMessage{Thread: "support", Role: RoleUser, Text: "first"}, "first prompt", []string{"file-1"}, true)
		require.NoError(t, err)
		second, err := subject(db, ctx, AppMessage{Thread: "support", Role: RoleUser, Text: "second"}, "second prompt", nil, false)
		require.NoError(t, err)
		pending, err := db.AppInbox(ctx)
		require.NoError(t, err)
		require.Len(t, pending, 2)
		assert.Equal(t, first.ID, pending[0].ID)
		assert.Equal(t, []string{"file-1"}, pending[0].FileIDs)
		assert.True(t, pending[0].DriveMode)
		assert.Equal(t, second.ID, pending[1].ID)
		assert.False(t, pending[1].DriveMode)
		require.NoError(t, db.RemoveAppInboxBatch(ctx, []int64{first.ID, second.ID}))
		pending, err = db.AppInbox(ctx)
		require.NoError(t, err)
		assert.Empty(t, pending)
		saved, err := db.AppMessage(ctx, first.ID)
		require.NoError(t, err)
		assert.Equal(t, "first", saved.Text)
	})

	t.Run("Legacy app_inbox table migrates to add drive_mode column", func(t *testing.T) {
		ctx := context.Background()
		path := filepath.Join(t.TempDir(), "legacy.db")
		db, err := Open(path)
		require.NoError(t, err)
		_, err = db.db.Exec(`DROP TABLE app_inbox;
			CREATE TABLE app_inbox (
				message_id INTEGER PRIMARY KEY,
				thread TEXT NOT NULL,
				prompt TEXT NOT NULL,
				file_ids TEXT NOT NULL
			);
			INSERT INTO app_inbox (message_id, thread, prompt, file_ids) VALUES (1, 'support', 'old prompt', '[]');`)
		require.NoError(t, err)
		require.NoError(t, db.Close())

		reopened, err := Open(path)
		require.NoError(t, err)
		defer reopened.Close()

		pending, err := reopened.AppInbox(ctx)
		require.NoError(t, err)
		require.Len(t, pending, 1)
		assert.Equal(t, int64(1), pending[0].ID)
		assert.Equal(t, "old prompt", pending[0].Prompt)
		assert.False(t, pending[0].DriveMode)
	})
}
