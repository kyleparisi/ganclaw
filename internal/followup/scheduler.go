// Package followup runs persisted one-shot delayed checkbacks so agents can
// wake up after external work (such as CI runs or builds) finishes.
package followup

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/kyleparisi/ganclaw/internal/logx"
	"github.com/kyleparisi/ganclaw/internal/store"
)

const (
	// MinDelay prevents tight busy-polling loops.
	MinDelay = 30 * time.Second
	// MaxDelayDays bounds how far ahead a one-shot follow-up or reminder can be scheduled.
	MaxDelayDays = 180
	// MaxDelay bounds how far ahead a one-shot checkback or reminder can be scheduled.
	MaxDelay = MaxDelayDays * 24 * time.Hour

	MinDelaySeconds = int(MinDelay / time.Second)
	MaxDelaySeconds = int(MaxDelay / time.Second)

	// DefaultReminderHour is the local hour used for date-only reminders and
	// open-item follow_up dates (09:00 local time).
	DefaultReminderHour = 9

	defaultPollInterval  = 5 * time.Second
	defaultMaxConcurrent = 4
)

var (
	ErrInvalidDelay = errors.New("delay must be between 30s and 180d")
	ErrInvalidAt    = errors.New("at must be YYYY-MM-DD, YYYY-MM-DD HH:MM, YYYY-MM-DDTHH:MM, or RFC3339")
)

// notifiedError marks a RunTurn error that has already been reported to the
// recipient chat (e.g. by the router), so the scheduler won't double-notify.
type notifiedError struct {
	err error
}

func (e notifiedError) Error() string { return e.err.Error() }
func (e notifiedError) Unwrap() error { return e.err }

// AlreadyNotified wraps err to indicate the user was already notified in chat.
func AlreadyNotified(err error) error {
	if err == nil {
		return nil
	}
	return notifiedError{err: err}
}

// ParseDelay parses a positive duration string like "30s", "2m", "1h30m", or "14d".
func ParseDelay(s string) (time.Duration, error) {
	s = strings.TrimSpace(s)
	if s == "" {
		return 0, ErrInvalidDelay
	}
	var total time.Duration
	if idx := strings.IndexByte(s, 'd'); idx != -1 {
		days, err := strconv.Atoi(s[:idx])
		if err != nil || days < 0 || days > MaxDelayDays {
			return 0, ErrInvalidDelay
		}
		total = time.Duration(days) * 24 * time.Hour
		s = s[idx+1:]
	}
	if s != "" {
		d, err := time.ParseDuration(s)
		if err != nil || d < 0 {
			return 0, ErrInvalidDelay
		}
		total += d
	}
	if err := ValidateDelay(total); err != nil {
		return 0, err
	}
	return total, nil
}

// ParseAt parses a wall-clock timestamp (RFC3339, local "YYYY-MM-DD HH:MM[:SS]",
// "YYYY-MM-DDTHH:MM[:SS]", or date-only "YYYY-MM-DD" at 09:00 local time) and
// verifies it falls within [MinDelay, MaxDelay] from now.
func ParseAt(s string, now time.Time, loc *time.Location) (time.Time, error) {
	s = strings.TrimSpace(s)
	if s == "" {
		return time.Time{}, ErrInvalidAt
	}
	if loc == nil {
		loc = time.Local
	}
	var due time.Time
	var parsed bool
	if t, err := time.Parse(time.RFC3339, s); err == nil {
		due, parsed = t, true
	}
	if !parsed {
		for _, layout := range []string{
			"2006-01-02T15:04:05",
			"2006-01-02 15:04:05",
			"2006-01-02T15:04",
			"2006-01-02 15:04",
		} {
			if t, err := time.ParseInLocation(layout, s, loc); err == nil {
				due, parsed = t, true
				break
			}
		}
	}
	if !parsed {
		if t, ok := parseOpenItemDate(s, loc); ok {
			due, parsed = t, true
		}
	}
	if !parsed {
		return time.Time{}, ErrInvalidAt
	}
	dueUTC := due.UTC()
	if err := ValidateDelay(dueUTC.Sub(now.UTC())); err != nil {
		return time.Time{}, err
	}
	return dueUTC, nil
}

