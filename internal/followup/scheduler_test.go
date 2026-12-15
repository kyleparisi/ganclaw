package followup

import (
	"context"
	"errors"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/kyleparisi/ganclaw/internal/store"
)

func TestParseDelay(t *testing.T) {
	subject := ParseDelay

	t.Run("Parses standard durations and day prefixes", func(t *testing.T) {
		d1, err := subject("30s")
		require.NoError(t, err)
		assert.Equal(t, 30*time.Second, d1)

		d2, err := subject("2m30s")
		require.NoError(t, err)
		assert.Equal(t, 150*time.Second, d2)

		d3, err := subject("2d")
		require.NoError(t, err)
		assert.Equal(t, 48*time.Hour, d3)

		d4, err := subject("1d12h")
		require.NoError(t, err)
		assert.Equal(t, 36*time.Hour, d4)

		d5, err := subject("0d45s")
		require.NoError(t, err)
		assert.Equal(t, 45*time.Second, d5)

		d6, err := subject("180d")
		require.NoError(t, err)
		assert.Equal(t, 180*24*time.Hour, d6)
	})

	t.Run("Rejects invalid or out-of-range delays", func(t *testing.T) {
		_, err := subject("10s")
		assert.ErrorIs(t, err, ErrInvalidDelay)

		_, err = subject("181d")
		assert.ErrorIs(t, err, ErrInvalidDelay)

		_, err = subject("999999999999d")
		assert.ErrorIs(t, err, ErrInvalidDelay)

		_, err = subject("-1m")
		assert.ErrorIs(t, err, ErrInvalidDelay)

		_, err = subject("0d")
		assert.ErrorIs(t, err, ErrInvalidDelay)

		_, err = subject("soon")
		assert.ErrorIs(t, err, ErrInvalidDelay)

		_, err = subject("")
		assert.ErrorIs(t, err, ErrInvalidDelay)
	})
}

func TestValidateDelaySeconds(t *testing.T) {
	subject := ValidateDelaySeconds

	t.Run("Accepts bounds and rejects underflow and huge overflow values", func(t *testing.T) {
		d, err := subject(30)
		require.NoError(t, err)
		assert.Equal(t, 30*time.Second, d)

		d, err = subject(MaxDelaySeconds)
		require.NoError(t, err)
		assert.Equal(t, MaxDelay, d)

		_, err = subject(29)
		assert.ErrorIs(t, err, ErrInvalidDelay)

		_, err = subject(MaxDelaySeconds + 1)
		assert.ErrorIs(t, err, ErrInvalidDelay)

		_, err = subject(1 << 50)
		assert.ErrorIs(t, err, ErrInvalidDelay)
	})
}

func TestBuildPrompt(t *testing.T) {
	subject := BuildPrompt

	t.Run("Uses neutral framing and includes NO_REPLY guidance when quiet is true", func(t *testing.T) {
		got := subject(store.Followup{ID: "f-1", Prompt: "Check CI run 99", Quiet: true})
		assert.Contains(t, got, "[Scheduled follow-up f-1]")
		assert.Contains(t, got, "Check CI run 99")
		assert.Contains(t, got, "NO_REPLY")
		assert.NotContains(t, got, "you scheduled earlier")
	})

	t.Run("Omits NO_REPLY hint when quiet is false", func(t *testing.T) {
		got := subject(store.Followup{ID: "f-2", Prompt: "Remind user", Quiet: false})
		assert.Contains(t, got, "[Scheduled follow-up f-2]")
		assert.Contains(t, got, "Remind user")
		assert.NotContains(t, got, "NO_REPLY")
	})
}

