package engine

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

const (
	cacheTestID   = "C0EC5167-1BF6-4908-BA97-39CD5A259804"
	cacheTestBody = "strict fixture"
	cacheTestPath = "QA Playback/Tone Clock.m4a"
)

type cacheTestReply struct {
	OK   bool          `json:"ok"`
	Code string        `json:"code"`
	Data cacheSnapshot `json:"data"`
}

func cacheTestCall(t *testing.T, c *cacheJobs, req cacheRequest) cacheTestReply {
	t.Helper()
	body, err := json.Marshal(req)
	if err != nil {
		t.Fatal(err)
	}
	return cacheTestDecode(t, c.call(string(body)))
}

func cacheTestDecode(t *testing.T, reply string) cacheTestReply {
	t.Helper()
	var parsed cacheTestReply
	if err := json.Unmarshal([]byte(reply), &parsed); err != nil {
		t.Fatalf("malformed reply: %s", reply)
	}
	return parsed
}

func cacheTestStart(t *testing.T, c *cacheJobs, req cacheRequest) {
	t.Helper()
	got := cacheTestCall(t, c, req)
	if !got.OK || got.Data != (cacheSnapshot{State: "waiting", Total: req.Expected.Size}) {
		t.Fatalf("start = %+v", got)
	}
}

func cacheTestStatus(t *testing.T, c *cacheJobs, terminal bool) cacheSnapshot {
	t.Helper()
	for start := time.Now(); time.Since(start) < 5*time.Second; time.Sleep(time.Millisecond) {
		resp := cacheTestCall(t, c, cacheRequest{Op: "cacheStatus", ID: cacheTestID})
		if !resp.OK {
			t.Fatalf("status = %+v", resp)
		}
		switch resp.Data.State {
		case "copying":
			if !terminal {
				return resp.Data
			}
		case "staged", "canceled", "failed":
			if !terminal {
				t.Fatalf("unexpected terminal status %+v", resp.Data)
			}
			return resp.Data
		}
	}
	t.Fatal("timed out waiting for status")
	return cacheSnapshot{}
}

func cacheTestPrepare(t *testing.T, origin string) (*cacheJobs, string, cacheRequest) {
	t.Helper()
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	stage := filepath.Join(base, "Wharf", "OfflinePlayback", ".staging", cacheTestID)
	if err := os.MkdirAll(stage, 0700); err != nil {
		t.Fatal(err)
	}
	return &cacheJobs{cacheDir: func() (string, error) { return base, nil }}, stage, cacheRequest{
		Op: "cacheStart", ID: cacheTestID, Path: cacheTestPath,
		Spec: &spec{Kind: "webdav", URL: origin}, Dst: &spec{Kind: "local", Root: stage},
		MaxBytes: int64(len(cacheTestBody)),
		Expected: &fileVersion{Size: int64(len(cacheTestBody)), SHA256: fmt.Sprintf("%x", sha256.Sum256([]byte(cacheTestBody)))},
	}
}

func cacheTestNoPayload(t *testing.T, stage string) {
	t.Helper()
	if _, err := os.Lstat(filepath.Join(stage, "payload")); !os.IsNotExist(err) {
		t.Fatalf("unexpected leftover payload (stat error: %v)", err)
	}
}

func TestCacheDispatchMissingJob(t *testing.T) {
	for _, op := range []string{"cacheStatus", "cacheCancel"} {
		reply := Call(`{"op":"` + op + `","id":"` + cacheTestID + `"}`)
		if got := cacheTestDecode(t, reply); got.OK || got.Code != "notfound" {
			t.Fatalf("%s missing job: %+v", op, got)
		}
	}
}

func TestCacheAnonymousWorkerFencesBeforeDialAndGET(t *testing.T) {
	cacheTestWorkerFence(t, func(s *httptest.Server) cacheExchange {
		s.Start()
		return cacheWriteGET
	})
}