// parseOpenItemDate parses a YYYY-MM-DD date string at DefaultReminderHour (09:00)
// in loc without enforcing relative range bounds against now.
func parseOpenItemDate(s string, loc *time.Location) (time.Time, bool) {
	if loc == nil {
		loc = time.Local
	}
	t, err := time.ParseInLocation("2006-01-02", strings.TrimSpace(s), loc)
	if err != nil {
		return time.Time{}, false
	}
	return time.Date(t.Year(), t.Month(), t.Day(), DefaultReminderHour, 0, 0, 0, loc).UTC(), true
}

// ValidateDelay checks that d is within the supported follow-up bounds.
func ValidateDelay(d time.Duration) error {
	if d < MinDelay || d > MaxDelay {
		return ErrInvalidDelay
	}
	return nil
}

// ValidateDelaySeconds validates an integer second count without duration overflow.
func ValidateDelaySeconds(seconds int) (time.Duration, error) {
	if seconds < MinDelaySeconds || seconds > MaxDelaySeconds {
		return 0, ErrInvalidDelay
	}
	return time.Duration(seconds) * time.Second, nil
}

// BuildPrompt wraps a scheduled follow-up's prompt with neutral checkback context.
func BuildPrompt(f store.Followup) string {
	var b strings.Builder
	fmt.Fprintf(&b, "[Scheduled follow-up %s]\n%s\n\n", f.ID, f.Prompt)
	if f.Quiet {
		b.WriteString("A scheduled checkback/reminder triggered with the note above. Verify the current state first: if it is already resolved, close any linked open item and reply NO_REPLY to stay silent; if external work is still in progress, you may schedule another follow-up (stop polling and inform the user if it appears stuck or has waited too long) and reply NO_REPLY. Otherwise, report the outcome or nudge the user concisely.")
	} else {
		b.WriteString("A scheduled checkback/reminder triggered with the note above. Check any relevant current state and report the outcome or nudge the user concisely.")
	}
	return b.String()
}

// Config configures a follow-up Scheduler.
type Config struct {
	Store *store.Store
	// Validate checks that a follow-up's agent and resolved destination are valid
	// before persisting. Optional.
	Validate func(agent, to string) error
	// RunTurn executes a claimed follow-up. Returning an error marks the
	// follow-up as failed; wrap with AlreadyNotified if the chat was already informed.
	RunTurn func(ctx context.Context, f store.Followup) error
	// Notify delivers a short failure notice to the follow-up's recipient when
	// a follow-up fails before the router can reply or is interrupted by restart.
	// Optional.
	Notify func(ctx context.Context, f store.Followup, text string) error
	// Claim overrides Store.ClaimDueFollowups for tests. Optional.
	Claim func(ctx context.Context, now time.Time, limit int) ([]store.Followup, error)
	// MaxConcurrent bounds simultaneous follow-up turns; default 4.
	MaxConcurrent int
	// PollInterval is the maximum sleep between store checks; default 5s.
	PollInterval time.Duration
	// Location resolves date-only reminders and open-item follow_up dates; default time.Local.
	Location *time.Location
	// OpenItemTarget resolves the default delivery destination for an open item's
	// linked agent. When set, Run periodically re-syncs open items (every 24h) so
	// items more than 180d out automatically schedule once they enter range. Optional.
	OpenItemTarget func(agent string) string
	// Now defaults to time.Now.
	Now    func() time.Time
	Logger *slog.Logger
}