func TestScheduler(t *testing.T) {
	subject := New

	t.Run("Schedule validates target, persists due_at, and wakes the scheduler", func(t *testing.T) {
		db := store.NewTestStore(t)
		now := time.Date(2026, 11, 22, 12, 0, 0, 0, time.UTC)
		var validated bool

		s := subject(Config{
			Store: db,
			Now:   func() time.Time { return now },
			Validate: func(agent, to string) error {
				validated = true
				assert.Equal(t, "support", agent)
				assert.Equal(t, "app:support", to)
				return nil
			},
		})

		created, err := s.Schedule(context.Background(), store.Followup{
			Agent: "support", To: "app:support", Prompt: "Check CI", Quiet: true,
		}, 2*time.Minute)
		require.NoError(t, err)
		assert.True(t, validated)
		assert.Equal(t, now.Add(2*time.Minute), created.DueAt)

		// Validation error prevents persistence.
		sBad := subject(Config{
			Store: db,
			Validate: func(agent, to string) error {
				return errors.New("unknown agent")
			},
		})
		_, err = sBad.Schedule(context.Background(), store.Followup{
			Agent: "ghost", To: "app:ghost", Prompt: "Check CI", Quiet: true,
		}, time.Minute)
		require.ErrorContains(t, err, "unknown agent")
	})

	t.Run("Dispatches overdue follow-ups on startup and marks completed", func(t *testing.T) {
		db := store.NewTestStore(t)
		now := time.Date(2026, 11, 22, 12, 0, 0, 0, time.UTC)
		var mu sync.Mutex
		var ran []store.Followup

		f, err := db.CreateFollowup(context.Background(), store.Followup{
			Agent: "support", To: "app:support", Prompt: "Check CI", Quiet: true, DueAt: now.Add(-time.Minute),
		})
		require.NoError(t, err)

		s := subject(Config{
			Store:        db,
			PollInterval: time.Hour,
			Now:          func() time.Time { return now },
			RunTurn: func(ctx context.Context, got store.Followup) error {
				mu.Lock()
				ran = append(ran, got)
				mu.Unlock()
				return nil
			},
		})

		ctx, cancel := context.WithCancel(context.Background())
		done := make(chan struct{})
		go func() {
			s.Run(ctx)
			close(done)
		}()

		require.Eventually(t, func() bool {
			got, err := db.Followup(context.Background(), f.ID)
			return err == nil && got.State == store.FollowupCompleted
		}, 2*time.Second, 5*time.Millisecond)

		cancel()
		<-done

		mu.Lock()
		require.Len(t, ran, 1)
		assert.Equal(t, f.ID, ran[0].ID)
		mu.Unlock()
	})

	t.Run("Notifies recipient on unhandled failure but skips AlreadyNotified errors", func(t *testing.T) {
		db := store.NewTestStore(t)
		now := time.Date(2026, 11, 22, 12, 0, 0, 0, time.UTC)

		f1, err := db.CreateFollowup(context.Background(), store.Followup{
			Agent: "support", To: "app:support", Prompt: "Unhandled fail", Quiet: true, DueAt: now,
		})
		require.NoError(t, err)
		f2, err := db.CreateFollowup(context.Background(), store.Followup{
			Agent: "sales", To: "app:sales", Prompt: "Already notified", Quiet: true, DueAt: now,
		})
		require.NoError(t, err)

		var mu sync.Mutex
		var notices []string
		s := subject(Config{
			Store:        db,
			PollInterval: 50 * time.Millisecond,
			Now:          func() time.Time { return now },
			RunTurn: func(ctx context.Context, got store.Followup) error {
				if got.ID == f1.ID {
					return errors.New("busy queue")
				}
				return AlreadyNotified(errors.New("provider unavailable"))
			},
			Notify: func(ctx context.Context, got store.Followup, text string) error {
				mu.Lock()
				notices = append(notices, got.To+":"+text)
				mu.Unlock()
				return nil
			},
		})

		ctx, cancel := context.WithCancel(context.Background())
		done := make(chan struct{})
		go func() {
			s.Run(ctx)
			close(done)
		}()

		require.Eventually(t, func() bool {
			g1, err1 := db.Followup(context.Background(), f1.ID)
			g2, err2 := db.Followup(context.Background(), f2.ID)
			return err1 == nil && err2 == nil && g1.State == store.FollowupFailed && g2.State == store.FollowupFailed
		}, 2*time.Second, 5*time.Millisecond)

		cancel()
		<-done

		mu.Lock()
		require.Len(t, notices, 1)
		assert.Contains(t, notices[0], "app:support:")
		assert.Contains(t, notices[0], "busy queue")
		mu.Unlock()
	})

	t.Run("Interrupt notifies recipients of follow-ups left running before restart", func(t *testing.T) {
		db := store.NewTestStore(t)
		now := time.Date(2026, 11, 22, 12, 0, 0, 0, time.UTC)

		f, err := db.CreateFollowup(context.Background(), store.Followup{
			Agent: "support", To: "app:support", Prompt: "Check CI", Quiet: true, DueAt: now,
		})
		require.NoError(t, err)
		_, err = db.ClaimDueFollowups(context.Background(), now, 1)
		require.NoError(t, err)

		var notified []string
		s := subject(Config{
			Store: db,
			Notify: func(ctx context.Context, got store.Followup, text string) error {
				assert.Equal(t, f.ID, got.ID)
				notified = append(notified, text)
				return nil
			},
		})

		require.NoError(t, s.Interrupt(context.Background()))
		require.Len(t, notified, 1)
		assert.Contains(t, notified[0], "interrupted by a gateway restart")
	})

	t.Run("Backs off for PollInterval when Claim fails instead of hot-spinning", func(t *testing.T) {
		db := store.NewTestStore(t)
		now := time.Date(2026, 11, 22, 12, 0, 0, 0, time.UTC)
		// Past-due row exists so nextWait would return 0 if backoff were missing.
		_, err := db.CreateFollowup(context.Background(), store.Followup{
			Agent: "support", To: "app:support", Prompt: "Check CI", Quiet: true, DueAt: now.Add(-time.Minute),
		})
		require.NoError(t, err)

		var calls atomic.Int32
		firstCall := make(chan struct{})
		s := subject(Config{
			Store:        db,
			PollInterval: 500 * time.Millisecond,
			Now:          func() time.Time { return now },
			Claim: func(ctx context.Context, now time.Time, limit int) ([]store.Followup, error) {
				if calls.Add(1) == 1 {
					close(firstCall)
				}
				return nil, errors.New("temporary db error")
			},
		})

		ctx, cancel := context.WithCancel(context.Background())
		done := make(chan struct{})
		go func() {
			s.Run(ctx)
			close(done)
		}()

		<-firstCall
		time.Sleep(60 * time.Millisecond)
		cancel()
		<-done

		assert.Equal(t, int32(1), calls.Load(), "scheduler must wait PollInterval after a claim failure instead of spinning")
	})

	t.Run("Caps concurrent follow-up runs and cancels in-flight turns on shutdown", func(t *testing.T) {
		db := store.NewTestStore(t)
		now := time.Date(2026, 11, 22, 12, 0, 0, 0, time.UTC)

		f1, err := db.CreateFollowup(context.Background(), store.Followup{
			Agent: "support", To: "app:support", Prompt: "One", Quiet: true, DueAt: now,
		})
		require.NoError(t, err)
		f2, err := db.CreateFollowup(context.Background(), store.Followup{
			Agent: "sales", To: "app:sales", Prompt: "Two", Quiet: true, DueAt: now,
		})
		require.NoError(t, err)

		started := make(chan string, 2)
		var sawCancel atomic.Bool
		var maxActive atomic.Int32
		var active atomic.Int32

		s := subject(Config{
			Store:         db,
			MaxConcurrent: 1,
			PollInterval:  time.Hour,
			Now:           func() time.Time { return now },
			RunTurn: func(ctx context.Context, got store.Followup) error {
				cur := active.Add(1)
				if cur > maxActive.Load() {
					maxActive.Store(cur)
				}
				defer active.Add(-1)
				started <- got.ID
				<-ctx.Done()
				sawCancel.Store(true)
				return ctx.Err()
			},
		})

		ctx, cancel := context.WithCancel(context.Background())
		done := make(chan struct{})
		go func() {
			s.Run(ctx)
			close(done)
		}()

		firstID := <-started
		assert.Equal(t, int32(1), maxActive.Load(), "second due follow-up waits while MaxConcurrent=1 is full")
		cancel()
		<-done

		assert.True(t, sawCancel.Load())
		gotFirst, err := db.Followup(context.Background(), firstID)
		require.NoError(t, err)
		assert.Equal(t, store.FollowupFailed, gotFirst.State)
		assert.Contains(t, gotFirst.Error, "Gateway shut down")

		otherID := f2.ID
		if firstID == f2.ID {
			otherID = f1.ID
		}
		gotOther, err := db.Followup(context.Background(), otherID)
		require.NoError(t, err)
		assert.Equal(t, store.FollowupPending, gotOther.State, "unclaimed follow-up stays pending for next startup")
	})
}