// The engine start is acknowledged, but the worker is held at the actual
// transport boundary. Closing the Swift-equivalent permit alone must work:
// intentionally do not call cacheCancel until after the assertions, if at all.
func cacheTestWorkerFence(t *testing.T, startServer func(*httptest.Server) cacheExchange) {
	t.Helper()
	for _, tc := range []struct {
		name        string
		check       int32
		connections int32
	}{{"dial", 2, 0}, {"GET", 3, 1}} {
		t.Run(tc.name, func(t *testing.T) {
			var accepted, gets, checks atomic.Int32
			s := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				gets.Add(1)
				http.Error(w, "unexpected GET", 400)
			}))
			s.Config.ConnState = func(_ net.Conn, state http.ConnState) {
				if state == http.StateNew {
					accepted.Add(1)
				}
			}
			exchange := startServer(s)
			defer s.Close()
			c, stage, req := cacheTestPrepare(t, s.URL)
			u, ok := cacheFixtureURL(s.URL, req.Path, strings.Split(s.URL, ":")[0])
			if !ok {
				t.Fatal("invalid synthetic fixture URL")
			}
			var fenced atomic.Bool
			atBoundary, release := make(chan struct{}), make(chan struct{})
			unblock := sync.OnceFunc(func() { close(release) })
			defer unblock()
			permit := func() bool {
				if checks.Add(1) == tc.check {
					close(atBoundary)
					<-release
				}
				return !fenced.Load()
			}
			reply := cacheTestDecode(t, c.start(req, strings.ToLower(req.ID), u, exchange, permit))
			if !reply.OK {
				t.Fatalf("start: %+v", reply)
			}
			select {
			case <-atBoundary:
			case <-time.After(5 * time.Second):
				t.Fatal("worker did not reach dispatch boundary")
			}
			fenced.Store(true)
			unblock()
			got := cacheTestStatus(t, c, true)
			s.Close()
			if got.State != "canceled" || got.Bytes != 0 || got.SHA256 != "" || gets.Load() != 0 || accepted.Load() != tc.connections {
				t.Fatalf("fenced worker status=%+v connections=%d GETs=%d", got, accepted.Load(), gets.Load())
			}
			cacheTestNoPayload(t, stage)
		})
	}
}

func TestCacheStagesExactAnonymousGET(t *testing.T) {
	var count atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		count.Add(1)
		if r.Method != "GET" || r.URL.Path != "/"+cacheTestPath || r.RequestURI != "/QA%20Playback/Tone%20Clock.m4a" ||
			r.Header.Get("Accept-Encoding") != "identity" || r.Header.Get("Authorization") != "" ||
			r.Header.Get("Cookie") != "" || r.Header.Get("Range") != "" || !r.Close {
			t.Errorf("unexpected HTTP request: %+v", r)
		}
		w.Header().Set("Content-Encoding", "identity")
		w.Header().Set("Content-Length", strconv.Itoa(len(cacheTestBody)))
		io.WriteString(w, cacheTestBody)
	}))
	defer server.Close()
	c, stage, req := cacheTestPrepare(t, server.URL)
	cacheTestStart(t, c, req)
	got := cacheTestStatus(t, c, true)
	if want := (cacheSnapshot{State: "staged", Bytes: req.Expected.Size, Total: req.Expected.Size, SHA256: req.Expected.SHA256}); got != want {
		t.Fatalf("status = %+v; want %+v", got, want)
	}
	if got := cacheTestCall(t, c, cacheRequest{Op: "cacheCancel", ID: strings.ToLower(cacheTestID)}); !got.OK || got.Data.State != "staged" {
		t.Fatalf("terminal ownership changed: %+v", got)
	}
	if got := cacheTestCall(t, c, req); got.OK || got.Code != "busy" {
		t.Fatalf("reused job ID: %+v", got)
	}
	payload := filepath.Join(stage, "payload")
	body, err := os.ReadFile(payload)
	if err != nil || string(body) != cacheTestBody || count.Load() != 1 {
		t.Fatalf("payload = %q, err = %v, requests = %d", body, err, count.Load())
	}
	if st, err := os.Lstat(payload); err != nil || !st.Mode().IsRegular() || st.Mode().Perm() != 0600 {
		t.Fatalf("payload mode = %v; err = %v", st, err)
	}
}