// Scheduler dispatches persisted follow-ups as they come due.
type Scheduler struct {
	cfg       Config
	log       *slog.Logger
	syncMu    sync.Mutex
	wake      chan struct{}
	slotFreed chan struct{}
	sem       chan struct{}
	wg        sync.WaitGroup
}

// New returns a Scheduler ready to be started with Run.
func New(cfg Config) *Scheduler {
	if cfg.PollInterval <= 0 {
		cfg.PollInterval = defaultPollInterval
	}
	if cfg.MaxConcurrent <= 0 {
		cfg.MaxConcurrent = defaultMaxConcurrent
	}
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	if cfg.Location == nil {
		cfg.Location = time.Local
	}
	if cfg.Claim == nil && cfg.Store != nil {
		cfg.Claim = cfg.Store.ClaimDueFollowups
	}
	return &Scheduler{
		cfg:       cfg,
		log:       logx.OrDiscard(cfg.Logger),
		wake:      make(chan struct{}, 1),
		slotFreed: make(chan struct{}, 1),
		sem:       make(chan struct{}, cfg.MaxConcurrent),
	}
}

// Schedule validates, persists, and wakes the scheduler for a new follow-up.
func (s *Scheduler) Schedule(ctx context.Context, f store.Followup, delay time.Duration) (store.Followup, error) {
	now := s.cfg.Now().UTC()
	return s.scheduleAt(ctx, f, now.Add(delay), now)
}

// ScheduleAt validates a wall-clock due time, persists the follow-up, and wakes the scheduler.
func (s *Scheduler) ScheduleAt(ctx context.Context, f store.Followup, dueAt time.Time) (store.Followup, error) {
	return s.scheduleAt(ctx, f, dueAt.UTC(), s.cfg.Now().UTC())
}

func (s *Scheduler) scheduleAt(ctx context.Context, f store.Followup, dueAt, now time.Time) (store.Followup, error) {
	if err := ValidateDelay(dueAt.Sub(now)); err != nil {
		return store.Followup{}, err
	}
	if s.cfg.Validate != nil {
		if err := s.cfg.Validate(f.Agent, f.To); err != nil {
			return store.Followup{}, err
		}
	}
	f.DueAt = dueAt
	created, err := s.cfg.Store.CreateFollowup(ctx, f)
	if err != nil {
		return store.Followup{}, err
	}
	s.Wake()
	return created, nil
}

// SyncOpenItem keeps a single automatic reminder synchronized with an open item's
// follow_up date. Existing overdue reminders are preserved so restart recovery
// still delivers them, user-cancelled or completed reminders for the same date
// are not resurrected, and rescheduling replaces the old reminder atomically.
func (s *Scheduler) SyncOpenItem(ctx context.Context, item store.OpenItem, to string) error {
	if item.ID == "" {
		return nil
	}
	s.syncMu.Lock()
	defer s.syncMu.Unlock()

	existing, err := s.cfg.Store.PendingFollowupsForOpenItem(ctx, item.ID)
	if err != nil {
		return err
	}
	if item.State == "done" || item.FollowUp == "" || item.Agent == "" || to == "" {
		if len(existing) > 0 {
			_, err = s.cfg.Store.CancelFollowupsForOpenItem(ctx, item.ID)
			return err
		}
		return nil
	}
	dueAt, ok := parseOpenItemDate(item.FollowUp, s.cfg.Location)
	if !ok {
		if len(existing) > 0 {
			_, err = s.cfg.Store.CancelFollowupsForOpenItem(ctx, item.ID)
			return err
		}
		return nil
	}
	wantDue := dueAt.UTC().Truncate(time.Millisecond)

	// Preserve an already-matching pending reminder even if it became overdue
	// while the gateway was down, so Run delivers it instead of cancelling it.
	if len(existing) == 1 &&
		existing[0].Agent == item.Agent &&
		existing[0].To == to &&
		existing[0].DueAt.Equal(wantDue) {
		return nil
	}

	// Do not resurrect a reminder that was already cancelled or delivered for
	// this item and due date; only clear any stale pending rows for other dates.
	seenForDue, err := s.cfg.Store.HasFollowupForOpenItemDue(ctx, item.ID, wantDue)
	if err != nil {
		return err
	}
	if seenForDue {
		if len(existing) > 0 {
			_, err = s.cfg.Store.CancelFollowupsForOpenItem(ctx, item.ID)
			return err
		}
		return nil
	}

	now := s.cfg.Now().UTC()
	if err := ValidateDelay(dueAt.Sub(now)); err != nil {
		// Dates in the past, already past 09:00 today, or beyond MaxDelay don't
		// auto-schedule; cancel any stale pending reminder for a different date.
		if len(existing) > 0 {
			_, err = s.cfg.Store.CancelFollowupsForOpenItem(ctx, item.ID)
			return err
		}
		return nil
	}
	if s.cfg.Validate != nil {
		if err := s.cfg.Validate(item.Agent, to); err != nil {
			return err
		}
	}
	_, err = s.cfg.Store.ReplaceOpenItemFollowup(ctx, store.Followup{
		Agent:      item.Agent,
		To:         to,
		OpenItemID: item.ID,
		Prompt:     openItemReminderPrompt(item),
		Quiet:      true,
		DueAt:      dueAt,
	})
	if err != nil {
		return err
	}
	s.Wake()
	return nil
}

