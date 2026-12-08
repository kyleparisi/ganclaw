package api

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strconv"

	"github.com/kyleparisi/ganclaw/internal/provider"
	"github.com/kyleparisi/ganclaw/internal/store"
)

// Client talks to the API over its Unix socket.
type Client struct {
	Socket string
	HTTP   *http.Client
}

func NewClient(socket string) *Client {
	return &Client{Socket: socket, HTTP: &http.Client{Transport: &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, "unix", socket)
		},
	}}}
}

func (c *Client) Send(ctx context.Context, req SendRequest) (SendResponse, error) {
	var resp SendResponse
	err := c.do(ctx, http.MethodPost, "/v1/send", req, &resp)
	return resp, err
}

func (c *Client) Run(ctx context.Context, req RunRequest) (RunResponse, error) {
	var resp RunResponse
	err := c.do(ctx, http.MethodPost, "/v1/run", req, &resp)
	return resp, err
}

func (c *Client) Health(ctx context.Context) (HealthResponse, error) {
	var resp HealthResponse
	err := c.do(ctx, http.MethodGet, "/v1/health", nil, &resp)
	return resp, err
}

func (c *Client) Agents(ctx context.Context) (AgentsResponse, error) {
	var resp AgentsResponse
	err := c.do(ctx, http.MethodGet, "/v1/agents", nil, &resp)
	return resp, err
}

func (c *Client) Status(ctx context.Context) ([]provider.Status, error) {
	var resp struct {
		Providers []provider.Status `json:"providers"`
	}
	err := c.do(ctx, http.MethodGet, "/v1/status", nil, &resp)
	return resp.Providers, err
}

func (c *Client) Pair(ctx context.Context, name string) (PairResponse, error) {
	var resp PairResponse
	err := c.do(ctx, http.MethodPost, "/v1/app/pair", PairRequest{Name: name}, &resp)
	return resp, err
}

func (c *Client) Devices(ctx context.Context) ([]DeviceInfo, error) {
	var resp struct {
		Devices []DeviceInfo `json:"devices"`
	}
	err := c.do(ctx, http.MethodGet, "/v1/app/devices", nil, &resp)
	return resp.Devices, err
}

func (c *Client) Unpair(ctx context.Context, id string) error {
	return c.do(ctx, http.MethodDelete, "/v1/app/devices/"+url.PathEscape(id), nil, nil)
}

func (c *Client) do(ctx context.Context, method, path string, in, out any) error {
	var body io.Reader
	if in != nil {
		b, err := json.Marshal(in)
		if err != nil {
			return err
		}
		body = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, "http://ganclaw"+path, body)
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := c.HTTP.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return &Error{Code: CodeNoServer, Message: fmt.Sprintf("can't reach ganclaw at %s: %v", c.Socket, err)}
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxBody))
	if err != nil {
		return err
	}
	if resp.StatusCode != http.StatusOK {
		var er errorResponse
		if json.Unmarshal(data, &er) == nil && er.Error != nil {
			er.Error.Status = resp.StatusCode
			return er.Error
		}
		return &Error{Status: resp.StatusCode, Code: CodeFailed, Message: string(bytes.TrimSpace(data))}
	}
	if out == nil {
		return nil
	}
	return json.Unmarshal(data, out)
}

// Tasks looks up an ID, or discovers the latest 50 tasks when ID is empty.
func (c *Client) Tasks(ctx context.Context, id, agent string) (TasksResponse, error) {
	var out TasksResponse
	path := "/v1/tasks?agent=" + url.QueryEscape(agent)
	if id != "" {
		var task store.Task
		err := c.do(ctx, http.MethodGet, "/v1/tasks/"+url.PathEscape(id), nil, &task)
		if err != nil {
			return out, err
		}
		out.Tasks = []store.Task{task}
		return out, nil
	}
	err := c.do(ctx, http.MethodGet, path, nil, &out)
	return out, err
}

