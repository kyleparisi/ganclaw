package store

import (
	"context"
	"database/sql"
	"errors"
)

// ParentIgnored reports whether agent is temporarily excluded from its parent
// manager/COO rollups and callbacks.
func (s *Store) ParentIgnored(ctx context.Context, agent string) (bool, error) {
	var v int
	err := s.db.QueryRowContext(ctx, `SELECT parent_ignored FROM agent_prefs WHERE agent = ?`, agent).Scan(&v)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	return v != 0, err
}

// ParentIgnoredAgents returns the set of agents currently ignored by their parent.
func (s *Store) ParentIgnoredAgents(ctx context.Context) (map[string]bool, error) {
	rows, err := s.db.QueryContext(ctx, `SELECT agent FROM agent_prefs WHERE parent_ignored != 0`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]bool{}
	for rows.Next() {
		var name string
		if err := rows.Scan(&name); err != nil {
			return nil, err
		}
		out[name] = true
	}
	return out, rows.Err()
}

// SetParentIgnored persists whether agent is excluded from its parent's
// rollups and callbacks.
func (s *Store) SetParentIgnored(ctx context.Context, agent string, ignored bool) error {
	v := 0
	if ignored {
		v = 1
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO agent_prefs (agent, parent_ignored) VALUES (?, ?)
		ON CONFLICT (agent) DO UPDATE SET
			parent_ignored = excluded.parent_ignored,
			updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')`, agent, v)
	return err
}