// CancelOpenItem cancels any pending automatic reminder linked to an open item.
func (s *Scheduler) CancelOpenItem(ctx context.Context, openItemID string) error {
	s.syncMu.Lock()
	defer s.syncMu.Unlock()
	_, err := s.cfg.Store.CancelFollowupsForOpenItem(ctx, openItemID)
	return err
}

// SyncAllOpenItems ensures every active open item with a future follow_up date
// has a matching scheduled reminder (idempotent on restart).
func (s *Scheduler) SyncAllOpenItems(ctx context.Context, targetFor func(agent string) string) error {
	if targetFor == nil {
		return nil
	}
	items, err := s.cfg.Store.OpenItems(ctx, false)
	if err != nil {
		return err
	}
	for _, item := range items {
		to := ""
		if item.Agent != "" {
			to = targetFor(item.Agent)
		}
		if err := s.SyncOpenItem(ctx, item, to); err != nil {
			s.log.Warn("sync open item reminder", "open_item", item.ID, "agent", item.Agent, "err", err)
		}
	}
	return nil
}

func openItemReminderPrompt(item store.OpenItem) string {
	return fmt.Sprintf(
		"Open item follow-up due (%s, id=%s). Call list_open_items to read the latest title, state, and waiting_on details, check recent conversation or workspace state to see if it is already resolved, and if it is done call save_open_item(id=%q, state=\"done\") and reply NO_REPLY. Otherwise, nudge the user concisely and offer to update or reschedule the open item.",
		item.FollowUp, item.ID, item.ID,
	)
}

// Interrupt marks follow-ups left running by a previous process as failed and
// notifies their recipients (best effort). Call once at startup before Run.
func (s *Scheduler) Interrupt(ctx context.Context) error {
	interrupted, err := s.cfg.Store.InterruptFollowups(ctx)
	if err != nil {
		return err
	}
	for _, f := range interrupted {
		s.notify(ctx, f, fmt.Sprintf("Scheduled checkback for %s was interrupted by a gateway restart and was not retried.", f.Agent))
	}
	return nil
}

// Wake nudges the scheduler to re-check the next due follow-up immediately.
func (s *Scheduler) Wake() {
	select {
	case s.wake <- struct{}{}:
	default:
	}
}