// Messages returns the most recent app conversation messages (oldest first),
// optionally filtered to one agent thread. A zero limit uses the server default (1).
func (c *Client) Messages(ctx context.Context, agent string, limit int) (MessagesResponse, error) {
	var out MessagesResponse
	q := url.Values{}
	if agent != "" {
		q.Set("agent", agent)
	}
	if limit != 0 {
		q.Set("limit", strconv.Itoa(limit))
	}
	path := "/v1/messages"
	if enc := q.Encode(); enc != "" {
		path += "?" + enc
	}
	err := c.do(ctx, http.MethodGet, path, nil, &out)
	return out, err
}

func (c *Client) OpenItems(ctx context.Context, done bool) ([]store.OpenItem, error) {
	var out struct {
		Items []store.OpenItem `json:"items"`
	}
	err := c.do(ctx, http.MethodGet, fmt.Sprintf("/v1/open-items?done=%t", done), nil, &out)
	return out.Items, err
}

func (c *Client) OpenItem(ctx context.Context, id string) (store.OpenItem, error) {
	var out store.OpenItem
	err := c.do(ctx, http.MethodGet, "/v1/open-items/"+url.PathEscape(id), nil, &out)
	return out, err
}

func (c *Client) SaveOpenItem(ctx context.Context, item store.OpenItem) (store.OpenItem, error) {
	method, path := http.MethodPost, "/v1/open-items"
	if item.ID != "" {
		method, path = http.MethodPut, path+"/"+url.PathEscape(item.ID)
	}
	var out store.OpenItem
	err := c.do(ctx, method, path, item, &out)
	return out, err
}

func (c *Client) ScheduleFollowup(ctx context.Context, req FollowupRequest) (store.Followup, error) {
	var out store.Followup
	err := c.do(ctx, http.MethodPost, "/v1/followups", req, &out)
	return out, err
}

func (c *Client) Followups(ctx context.Context, agent string, all bool) ([]store.Followup, error) {
	var out FollowupsResponse
	path := fmt.Sprintf("/v1/followups?agent=%s&all=%t", url.QueryEscape(agent), all)
	err := c.do(ctx, http.MethodGet, path, nil, &out)
	return out.Followups, err
}

func (c *Client) CancelFollowup(ctx context.Context, id string) (store.Followup, error) {
	var out store.Followup
	err := c.do(ctx, http.MethodDelete, "/v1/followups/"+url.PathEscape(id), nil, &out)
	return out, err
}

func (c *Client) TeamStatus(ctx context.Context, parent, agent string, includeIgnored bool, limit int) (TeamStatusResponse, error) {
	var out TeamStatusResponse
	q := url.Values{}
	if parent != "" {
		q.Set("parent", parent)
	}
	if agent != "" {
		q.Set("agent", agent)
	}
	if includeIgnored {
		q.Set("include_ignored", "true")
	}
	if limit != 0 {
		q.Set("limit", strconv.Itoa(limit))
	}
	path := "/v1/team/status"
	if enc := q.Encode(); enc != "" {
		path += "?" + enc
	}
	err := c.do(ctx, http.MethodGet, path, nil, &out)
	return out, err
}

func (c *Client) SendToReport(ctx context.Context, agent string, req SendReportRequest) (SendReportResponse, error) {
	var out SendReportResponse
	err := c.do(ctx, http.MethodPost, "/v1/reports/"+url.PathEscape(agent)+"/send", req, &out)
	return out, err
}

func (c *Client) MarkReportRead(ctx context.Context, agent string, throughMessageID int64) (store.AppReadState, error) {
	var out store.AppReadState
	err := c.do(ctx, http.MethodPut, "/v1/reports/"+url.PathEscape(agent)+"/read", MarkReportReadRequest{ThroughMessageID: throughMessageID}, &out)
	return out, err
}

func (c *Client) SetReportIgnored(ctx context.Context, agent string, ignored bool) (ReportIgnoredResponse, error) {
	var out ReportIgnoredResponse
	err := c.do(ctx, http.MethodPut, "/v1/reports/"+url.PathEscape(agent)+"/ignored", SetReportIgnoredRequest{Ignored: ignored}, &out)
	return out, err
}
