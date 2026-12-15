package openitems

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/kyleparisi/ganclaw/internal/store"
)

func TestRegisterWithHooks(t *testing.T) {
	subject := RegisterWithHooks

	t.Run("Invokes OnSave on create and update and OnDelete on delete", func(t *testing.T) {
		db := store.NewTestStore(t)
		var saved []store.OpenItem
		var deleted []string
		mux := http.NewServeMux()
		subject(mux, "/v1/open-items", db, Hooks{
			OnSave: func(_ context.Context, item store.OpenItem) {
				saved = append(saved, item)
			},
			OnDelete: func(_ context.Context, id string) {
				deleted = append(deleted, id)
			},
		})
		srv := httptest.NewServer(mux)
		t.Cleanup(srv.Close)

		body, err := json.Marshal(store.OpenItem{Title: "Check vendor reply", State: "waiting", WaitingOn: "vendor", Agent: "support", FollowUp: "2026-12-20"})
		require.NoError(t, err)
		resp, err := http.Post(srv.URL+"/v1/open-items", "application/json", bytes.NewReader(body))
		require.NoError(t, err)
		require.Equal(t, http.StatusOK, resp.StatusCode)
		var created store.OpenItem
		require.NoError(t, json.NewDecoder(resp.Body).Decode(&created))
		resp.Body.Close()
		require.Len(t, saved, 1)
		assert.Equal(t, created.ID, saved[0].ID)

		req, err := http.NewRequest(http.MethodDelete, srv.URL+"/v1/open-items/"+created.ID, nil)
		require.NoError(t, err)
		dresp, err := http.DefaultClient.Do(req)
		require.NoError(t, err)
		require.Equal(t, http.StatusOK, dresp.StatusCode)
		dresp.Body.Close()
		assert.Equal(t, []string{created.ID}, deleted)
	})

	t.Run("Hooks receive a detached context with deadline so client disconnect does not abort reminder sync", func(t *testing.T) {
		db := store.NewTestStore(t)
		parentCtx, cancel := context.WithCancel(context.Background())
		defer cancel()
		var hookCtxErr error
		var hasDeadline bool
		h := HandlerWithHooks(db, Hooks{
			OnSave: func(ctx context.Context, _ store.OpenItem) {
				cancel()
				hookCtxErr = ctx.Err()
				_, hasDeadline = ctx.Deadline()
			},
		})
		body, err := json.Marshal(store.OpenItem{Title: "Check reply", Agent: "support", FollowUp: "2026-12-20"})
		require.NoError(t, err)
		req := httptest.NewRequest(http.MethodPost, "/v1/open-items", bytes.NewReader(body)).WithContext(parentCtx)
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		require.Equal(t, http.StatusOK, rec.Code)
		assert.ErrorIs(t, parentCtx.Err(), context.Canceled)
		assert.NoError(t, hookCtxErr)
		assert.True(t, hasDeadline)
	})
}
