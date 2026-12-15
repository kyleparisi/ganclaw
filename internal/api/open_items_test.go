package api

import (
	"context"
	"testing"

	"github.com/kyleparisi/ganclaw/internal/openitems"
	"github.com/kyleparisi/ganclaw/internal/store"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestOpenItems(t *testing.T) {
	subject := serve
	t.Run("Agent socket creates updates and lists shared open items", func(t *testing.T) {
		client := subject(t, &Server{Store: store.NewTestStore(t)})
		ctx := context.Background()
		item, err := client.SaveOpenItem(ctx, store.OpenItem{Title: "Review draft", Agent: "support"})
		require.NoError(t, err)
		items, err := client.OpenItems(ctx, false)
		require.NoError(t, err)
		assert.Equal(t, []store.OpenItem{item}, items)
		item.State = "done"
		_, err = client.SaveOpenItem(ctx, item)
		require.NoError(t, err)
		items, err = client.OpenItems(ctx, false)
		require.NoError(t, err)
		assert.Empty(t, items)
		items, err = client.OpenItems(ctx, true)
		require.NoError(t, err)
		require.Len(t, items, 1)
	})

	t.Run("Invokes OpenItemHooks on create and update", func(t *testing.T) {
		var saved []store.OpenItem
		client := subject(t, &Server{
			Store: store.NewTestStore(t),
			OpenItemHooks: openitems.Hooks{
				OnSave: func(_ context.Context, item store.OpenItem) {
					saved = append(saved, item)
				},
			},
		})
		ctx := context.Background()
		item, err := client.SaveOpenItem(ctx, store.OpenItem{Title: "Check renewal", Agent: "sales", FollowUp: "2026-12-20"})
		require.NoError(t, err)
		require.Len(t, saved, 1)
		assert.Equal(t, item.ID, saved[0].ID)

		item.State = "done"
		_, err = client.SaveOpenItem(ctx, item)
		require.NoError(t, err)
		require.Len(t, saved, 2)
		assert.Equal(t, "done", saved[1].State)
	})
}
