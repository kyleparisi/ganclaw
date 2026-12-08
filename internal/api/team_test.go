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

func TestTeamAPI(t *testing.T) {
	subject := serve
	ctx := context.Background()

	t.Run("Serves team status, send_to_report, mark_report_read, and set_report_ignored over the socket", func(t *testing.T) {
		big := strings.Repeat("€", (maxMessageTextBytes/3)+50)
		client := subject(t, &Server{
			TeamStatus: func(ctx context.Context, parent, agent string, includeIgnored bool, limit int) (TeamStatusResponse, error) {
				assert.Equal(t, "coo", parent)
				assert.Equal(t, "sales", agent)
				assert.True(t, includeIgnored)
				assert.Equal(t, 5, limit)
				return TeamStatusResponse{
					Parent: "coo",
					Reports: []ReportStatus{{
						Agent:          "sales",
						Parent:         "coo",
						UnreadCount:    1,
						LastMessage:    &store.AppMessage{ID: 7, Thread: "sales", Role: store.RoleAgent, Text: big},
						UnreadMessages: []store.AppMessage{{ID: 7, Thread: "sales", Role: store.RoleAgent, Text: big}},
					}},
				}, nil
			},
			SendToReport: func(ctx context.Context, agent string, req SendReportRequest) (SendReportResponse, error) {
				assert.Equal(t, "sales", agent)
				assert.Equal(t, "Check pricing", req.Prompt)
				assert.Equal(t, "coo", req.From)
				return SendReportResponse{OK: true, Agent: "sales", Parent: "coo", MessageID: 8, Queued: true}, nil
			},
			MarkReportRead: func(ctx context.Context, agent string, throughMessageID int64) (store.AppReadState, error) {
				assert.Equal(t, "sales", agent)
				assert.Equal(t, int64(7), throughMessageID)
				return store.AppReadState{LastReadID: 7, UnreadCount: 0}, nil
			},
			SetReportIgnored: func(ctx context.Context, agent string, ignored bool) (ReportIgnoredResponse, error) {
				assert.Equal(t, "sales", agent)
				assert.True(t, ignored)
				return ReportIgnoredResponse{OK: true, Agent: "sales", Parent: "coo", Ignored: true}, nil
			},
		})

		st, err := client.TeamStatus(ctx, "coo", "sales", true, 5)
		require.NoError(t, err)
		require.Len(t, st.Reports, 1)
		assert.True(t, st.Reports[0].Truncated)
		assert.True(t, utf8.ValidString(st.Reports[0].UnreadMessages[0].Text))
		assert.True(t, strings.HasSuffix(st.Reports[0].UnreadMessages[0].Text, "\n… [truncated]"))
		assert.True(t, strings.HasSuffix(st.Reports[0].LastMessage.Text, "\n… [truncated]"))

		sent, err := client.SendToReport(ctx, "sales", SendReportRequest{Prompt: "Check pricing", From: "coo"})
		require.NoError(t, err)
		assert.Equal(t, int64(8), sent.MessageID)
		assert.True(t, sent.Queued)

		read, err := client.MarkReportRead(ctx, "sales", 7)
		require.NoError(t, err)
		assert.Equal(t, int64(7), read.LastReadID)
		assert.Zero(t, read.UnreadCount)

		ign, err := client.SetReportIgnored(ctx, "sales", true)
		require.NoError(t, err)
		assert.True(t, ign.Ignored)
	})

	t.Run("Rejects invalid query parameters and payloads with bad_request", func(t *testing.T) {
		client := subject(t, &Server{
			TeamStatus: func(context.Context, string, string, bool, int) (TeamStatusResponse, error) {
				t.Fatal("invalid request must not call TeamStatus")
				return TeamStatusResponse{}, nil
			},
			SendToReport: func(context.Context, string, SendReportRequest) (SendReportResponse, error) {
				t.Fatal("invalid request must not call SendToReport")
				return SendReportResponse{}, nil
			},
			MarkReportRead: func(context.Context, string, int64) (store.AppReadState, error) {
				t.Fatal("invalid request must not call MarkReportRead")
				return store.AppReadState{}, nil
			},
		})

		var apiErr *Error
		var raw TeamStatusResponse
		err := client.do(ctx, http.MethodGet, "/v1/team/status?limit=0", nil, &raw)
		require.ErrorAs(t, err, &apiErr)
		assert.Equal(t, CodeBadRequest, apiErr.Code)

		_, err = client.TeamStatus(ctx, "app:coo", "", false, 5)
		require.ErrorAs(t, err, &apiErr)
		assert.Equal(t, CodeBadRequest, apiErr.Code)

		_, err = client.SendToReport(ctx, "sales", SendReportRequest{Prompt: "  "})
		require.ErrorAs(t, err, &apiErr)
		assert.Equal(t, CodeBadRequest, apiErr.Code)

		_, err = client.MarkReportRead(ctx, "sales", 0)
		require.ErrorAs(t, err, &apiErr)
		assert.Equal(t, CodeBadRequest, apiErr.Code)

		_, err = client.SendToReport(ctx, "app:sales", SendReportRequest{Prompt: "hi"})
		require.ErrorAs(t, err, &apiErr)
		assert.Equal(t, CodeBadRequest, apiErr.Code)

		_, err = client.MarkReportRead(ctx, "app:sales", 5)
		require.ErrorAs(t, err, &apiErr)
		assert.Equal(t, CodeBadRequest, apiErr.Code)
	})
}
