package engine

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestParseRange(t *testing.T) {
	cases := []struct {
		header     string
		start, end int64
		ranged     bool
		bad        bool
	}{
		{header: "", ranged: false},
		{header: "bytes=0-0", start: 0, end: 0, ranged: true},
		{header: "bytes=0-", start: 0, end: 999, ranged: true},
		{header: "bytes=10-19", start: 10, end: 19, ranged: true},
		{header: "bytes=990-5000", start: 990, end: 999, ranged: true},
		{header: "bytes=-100", start: 900, end: 999, ranged: true},
		{header: "bytes=-5000", start: 0, end: 999, ranged: true},
		{header: " bytes=5-6 ", start: 5, end: 6, ranged: true},
		{header: "bytes=1000-", ranged: true, bad: true},
		{header: "bytes=20-10", ranged: true, bad: true},
		{header: "bytes=0-1,5-6", ranged: true, bad: true},
		{header: "bytes=-0", ranged: true, bad: true},
		{header: "bytes=abc-", ranged: true, bad: true},
		{header: "bytes=-", ranged: true, bad: true},
		{header: "items=0-1", ranged: true, bad: true},
		{header: "bytes=-1-2", ranged: true, bad: true},
	}
	for _, c := range cases {
		r, ranged, err := parseRange(c.header, 1000)
		if ranged != c.ranged || (err != nil) != c.bad {
			t.Fatalf("%q: ranged=%v err=%v", c.header, ranged, err)
		}
		if !c.bad && ranged && (r.start != c.start || r.end != c.end) {
			t.Fatalf("%q: got %d-%d want %d-%d", c.header, r.start, r.end, c.start, c.end)
		}
	}
}

func openTestStream(t *testing.T, payload []byte) (id, rawURL string) {
	t.Helper()
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "clip one.mp4"), payload, 0o600); err != nil {
		t.Fatal(err)
	}
	reqBody, _ := json.Marshal(map[string]any{"op": "streamOpen", "spec": map[string]any{"kind": "local", "root": dir}, "path": "clip one.mp4"})
	var resp struct {
		OK   bool `json:"ok"`
		Data struct {
			ID          string `json:"id"`
			URL         string `json:"url"`
			Size        int64  `json:"size"`
			Seekable    bool   `json:"seekable"`
			ContentType string `json:"contentType"`
		} `json:"data"`
	}
	if err := json.Unmarshal([]byte(Call(string(reqBody))), &resp); err != nil || !resp.OK {
		t.Fatalf("streamOpen failed: %v", err)
	}
	if resp.Data.Size != int64(len(payload)) || !resp.Data.Seekable || resp.Data.ContentType != "video/mp4" {
		t.Fatalf("unexpected session: %+v", resp.Data)
	}
	if !strings.HasPrefix(resp.Data.URL, "http://127.0.0.1:") || strings.Contains(resp.Data.URL, dir) {
		t.Fatalf("URL must be loopback and must not expose the location: %s", resp.Data.URL)
	}
	t.Cleanup(func() { Call(`{"op":"streamClose","id":"` + resp.Data.ID + `"}`) })
	return resp.Data.ID, resp.Data.URL
}

func get(t *testing.T, method, rawURL string, header map[string]string) (*http.Response, []byte) {
	t.Helper()
	req, _ := http.NewRequest(method, rawURL, nil)
	for k, v := range header {
		if k == "Host" {
			req.Host = v
		} else {
			req.Header.Set(k, v)
		}
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	return resp, body
}

func TestStreamServesRanges(t *testing.T) {
	payload := bytes.Repeat([]byte("0123456789"), 1000)
	id, rawURL := openTestStream(t, payload)

	resp, body := get(t, http.MethodGet, rawURL, map[string]string{"Range": "bytes=100-199"})
	if resp.StatusCode != http.StatusPartialContent || !bytes.Equal(body, payload[100:200]) {
		t.Fatalf("range: %d %d bytes", resp.StatusCode, len(body))
	}
	if resp.Header.Get("Content-Range") != "bytes 100-199/10000" || resp.Header.Get("Accept-Ranges") != "bytes" || resp.Header.Get("Content-Length") != "100" {
		t.Fatalf("range headers: %v", resp.Header)
	}
	resp, body = get(t, http.MethodGet, rawURL, map[string]string{"Range": "bytes=-10"})
	if resp.StatusCode != http.StatusPartialContent || !bytes.Equal(body, payload[9990:]) {
		t.Fatalf("suffix: %d", resp.StatusCode)
	}
	resp, body = get(t, http.MethodGet, rawURL, nil)
	if resp.StatusCode != http.StatusOK || !bytes.Equal(body, payload) {
		t.Fatalf("full: %d", resp.StatusCode)
	}
	resp, body = get(t, http.MethodHead, rawURL, nil)
	if resp.StatusCode != http.StatusOK || len(body) != 0 || resp.Header.Get("Content-Length") != "10000" {
		t.Fatalf("head: %d", resp.StatusCode)
	}
	resp, _ = get(t, http.MethodGet, rawURL, map[string]string{"Range": "bytes=20000-"})
	if resp.StatusCode != http.StatusRequestedRangeNotSatisfiable || resp.Header.Get("Content-Range") != "bytes */10000" {
		t.Fatalf("unsatisfiable: %d", resp.StatusCode)
	}

	var stats struct {
		Data struct {
			Bytes    int64 `json:"bytes"`
			Requests int64 `json:"requests"`
			Ranged   int64 `json:"ranged"`
		} `json:"data"`
	}
	_ = json.Unmarshal([]byte(streamStats(id)), &stats)
	// The 416 counts as a request but not as a served ranged read.
	if stats.Data.Bytes != 100+10+10000 || stats.Data.Ranged != 2 || stats.Data.Requests != 5 {
		t.Fatalf("stats: %+v", stats.Data)
	}
}

func TestStreamRejectsWrongTokenHostAndMethod(t *testing.T) {
	_, rawURL := openTestStream(t, []byte("secret media bytes"))
	prefix := rawURL[:strings.LastIndex(rawURL[:strings.LastIndex(rawURL, "/")], "/")+1]

	resp, body := get(t, http.MethodGet, prefix+"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA/clip%20one.mp4", nil)
	if resp.StatusCode != http.StatusNotFound || bytes.Contains(body, []byte("secret")) {
		t.Fatalf("wrong token: %d", resp.StatusCode)
	}
	resp, _ = get(t, http.MethodGet, prefix, nil)
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("missing token: %d", resp.StatusCode)
	}
	resp, _ = get(t, http.MethodGet, rawURL, map[string]string{"Host": "attacker.example"})
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("rebound host: %d", resp.StatusCode)
	}
	resp, _ = get(t, http.MethodPost, rawURL, nil)
	if resp.StatusCode != http.StatusMethodNotAllowed {
		t.Fatalf("post: %d", resp.StatusCode)
	}
}

func TestStreamCloseStopsServing(t *testing.T) {
	id, rawURL := openTestStream(t, []byte("bytes"))
	Call(`{"op":"streamClose","id":"` + id + `"}`)
	if _, err := http.Get(rawURL); err == nil {
		// The listener closes with the last session; a response means it did not.
		t.Fatalf("closed stream still answered")
	}
	if !strings.Contains(streamStats(id), `"ok":false`) {
		t.Fatalf("closed session still has stats")
	}
}