func TestParseAt(t *testing.T) {
	subject := ParseAt
	ny, err := time.LoadLocation("America/New_York")
	require.NoError(t, err)
	now := time.Date(2026, 12, 15, 13, 0, 0, 0, time.UTC) // 08:00 EST

	t.Run("Parses RFC3339, local datetime, and date-only at 09:00 local", func(t *testing.T) {
		rfc, err := subject("2026-12-16T14:30:00Z", now, ny)
		require.NoError(t, err)
		assert.Equal(t, time.Date(2026, 12, 16, 14, 30, 0, 0, time.UTC), rfc)

		localDT, err := subject("2026-12-15 10:30", now, ny)
		require.NoError(t, err)
		assert.Equal(t, time.Date(2026, 12, 15, 15, 30, 0, 0, time.UTC), localDT)

		dateOnly, err := subject("2026-12-15", now, ny)
		require.NoError(t, err)
		assert.Equal(t, time.Date(2026, 12, 15, 14, 0, 0, 0, time.UTC), dateOnly, "date-only schedules at 09:00 local (14:00 UTC in EST)")

		farFuture, err := subject("2027-05-01", now, ny)
		require.NoError(t, err)
		assert.True(t, farFuture.After(now))
	})

	t.Run("Rejects malformed, past, too-soon, and beyond-180d times", func(t *testing.T) {
		_, err := subject("tomorrow", now, ny)
		assert.ErrorIs(t, err, ErrInvalidAt)

		_, err = subject("", now, ny)
		assert.ErrorIs(t, err, ErrInvalidAt)

		_, err = subject("2026-12-15 08:00:10", now, ny) // only 10s away
		assert.ErrorIs(t, err, ErrInvalidDelay)

		_, err = subject("2026-12-14", now, ny) // in the past
		assert.ErrorIs(t, err, ErrInvalidDelay)

		_, err = subject("2027-08-01", now, ny) // >180d
		assert.ErrorIs(t, err, ErrInvalidDelay)
	})
}