func TestCacheCancelsAndRemovesPartialFile(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Length", strconv.Itoa(len(cacheTestBody)))
		io.WriteString(w, cacheTestBody[:1])
		w.(http.Flusher).Flush()
		<-r.Context().Done()
	}))
	defer server.Close()
	c, stage, req := cacheTestPrepare(t, server.URL)
	cacheTestStart(t, c, req)
	defer c.call(`{"op":"cacheCancel","id":"` + cacheTestID + `"}`)
	if got := cacheTestStatus(t, c, false); got.Bytes != 1 || got.SHA256 != "" {
		t.Fatalf("partial progress = %+v", got)
	}
	otherID := "5fd6c2e7-7c54-42e4-b454-6aa714fb47da"
	other := req
	other.ID = otherID
	other.Dst = &spec{Kind: "local", Root: filepath.Join(filepath.Dir(stage), otherID)}
	if got := cacheTestCall(t, c, other); got.OK || got.Code != "busy" {
		t.Fatalf("concurrent start = %+v", got)
	}
	if got := cacheTestCall(t, c, cacheRequest{Op: "cacheCancel", ID: cacheTestID}); !got.OK || got.Data.State != "copying" {
		t.Fatalf("cancel = %+v", got)
	}
	if got := cacheTestStatus(t, c, true); got.State != "canceled" || got.SHA256 != "" || got.Bytes != 1 {
		t.Fatalf("terminal = %+v", got)
	}
	cacheTestNoPayload(t, stage)
}

func TestCacheRejectsResponseFraming(t *testing.T) {
	n := strconv.Itoa(len(cacheTestBody))
	base := "Content-Length: " + n + "\r\n"
	for _, tc := range []struct {
		name, status, headers, body, code string
		bytes                            int64
	}{
		{"redirect", "307 Temporary Redirect", "Location: /never-request\r\n" + base, cacheTestBody, "response", 0},
		{"range status", "206 Partial Content", base, cacheTestBody, "response", 0},
		{"range header", "200 OK", base + "Content-Range:\r\n", cacheTestBody, "response", 0},
		{"encoding", "200 OK", base + "Content-Encoding: gzip\r\n", cacheTestBody, "response", 0},
		{"duplicate encoding", "200 OK", base + "Content-Encoding: identity\r\nContent-Encoding: identity\r\n", cacheTestBody, "response", 0},
		{"unknown length", "200 OK", "", cacheTestBody, "size", 0},
		{"wrong length", "200 OK", "Content-Length: 1\r\n", cacheTestBody, "size", 0},
		{"noncanonical length", "200 OK", "Content-Length: 0" + n + "\r\n", cacheTestBody, "size", 0},
		{"duplicate length", "200 OK", base + base, cacheTestBody, "response", 0},
		{"folded length", "200 OK", "Content-Length:\r\n " + n + "\r\n", cacheTestBody, "response", 0},
		{"conflicting framing", "200 OK", base + "Transfer-Encoding: chunked\r\n", cacheTestBody, "response", 0},
		{"big header", "200 OK", base + "X-Fixture: " + strings.Repeat("x", cacheHeaderMax) + "\r\n", cacheTestBody, "response", 0},
		{"early EOF", "200 OK", base, cacheTestBody[:2], "size", 2},
		{"exceeds declared and hard bound", "200 OK", base, cacheTestBody + "extra", "size", int64(len(cacheTestBody))},
		{"digest", "200 OK", base, strings.Repeat("x", len(cacheTestBody)), "digest", int64(len(cacheTestBody))},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var count atomic.Int32
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				count.Add(1)
				conn, rw, err := w.(http.Hijacker).Hijack()
				if err != nil {
					t.Error(err)
					return
				}
				defer conn.Close()
				fmt.Fprintf(rw, "HTTP/1.1 %s\r\n%s\r\n%s", tc.status, tc.headers, tc.body)
				rw.Flush()
			}))
			defer srv.Close()
			c, stage, req := cacheTestPrepare(t, srv.URL)
			cacheTestStart(t, c, req)
			got := cacheTestStatus(t, c, true)
			if got.State != "failed" || got.Code != tc.code || got.Bytes != tc.bytes || got.SHA256 != "" || count.Load() != 1 {
				t.Fatalf("terminal = %+v, requests = %d", got, count.Load())
			}
			cacheTestNoPayload(t, stage)
		})
	}
}