// Run polls for due follow-ups until ctx is cancelled, then waits for any
// in-flight follow-up dispatches to finish.
func (s *Scheduler) Run(ctx context.Context) {
	defer s.wg.Wait()
	var dailySync <-chan time.Time
	if s.cfg.OpenItemTarget != nil {
		ticker := time.NewTicker(24 * time.Hour)
		defer ticker.Stop()
		dailySync = ticker.C
	}
	for {
		if ctx.Err() != nil {
			return
		}
		available := cap(s.sem) - len(s.sem)
		if available <= 0 {
			select {
			case <-ctx.Done():
				return
			case <-s.slotFreed:
				continue
			}
		}
		claimedOK := s.dispatchDue(ctx, available)
		wait := s.cfg.PollInterval
		if claimedOK {
			wait = s.nextWait(ctx)
		}
		timer := time.NewTimer(wait)
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case <-dailySync:
			timer.Stop()
			if err := s.SyncAllOpenItems(ctx, s.cfg.OpenItemTarget); err != nil && ctx.Err() == nil {
				s.log.Warn("periodic open item reminder sync failed", "err", err)
			}
		case <-s.wake:
			timer.Stop()
		case <-s.slotFreed:
			timer.Stop()
		case <-timer.C:
		}
	}
}

func (s *Scheduler) nextWait(ctx context.Context) time.Duration {
	nextDue, ok, err := s.cfg.Store.NextFollowupDue(ctx)
	if err != nil {
		if ctx.Err() == nil {
			s.log.Warn("check next follow-up due", "err", err)
		}
		return s.cfg.PollInterval
	}
	if !ok {
		return s.cfg.PollInterval
	}
	wait := nextDue.Sub(s.cfg.Now().UTC())
	if wait <= 0 {
		return 0
	}
	if wait > s.cfg.PollInterval {
		return s.cfg.PollInterval
	}
	return wait
}

func (s *Scheduler) dispatchDue(ctx context.Context, limit int) bool {
	if ctx.Err() != nil {
		return false
	}
	due, err := s.cfg.Claim(ctx, s.cfg.Now().UTC(), limit)
	if err != nil {
		if ctx.Err() == nil {
			s.log.Error("claim due follow-ups", "err", err)
		}
		return false
	}
	for _, f := range due {
		s.sem <- struct{}{}
		s.wg.Add(1)
		go func(f store.Followup) {
			defer func() {
				<-s.sem
				select {
				case s.slotFreed <- struct{}{}:
				default:
				}
				s.wg.Done()
			}()
			log := s.log.With("followup", f.ID, "agent", f.Agent, "to", f.To)
			log.Info("running follow-up")
			err := s.cfg.RunTurn(ctx, f)
			state, errMsg := store.FollowupCompleted, ""
			if err != nil {
				state = store.FollowupFailed
				var already notifiedError
				if ctx.Err() != nil {
					errMsg = "Gateway shut down while follow-up was running; not retried"
					log.Warn("follow-up interrupted by shutdown")
					s.notify(ctx, f, fmt.Sprintf("Scheduled checkback for %s was interrupted by a gateway shutdown and was not retried.", f.Agent))
				} else {
					errMsg = err.Error()
					log.Warn("follow-up failed", "err", err)
					if !errors.As(err, &already) {
						s.notify(ctx, f, fmt.Sprintf("Scheduled checkback for %s failed: %s", f.Agent, errMsg))
					}
				}
			} else {
				log.Info("follow-up completed")
			}
			fctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 10*time.Second)
			defer cancel()
			if ferr := s.cfg.Store.FinishFollowup(fctx, f.ID, state, errMsg); ferr != nil {
				log.Error("record follow-up outcome", "err", ferr)
			}
		}(f)
	}
	return true
}

func (s *Scheduler) notify(ctx context.Context, f store.Followup, text string) {
	if s.cfg.Notify == nil || f.To == "" {
		return
	}
	nctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	if err := s.cfg.Notify(nctx, f, text); err != nil {
		s.log.Warn("notify follow-up failure", "followup", f.ID, "to", f.To, "err", err)
	}
}