func TestSyncOpenItem(t *testing.T) {
	subject := (*Scheduler).SyncOpenItem
	ctx := context.Background()
	ny, err := time.LoadLocation("America/New_York")
	require.NoError(t, err)
	now := time.Date(2026, 12, 15, 13, 0, 0, 0, time.UTC) // 08:00 EST

	t.Run("Creates, deduplicates, updates, and cancels reminders automatically with open item lifecycle", func(t *testing.T) {
		db := store.NewTestStore(t)
		s := New(Config{
			Store:    db,
			Location: ny,
			Now:      func() time.Time { return now },
		})

		item := store.OpenItem{
			ID:        "item-1",
			Title:     "Check Stripe payout",
			State:     "waiting",
			WaitingOn: "Stripe support",
			Agent:     "support",
			FollowUp:  "2026-12-18",
		}
		require.NoError(t, subject(s, ctx, item, "app:support"))

		pending, err := db.PendingFollowupsForOpenItem(ctx, "item-1")
		require.NoError(t, err)
		require.Len(t, pending, 1)
		assert.Equal(t, "support", pending[0].Agent)
		assert.Equal(t, "app:support", pending[0].To)
		assert.True(t, pending[0].Quiet)
		assert.Equal(t, time.Date(2026, 12, 18, 14, 0, 0, 0, time.UTC), pending[0].DueAt)
		assert.Contains(t, pending[0].Prompt, "item-1")
		assert.Contains(t, pending[0].Prompt, "list_open_items")
		firstID := pending[0].ID

		// Re-syncing identical item or editing title/waiting_on keeps the same reminder (no churn).
		item.Title = "Check Stripe payout (updated)"
		item.WaitingOn = "Stripe billing"
		require.NoError(t, subject(s, ctx, item, "app:support"))
		pending, err = db.PendingFollowupsForOpenItem(ctx, "item-1")
		require.NoError(t, err)
		require.Len(t, pending, 1)
		assert.Equal(t, firstID, pending[0].ID)

		// Rescheduling date replaces the old follow-up atomically.
		item.FollowUp = "2026-12-22"
		require.NoError(t, subject(s, ctx, item, "app:support"))
		pending, err = db.PendingFollowupsForOpenItem(ctx, "item-1")
		require.NoError(t, err)
		require.Len(t, pending, 1)
		assert.NotEqual(t, firstID, pending[0].ID)
		assert.Equal(t, time.Date(2026, 12, 22, 14, 0, 0, 0, time.UTC), pending[0].DueAt)
		old, err := db.Followup(ctx, firstID)
		require.NoError(t, err)
		assert.Equal(t, store.FollowupCancelled, old.State)

		// Marking done cancels the pending reminder.
		item.State = "done"
		require.NoError(t, subject(s, ctx, item, "app:support"))
		pending, err = db.PendingFollowupsForOpenItem(ctx, "item-1")
		require.NoError(t, err)
		assert.Empty(t, pending)

		// Past follow_up date does not error and schedules nothing.
		pastItem := store.OpenItem{ID: "item-past", Title: "Overdue", State: "todo", Agent: "support", FollowUp: "2026-12-10"}
		require.NoError(t, subject(s, ctx, pastItem, "app:support"))
		pending, err = db.PendingFollowupsForOpenItem(ctx, "item-past")
		require.NoError(t, err)
		assert.Empty(t, pending)
	})

	t.Run("Preserves overdue reminders across restart and does not resurrect cancelled ones", func(t *testing.T) {
		db := store.NewTestStore(t)
		curNow := now // 08:00 EST on Dec 15
		s := New(Config{
			Store:    db,
			Location: ny,
			Now:      func() time.Time { return curNow },
		})

		overdueItem, err := db.SaveOpenItem(ctx, store.OpenItem{
			Title:    "Check morning report",
			State:    "todo",
			Agent:    "support",
			FollowUp: "2026-12-15",
		})
		require.NoError(t, err)
		require.NoError(t, subject(s, ctx, overdueItem, "app:support"))
		before, err := db.PendingFollowupsForOpenItem(ctx, overdueItem.ID)
		require.NoError(t, err)
		require.Len(t, before, 1)

		// Gateway restarts after 09:00 EST: SyncAllOpenItems must preserve the overdue pending reminder.
		curNow = time.Date(2026, 12, 15, 14, 15, 0, 0, time.UTC) // 09:15 EST
		require.NoError(t, s.SyncAllOpenItems(ctx, func(agent string) string { return "app:" + agent }))
		afterRestart, err := db.PendingFollowupsForOpenItem(ctx, overdueItem.ID)
		require.NoError(t, err)
		require.Len(t, afterRestart, 1)
		assert.Equal(t, before[0].ID, afterRestart[0].ID)

		// User cancels an automatic reminder: SyncAllOpenItems and title edits must not resurrect it.
		cancelItem, err := db.SaveOpenItem(ctx, store.OpenItem{
			Title:    "Review contract",
			State:    "todo",
			Agent:    "sales",
			FollowUp: "2026-12-20",
		})
		require.NoError(t, err)
		require.NoError(t, subject(s, ctx, cancelItem, "app:sales"))
		pending, err := db.PendingFollowupsForOpenItem(ctx, cancelItem.ID)
		require.NoError(t, err)
		require.Len(t, pending, 1)

		_, err = db.CancelFollowup(ctx, pending[0].ID)
		require.NoError(t, err)

		require.NoError(t, s.SyncAllOpenItems(ctx, func(agent string) string { return "app:" + agent }))
		pending, err = db.PendingFollowupsForOpenItem(ctx, cancelItem.ID)
		require.NoError(t, err)
		assert.Empty(t, pending, "cancelled reminder must not be recreated for the same date")

		// Moving follow_up to a new future date schedules a fresh reminder.
		cancelItem.FollowUp = "2026-12-24"
		require.NoError(t, subject(s, ctx, cancelItem, "app:sales"))
		pending, err = db.PendingFollowupsForOpenItem(ctx, cancelItem.ID)
		require.NoError(t, err)
		require.Len(t, pending, 1)
		assert.Equal(t, time.Date(2026, 12, 24, 14, 0, 0, 0, time.UTC), pending[0].DueAt)
	})

	t.Run("Replaces reminder when agent or target changes, date moves back, or done item is reopened", func(t *testing.T) {
		db := store.NewTestStore(t)
		s := New(Config{
			Store:    db,
			Location: ny,
			Now:      func() time.Time { return now },
		})

		item := store.OpenItem{
			ID:       "item-reassign",
			Title:    "Confirm contract terms",
			State:    "todo",
			Agent:    "support",
			FollowUp: "2026-12-20",
		}
		require.NoError(t, subject(s, ctx, item, "app:support"))
		pending, err := db.PendingFollowupsForOpenItem(ctx, item.ID)
		require.NoError(t, err)
		require.Len(t, pending, 1)
		firstID := pending[0].ID

		// Changing agent/target without changing follow_up replaces the reminder instead of dropping it.
		item.Agent = "sales"
		require.NoError(t, subject(s, ctx, item, "app:sales"))
		pending, err = db.PendingFollowupsForOpenItem(ctx, item.ID)
		require.NoError(t, err)
		require.Len(t, pending, 1)
		assert.NotEqual(t, firstID, pending[0].ID)
		assert.Equal(t, "sales", pending[0].Agent)
		assert.Equal(t, "app:sales", pending[0].To)
		assert.Equal(t, time.Date(2026, 12, 20, 14, 0, 0, 0, time.UTC), pending[0].DueAt)

		// Moving follow_up from Dec 20 -> Dec 22 -> back to Dec 20 recreates the Dec 20 reminder.
		item.FollowUp = "2026-12-22"
		require.NoError(t, subject(s, ctx, item, "app:sales"))
		item.FollowUp = "2026-12-20"
		require.NoError(t, subject(s, ctx, item, "app:sales"))
		pending, err = db.PendingFollowupsForOpenItem(ctx, item.ID)
		require.NoError(t, err)
		require.Len(t, pending, 1)
		assert.Equal(t, time.Date(2026, 12, 20, 14, 0, 0, 0, time.UTC), pending[0].DueAt)

		// Marking done cancels the reminder; reopening as todo on the same future date recreates it.
		item.State = "done"
		require.NoError(t, subject(s, ctx, item, "app:sales"))
		pending, err = db.PendingFollowupsForOpenItem(ctx, item.ID)
		require.NoError(t, err)
		assert.Empty(t, pending)

		item.State = "todo"
		require.NoError(t, subject(s, ctx, item, "app:sales"))
		pending, err = db.PendingFollowupsForOpenItem(ctx, item.ID)
		require.NoError(t, err)
		require.Len(t, pending, 1)
		assert.Equal(t, time.Date(2026, 12, 20, 14, 0, 0, 0, time.UTC), pending[0].DueAt)
	})

	t.Run("Open item reminders do not exhaust manual follow-up caps and concurrent syncs stay deduplicated", func(t *testing.T) {
		db := store.NewTestStore(t)
		s := New(Config{
			Store:    db,
			Location: ny,
			Now:      func() time.Time { return now },
		})

		// Fill manual follow-up budget to the cap; open-item sync still succeeds.
		for range store.MaxPendingFollowupsPerAgent {
			_, err := s.Schedule(ctx, store.Followup{Agent: "support", To: "app:support", Prompt: "manual", Quiet: true}, time.Hour)
			require.NoError(t, err)
		}
		item := store.OpenItem{ID: "item-cap", Title: "Verify billing", State: "todo", Agent: "support", FollowUp: "2026-12-21"}
		var wg sync.WaitGroup
		for range 8 {
			wg.Add(1)
			go func() {
				defer wg.Done()
				assert.NoError(t, subject(s, ctx, item, "app:support"))
			}()
		}
		wg.Wait()

		pending, err := db.PendingFollowupsForOpenItem(ctx, item.ID)
		require.NoError(t, err)
		assert.Len(t, pending, 1)
	})

	t.Run("SyncAllOpenItems backfills active future items idempotently on startup", func(t *testing.T) {
		db := store.NewTestStore(t)
		saved, err := db.SaveOpenItem(ctx, store.OpenItem{
			Title:    "Review trial cohort",
			State:    "todo",
			Agent:    "sales",
			FollowUp: "2026-12-20",
		})
		require.NoError(t, err)

		s := New(Config{
			Store:    db,
			Location: ny,
			Now:      func() time.Time { return now },
		})
		targetFor := func(agent string) string { return "app:" + agent }

		require.NoError(t, s.SyncAllOpenItems(ctx, targetFor))
		require.NoError(t, s.SyncAllOpenItems(ctx, targetFor))

		pending, err := db.PendingFollowupsForOpenItem(ctx, saved.ID)
		require.NoError(t, err)
		require.Len(t, pending, 1)
		assert.Equal(t, "app:sales", pending[0].To)
	})
}