func TestCacheRejectsInvalidStart(t *testing.T) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { calls.Add(1) }))
	defer srv.Close()
	for _, tc := range []struct {
		name   string
		change func(*cacheRequest)
	}{
		{"nil expected", func(r *cacheRequest) { r.Expected = nil }},
		{"zero expected", func(r *cacheRequest) { r.Expected.Size = 0 }},
		{"unknown expected", func(r *cacheRequest) { r.Expected.Size = -1 }},
		{"smaller bound", func(r *cacheRequest) { r.MaxBytes-- }},
		{"too large bound", func(r *cacheRequest) { r.MaxBytes = cacheByteLimit + 1 }},
		{"wrong digest size", func(r *cacheRequest) { r.Expected.SHA256 = "abc" }},
		{"invalid hex", func(r *cacheRequest) { r.Expected.SHA256 = strings.Repeat("G", 64) }},
		{"modtime", func(r *cacheRequest) { r.Expected.ModTime = "now" }},
		{"credentials", func(r *cacheRequest) { r.Spec.Pass = "do-not-leak" }},
		{"extra config", func(r *cacheRequest) { r.Spec.Endpoint = "extra" }},
		{"root override", func(r *cacheRequest) { r.Spec.Root = "elsewhere" }},
		{"alternate host field", func(r *cacheRequest) { r.Spec.Host = r.Spec.URL }},
		{"non-loopback", func(r *cacheRequest) { r.Spec.URL = "http://127.0.0.2:8080" }},
		{"localhost", func(r *cacheRequest) { r.Spec.URL = "http://localhost:8080" }},
		{"HTTPS", func(r *cacheRequest) { r.Spec.URL = "https" + strings.TrimPrefix(r.Spec.URL, "http") }},
		{"no explicit port", func(r *cacheRequest) { r.Spec.URL = "http://127.0.0.1" }},
		{"zero port", func(r *cacheRequest) { r.Spec.URL = "http://127.0.0.1:0" }},
		{"noncanonical port", func(r *cacheRequest) { r.Spec.URL = "http://127.0.0.1:00080" }},
		{"invalid port", func(r *cacheRequest) { r.Spec.URL = "http://127.0.0.1:65536" }},
		{"origin query", func(r *cacheRequest) { r.Spec.URL += "?" }},
		{"origin fragment", func(r *cacheRequest) { r.Spec.URL += "#" }},
		{"origin path", func(r *cacheRequest) { r.Spec.URL += "/DAV" }},
		{"userinfo", func(r *cacheRequest) { r.Spec.URL = strings.Replace(r.Spec.URL, "://", "://name@", 1) }},
		{"absolute media path", func(r *cacheRequest) { r.Path = "/" + r.Path }},
		{"path traversal", func(r *cacheRequest) { r.Path = "QA/../" + r.Path }},
		{"escaped slash", func(r *cacheRequest) { r.Path = "QA%2F" + r.Path }},
		{"escaped path query", func(r *cacheRequest) { r.Path = "QA?/" + r.Path }},
		{"unsupported extension", func(r *cacheRequest) { r.Path = "QA/Tone.mkv" }},
		{"invalid job ID", func(r *cacheRequest) { r.ID = "bad" }},
		{"different stage ID", func(r *cacheRequest) { r.Dst.Root = filepath.Join(filepath.Dir(r.Dst.Root), "5fd6c2e7-7c54-42e4-b454-6aa714fb47da") }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c, stage, req := cacheTestPrepare(t, srv.URL)
			tc.change(&req)
			if got := cacheTestCall(t, c, req); got.OK || got.Code != "invalid" {
				t.Fatalf("accepted invalid start: %+v", got)
			}
			cacheTestNoPayload(t, stage)
		})
	}
	c, _, req := cacheTestPrepare(t, srv.URL)
	body, err := json.Marshal(req)
	if err != nil {
		t.Fatal(err)
	}
	wire := strings.Replace(string(body), `"kind":"webdav"`, `"kind":"webdav","otherConfig":"not admitted"`, 1)
	if got := cacheTestDecode(t, c.call(wire)); got.OK || got.Code != "invalid" || calls.Load() != 0 {
		t.Fatalf("unknown config accepted: %+v, requests = %d", got, calls.Load())
	}
}

func TestCacheStageConfinement(t *testing.T) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { calls.Add(1) }))
	defer srv.Close()
	t.Run("different cache root", func(t *testing.T) {
		c, _, req := cacheTestPrepare(t, srv.URL)
		_, outside, _ := cacheTestPrepare(t, srv.URL)
		req.Dst.Root = outside
		if got := cacheTestCall(t, c, req); got.OK || got.Code != "stage" {
			t.Fatalf("cross-root start = %+v", got)
		}
		cacheTestNoPayload(t, outside)
	})
	for _, node := range []string{"Wharf", "OfflinePlayback", ".staging", cacheTestID, "payload"} {
		t.Run("symlink "+node, func(t *testing.T) {
			c, stage, req := cacheTestPrepare(t, srv.URL)
			p := stage
			if node == "payload" {
				p = filepath.Join(stage, node)
			} else {
				for filepath.Base(p) != node {
					p = filepath.Dir(p)
				}
				if err := os.RemoveAll(p); err != nil {
					t.Fatal(err)
				}
			}
			outside := filepath.Join(t.TempDir(), node)
			if node == "payload" {
				if err := os.WriteFile(outside, []byte("preserve me"), 0600); err != nil {
					t.Fatal(err)
				}
			} else if err := os.MkdirAll(filepath.Join(outside, strings.TrimPrefix(strings.TrimPrefix(stage, p), "/")), 0700); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(outside, p); err != nil {
				t.Fatal(err)
			}
			cacheTestStart(t, c, req)
			if got := cacheTestStatus(t, c, true); got.State != "failed" || got.Code != "stage" || got.Bytes != 0 {
				t.Fatalf("stage status = %+v", got)
			}
			if node == "payload" {
				if got, err := os.ReadFile(outside); err != nil || string(got) != "preserve me" {
					t.Fatalf("outside file changed: %q, %v", got, err)
				}
				if st, err := os.Lstat(p); err != nil || st.Mode()&os.ModeSymlink == 0 {
					t.Fatalf("preexisting leaf changed: %v, %v", st, err)
				}
			} else {
				cacheTestNoPayload(t, stage)
			}
		})
	}
	if calls.Load() != 0 {
		t.Fatalf("read fixture before verifying stage: %d requests", calls.Load())
	}
}

func TestCacheTimeoutAndRecordPruning(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Length", strconv.Itoa(len(cacheTestBody)))
		w.(http.Flusher).Flush()
		<-r.Context().Done()
	}))
	defer srv.Close()
	c, stage, req := cacheTestPrepare(t, srv.URL)
	u, valid := cacheSource(req)
	if !valid {
		t.Fatal("invalid test source")
	}
	base, _ := c.cacheDir()
	ctx, cancel := context.WithTimeout(context.Background(), 75*time.Millisecond)
	defer cancel()
	job := &cacheJob{data: cacheSnapshot{State: "waiting", Total: req.Expected.Size}, cancel: cancel}
	c.jobs = map[string]*cacheJob{strings.ToLower(cacheTestID): job}
	for i := range cacheRecords - 1 {
		c.jobs[strconv.Itoa(i)] = &cacheJob{finished: time.Now().Add(-time.Duration(i) * time.Second)}
	}
	c.mu.Lock()
	c.prune(time.Now(), true)
	c.mu.Unlock()
	if len(c.jobs) != cacheRecords-1 || c.jobs[strings.ToLower(cacheTestID)] != job || c.jobs[strconv.Itoa(cacheRecords-2)] != nil {
		t.Fatal("prune did not evict only the oldest terminal record")
	}
	go c.run(ctx, job, u, base, cacheTestID, *req.Expected, cacheWriteGET)
	if got := cacheTestStatus(t, c, true); got.State != "failed" || got.Code != "timeout" || got.SHA256 != "" {
		t.Fatalf("timeout status = %+v", got)
	}
	cacheTestNoPayload(t, stage)
	c.mu.Lock()
	c.prune(time.Now().Add(cacheRetention), false)
	c.mu.Unlock()
	if got := cacheTestCall(t, c, cacheRequest{Op: "cacheStatus", ID: cacheTestID}); got.OK || got.Code != "notfound" {
		t.Fatalf("expired status = %+v", got)
	}
}
