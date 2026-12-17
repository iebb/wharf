package engine

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/rclone/rclone/backend/webdav"
	"github.com/rclone/rclone/fs"
	"golang.org/x/sys/unix"
)

const musicSample = "0123456789"

// Like net/http's fixed-length body, return EOF with the last bytes.
type musicExactBody struct{ *strings.Reader }

func (b musicExactBody) Read(p []byte) (int, error) {
	n, err := b.Reader.Read(p)
	if err == nil && b.Len() == 0 {
		err = io.EOF
	}
	return n, err
}

// Synthetic proof and body only. No network, credential lookup, trust store
// change, or production test switch. Drive the real loopback handler and fd.
func musicFixture(t *testing.T, change func(*http.Response)) (*streamSession, *int) {
	t.Helper()
	return musicFixtureFor(t, "a b.mp3", musicSample, change)
}

func musicFixtureFor(t *testing.T, name, sample string, change func(*http.Response)) (*streamSession, *int) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	s := &streamSession{token: t.Name(), size: int64(len(sample)), contentType: contentTypeFor(name), ctx: ctx, cancel: cancel}
	s.token = strings.ReplaceAll(s.token, "/", "-")
	s.music = musicSourceFor(spec{Kind: "webdav", URL: "https://dav.invalid/dav", Root: "music", User: "test", Pass: "test"}, name, &webdav.Object{})
	calls := 0
	s.music.open = func(ctx context.Context, observe func(*http.Response), options ...fs.OpenOption) (io.ReadCloser, error) {
		calls++
		req, _ := http.NewRequestWithContext(ctx, "GET", "https://dav.invalid/dav/music/"+url.PathEscape(name), nil)
		req.SetBasicAuth("test", "test")
		resp := &http.Response{Request: req, StatusCode: 200, ProtoMajor: 1, ProtoMinor: 1, Header: make(http.Header), TLS: &tls.ConnectionState{
			HandshakeComplete: true, Version: tls.VersionTLS13, VerifiedChains: [][]*x509.Certificate{{new(x509.Certificate)}},
		}}
		data := sample
		if len(options) > 0 {
			r := options[0].(*fs.RangeOption)
			req.Header.Set(r.Header())
			resp.StatusCode = 206
			resp.Header.Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", r.Start, r.End, s.size))
			data = data[r.Start : r.End+1]
		}
		resp.ContentLength = int64(len(data))
		resp.Header.Set("Content-Length", strconv.Itoa(len(data)))
		resp.Header.Set("Content-Type", s.contentType)
		resp.Header.Set("Cache-Control", "public")
		resp.Header.Set("ETag", `"v1"`)
		resp.Body = io.NopCloser(musicExactBody{strings.NewReader(data)})
		if change != nil {
			change(resp)
		}
		observe(resp)
		return resp.Body, nil
	}
	streamMu.Lock()
	streams[s.token] = s
	streamMu.Unlock()
	t.Cleanup(func() { streamClose(s.token) })
	return s, &calls
}

func musicFD(t *testing.T) (int, string) {
	t.Helper()
	file := filepath.Join(t.TempDir(), "stage")
	fd, err := unix.Open(file, unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_RDWR, 0600)
	if err != nil {
		t.Fatal("stage open failed")
	}
	return fd, file
}

func attachMusic(t *testing.T, s *streamSession) (*musicCapture, int, string) {
	t.Helper()
	fd, name := musicFD(t)
	if !MusicCaptureBegin(s.token, fd, s.size) {
		t.Fatal("did not attach")
	}
	// Join before TempDir cleanup removes the stage and before the next test.
	t.Cleanup(func() { MusicCaptureEnd(s.token) })
	return musicForID(s.token), fd, name
}

func checkMusicGET(t *testing.T, s *streamSession, header, want string) {
	t.Helper()
	r := httptest.NewRequest("GET", "http://127.0.0.1/"+s.token+"/song", nil)
	status := 200
	if header != "" {
		r.Header.Set("Range", header)
		status = 206
	}
	w := httptest.NewRecorder()
	serveStream(w, r)
	if w.Code != status || w.Body.String() != want || w.Header().Get("ETag") != "" || w.Header().Get("Cache-Control") != "no-store" {
		t.Fatal("capture changed the loopback response")
	}
}

func checkMusicStatus(t *testing.T, c *musicCapture, state string) {
	t.Helper()
	checkMusicPayloadStatus(t, c, state, musicSample)
}

func checkMusicPayloadStatus(t *testing.T, c *musicCapture, state, sample string) musicStatus {
	t.Helper()
	if state != "pending" {
		select {
		case <-c.done:
		case <-time.After(5 * time.Second):
			t.Fatal("worker did not close")
		}
	}
	var status musicStatus
	if err := json.Unmarshal([]byte(MusicCapturePoll(c.id)), &status); err != nil || status.State != state {
		t.Fatalf("want %s, got %s", state, status.State)
	}
	if state == "complete" {
		if status.Bytes != int64(len(sample)) || status.Digest != fmt.Sprintf("%x", sha256.Sum256([]byte(sample))) {
			t.Fatal("incorrect coverage or digest")
		}
	} else if status.Digest != "" {
		t.Fatal("published unverified digest")
	}
	return status
}

func TestStreamMusicCapturePassivePlayback(t *testing.T) {
	for _, mode := range []string{"whole", "ranges"} {
		t.Run(mode, func(t *testing.T) {
			s, opens := musicFixture(t, nil)
			c, fd, name := attachMusic(t, s)
			if mode == "whole" {
				checkMusicGET(t, s, "", musicSample)
			} else {
				checkMusicGET(t, s, "bytes=0-1", "01")
				checkMusicGET(t, s, "bytes=-3", "789")
				checkMusicGET(t, s, "bytes=0-4", "01234")
				checkMusicGET(t, s, "bytes=0-4", "01234")
				checkMusicStatus(t, c, "pending") // 15 bytes, 2 missing
				checkMusicGET(t, s, "bytes=3-7", "34567")
			}
			checkMusicStatus(t, c, "complete")
			if MusicCaptureCommit("wrong") || !MusicCaptureCommit(s.token) || MusicCaptureCommit(s.token) || musicForID(s.token) != nil {
				t.Fatal("commit must consume exactly one verified capture")
			}
			if err := unix.Fstat(fd, &unix.Stat_t{}); err != unix.EBADF {
				t.Fatal("published completion with writer open")
			}
			got, err := os.ReadFile(name)
			if err != nil || string(got) != musicSample || int64(*opens) != s.requests.Load() ||
				(mode == "ranges" && s.bytes.Load() != 20) || (mode == "whole" && s.bytes.Load() != 10) {
				t.Fatal("unexpected staged file, opens, or transfer count")
			}
		})
	}
}

func TestStreamMusicCaptureBufferedM4ATail(t *testing.T) {
	// AVPlayer's probe, full range and subsequent tail in the replay fixture.
	// Force the difficult ordering: the stage is already verified and closed.
	sample := strings.Repeat("0123456789abcdefg", 6000)[:99633]
	tag := fmt.Sprintf(`"%x"`, sha256.Sum256([]byte(sample)))
	for _, mode := range []string{"same", "replacement", "overlap", "no EOF", "abort"} {
		t.Run(mode, func(t *testing.T) {
			var c *musicCapture
			tail := sample[32768:]
			if mode == "overlap" {
				tail = tail[:len(tail)-1] + "X"
			}
			s, opens := musicFixtureFor(t, "Track.m4a", sample, func(r *http.Response) {
				r.Header.Set("ETag", tag)
				r.Header.Del("Cache-Control")
				if r.Header.Get("Content-Range") != "bytes 32768-99632/99633" {
					return
				}
				checkMusicStatus(t, c, "pending")
				if MusicCaptureCommit(c.id) {
					t.Fatal("committed while tail was still opening")
				}
				switch mode {
				case "replacement":
					r.Header.Set("ETag", `"v2"`)
				case "overlap":
					r.Body = io.NopCloser(musicExactBody{strings.NewReader(tail)})
				case "no EOF":
					r.Body = io.NopCloser(strings.NewReader(tail + "X"))
				case "abort":
					MusicCaptureEnd(c.id)
				}
			})
			c, _, file := attachMusic(t, s)
			checkMusicGET(t, s, "bytes=0-1", sample[:2])
			checkMusicGET(t, s, "bytes=0-99632", sample)
			checkMusicPayloadStatus(t, c, "complete", sample)
			checkMusicGET(t, s, "bytes=32768-99632", tail)
			if *opens != 3 || s.requests.Load() != 3 || s.ranged.Load() != 3 || s.bytes.Load() != 166500 {
				t.Fatal("unexpected source reads or playback accounting")
			}
			if mode != "same" {
				checkMusicStatus(t, c, "failed")
				if MusicCaptureCommit(c.id) {
					t.Fatal("committed after unverifiable tail")
				}
				return
			}
			checkMusicPayloadStatus(t, c, "complete", sample)
			if !MusicCaptureCommit(c.id) || MusicCaptureCommit(c.id) {
				t.Fatal("matching tail did not preserve exactly one commit")
			}
			if got, err := os.ReadFile(file); err != nil || string(got) != sample {
				t.Fatal("tail changed the stage")
			}
		})
	}
}

func TestStreamMusicCaptureRejectsUnprovenResponseWithoutAffectingPlayback(t *testing.T) {
	cases := map[string]func(*http.Response){
		"redirect":       func(r *http.Response) { r.Request.Response = &http.Response{} },
		"downgrade":      func(r *http.Response) { r.Request.URL.Scheme = "http" },
		"unverified":     func(r *http.Response) { r.TLS.VerifiedChains = nil },
		"object":         func(r *http.Response) { r.Request.URL.Path = "/other" },
		"auth":           func(r *http.Response) { r.Request.SetBasicAuth("other", "test") },
		"ambiguous auth": func(r *http.Response) { r.Request.Header.Add("Authorization", "second") },
		"cookie":         func(r *http.Response) { r.Header.Set("Set-Cookie", "a=b") },
		"no-store":       func(r *http.Response) { r.Header.Add("Cache-Control", "No-Store") },
		"max age":        func(r *http.Response) { r.Header.Set("Cache-Control", "public, max-age=300") },
		"age":            func(r *http.Response) { r.Header.Set("Age", "60") },
		"trailer":        func(r *http.Response) { r.Header.Set("Trailer", "Cache-Control") },
		"unknown proto":  func(r *http.Response) { r.ProtoMajor = 0 },
		"no actual eof":  func(r *http.Response) { r.Body = io.NopCloser(strings.NewReader(musicSample + "extra")) },
		"restricted":     func(r *http.Response) { r.Header.Set("Cache-Control", "private, no-cache") },
		"revalidation":   func(r *http.Response) { r.Header.Set("Cache-Control", "must-revalidate") },
		"vary":           func(r *http.Response) { r.Header.Set("Vary", "*") },
		"etag absent":    func(r *http.Response) { r.Header.Del("ETag") },
		"etag weak":      func(r *http.Response) { r.Header.Set("ETag", `W/"weak"`) },
		"etag empty":     func(r *http.Response) { r.Header.Set("ETag", `""`) },
		"etag duplicate": func(r *http.Response) { r.Header.Add("ETag", `"other"`) },
		"etag invalid":   func(r *http.Response) { r.Header.Set("ETag", `"x", "y"`) },
		"length":         func(r *http.Response) { r.Header.Set("Content-Length", "9") },
		"unknown":        func(r *http.Response) { r.ContentLength = -1 },
		"encoded":        func(r *http.Response) { r.Header.Set("Content-Encoding", "gzip") },
		"inflated":       func(r *http.Response) { r.Uncompressed = true },
		"range":          func(r *http.Response) { r.Header.Set("Content-Range", "bytes 0-9/*") },
		"status":         func(r *http.Response) { r.StatusCode = 200 },
		"request":        func(r *http.Response) { r.Request.Header.Set("Range", "bytes=2-9") },
		"video":          func(r *http.Response) { r.Header.Set("Content-Type", "video/mp4") },
	}
	for name, change := range cases {
		t.Run(name, func(t *testing.T) {
			s, _ := musicFixture(t, change)
			c, _, _ := attachMusic(t, s)
			checkMusicGET(t, s, "bytes=0-9", musicSample)
			checkMusicStatus(t, c, "failed")
		})
	}
}

type musicFailedClose struct{ io.ReadCloser }

func (r musicFailedClose) Close() error {
	_ = r.ReadCloser.Close()
	return io.ErrClosedPipe
}

func TestStreamMusicReplayRefusals(t *testing.T) {
	t.Setenv("WHARF_REPLAY_PHASE", "capture")
	t.Setenv("SIMULATOR_UDID", "synthetic")
	t.Setenv("WHARF_REPLAY_DEVICE", "synthetic")
	for _, tc := range []struct {
		name string
		want musicRefusal
	}{
		{"missing EOF", proofNoEOF}, {"short body", proofBody}, {"close", proofClose},
		{"abort", proofAbort}, {"validator", proofValidator}, {"complete", ""}, {"outside replay", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if tc.name == "outside replay" {
				t.Setenv("WHARF_REPLAY_PHASE", "")
			}
			want := musicSample
			if tc.want == proofBody {
				want = musicSample[:5]
			}
			s, opens := musicFixture(t, func(r *http.Response) {
				if r.StatusCode != http.StatusOK {
					return // first probe closes cleanly
				}
				switch tc.name {
				case "missing EOF":
					r.Body = io.NopCloser(strings.NewReader(musicSample + "extra"))
				case "short body":
					r.Body = io.NopCloser(strings.NewReader(want))
				case "close":
					r.Body = musicFailedClose{r.Body}
				case "validator", "outside replay":
					r.Header.Del("ETag") // subsequent open failure must not replace the first reason
				}
			})
			c, _, _ := attachMusic(t, s)
			checkMusicGET(t, s, "bytes=0-1", "01")
			if tc.want == proofAbort {
				r := httptest.NewRequest("GET", "http://127.0.0.1/"+s.token+"/song", nil)
				serveStream(musicFailedWrite{httptest.NewRecorder()}, r)
			} else {
				checkMusicGET(t, s, "", want)
			}
			state := "failed"
			if tc.name == "complete" {
				state = "complete"
			}
			status := checkMusicPayloadStatus(t, c, state, musicSample)
			if *opens != 2 || s.bytes.Load() != int64(2+len(want)) {
				t.Fatal("diagnostics changed playback reads")
			}
			if tc.want == "" {
				if status.Rejection != nil {
					t.Fatal("unexpected refusal diagnostics")
				}
			} else if status.Rejection == nil || *status.Rejection != (musicRejection{tc.want, 2, 1}) {
				t.Fatal("incorrect first refusal or clean proof count")
			}
		})
	}
}

func TestStreamMusicCaptureRejectsReplacementAndShortRead(t *testing.T) {
	for _, mode := range []string{"etag", "overlap", "short", "purge"} {
		t.Run(mode, func(t *testing.T) {
			second := false
			s, _ := musicFixture(t, func(r *http.Response) {
				if second {
					switch mode {
					case "etag":
						r.Header.Set("ETag", `"v2"`)
					case "overlap":
						r.Body = io.NopCloser(musicExactBody{strings.NewReader("X56789")})
					case "short":
						r.Body = io.NopCloser(strings.NewReader("45678"))
					}
				}
			})
			c, _, name := attachMusic(t, s)
			checkMusicGET(t, s, "bytes=0-4", "01234")
			second = true
			if mode == "purge" && os.Remove(name) != nil {
				t.Fatal("unlink failed")
			}
			want := map[string]string{"etag": "456789", "overlap": "X56789", "short": "45678", "purge": "456789"}
			checkMusicGET(t, s, "bytes=4-9", want[mode])
			checkMusicStatus(t, c, "failed")
		})
	}
}

func TestStreamMusicAttachmentAdmissionAndOwnership(t *testing.T) {
	for _, mode := range []string{"id", "size", "limit", "empty", "late", "nonempty", "permissions", "link", "wrong access", "not webdav", "duplicate"} {
		t.Run(mode, func(t *testing.T) {
			s, _ := musicFixture(t, nil)
			id, size := s.token, s.size
			fd, name := musicFD(t)
			switch mode {
			case "id":
				id = "unknown"
			case "size":
				size++
			case "limit":
				size = musicSizeLimit + 1
				s.size = size
			case "empty":
				size, s.size = 0, 0
			case "late":
				s.requests.Add(1)
			case "nonempty":
				if unix.Ftruncate(fd, 1) != nil {
					t.Fatal("truncate failed")
				}
			case "permissions":
				if os.Chmod(name, 0644) != nil {
					t.Fatal("chmod failed")
				}
			case "link":
				if os.Link(name, name+".other") != nil {
					t.Fatal("hard link failed")
				}
			case "wrong access":
				_ = unix.Close(fd)
				var err error
				fd, err = unix.Open(name, unix.O_WRONLY, 0)
				if err != nil {
					t.Fatal("open failed")
				}
			case "not webdav":
				s.music = nil
			case "duplicate":
				attachMusic(t, s)
			}
			if MusicCaptureBegin(id, fd, size) || unix.Fstat(fd, &unix.Stat_t{}) != unix.EBADF {
				t.Fatal("admitted invalid attachment or leaked descriptor")
			}
		})
	}
	if strings.Contains(Call(`{"op":"musicCaptureBegin","descriptor":3,"path":"unused"}`), `"ok":true`) {
		t.Fatal("generic bridge admitted capture")
	}
}

type musicReplacement struct{ fs.Object }

func (musicReplacement) Open(context.Context, ...fs.OpenOption) (io.ReadCloser, error) {
	return io.NopCloser(strings.NewReader("abcdefghij")), nil
}

func TestStreamMusicCommitFencesLateGET(t *testing.T) {
	for _, phase := range []string{"verifying", "complete", "closed", "aborted"} {
		t.Run(phase, func(t *testing.T) {
			replaced := false
			s, _ := musicFixture(t, func(r *http.Response) {
				if replaced {
					r.Body = io.NopCloser(musicExactBody{strings.NewReader("abcdefghij")})
				}
			})
			s.obj = musicReplacement{}
			c, _, _ := attachMusic(t, s)
			if MusicCaptureCommit(s.token) {
				t.Fatal("committed before the first read")
			}
			if phase == "verifying" {
				// Hold the sealed-but-not-done state deterministically.
				c.mu.Lock()
				c.sealed = true
				c.snapshot = []byte(musicSample)
				c.tag = `"v1"`
				c.mu.Unlock()
			} else {
				checkMusicGET(t, s, "", musicSample)
				checkMusicStatus(t, c, "complete")
			}
			switch phase {
			case "closed":
				streamClose(s.token)
			case "aborted":
				MusicCaptureEnd(s.token)
			default:
				// A second, same-size object still plays normally but A must
				// no longer be eligible for publication, even after Poll.
				replaced = true
				checkMusicGET(t, s, "", "abcdefghij")
			}
			checkMusicStatus(t, c, "failed")
			if MusicCaptureCommit(s.token) {
				t.Fatal("committed invalidated snapshot")
			}
		})
	}
}

func TestStreamMusicEndDuringOpenPreservesPlayback(t *testing.T) {
	var id string
	s, opens := musicFixture(t, func(*http.Response) { MusicCaptureEnd(id) })
	id = s.token
	c, _, _ := attachMusic(t, s)
	checkMusicGET(t, s, "", musicSample)
	checkMusicStatus(t, c, "failed")
	if *opens != 1 || s.ctx.Err() != nil || s.bytes.Load() != s.size {
		t.Fatal("ending capture interfered with playback")
	}
}

func TestStreamMusicCloseDoesNotWaitForWorker(t *testing.T) {
	s, _ := musicFixture(t, nil)
	c, fd, _ := attachMusic(t, s)
	var next *streamSession
	func() {
		// Hold the worker at its final queue cleanup, before it signals done.
		c.mu.Lock()
		defer c.mu.Unlock()
		closed := make(chan struct{})
		go func() {
			streamClose(s.token)
			close(closed)
		}()
		select {
		case <-closed:
		case <-time.After(time.Second):
			t.Fatal("stream close waited for the worker")
		}
		if lookupStream(s.token) != nil || s.ctx.Err() == nil || c.ctx.Err() == nil ||
			musicForID(s.token) != c || MusicCaptureCommit(s.token) {
			t.Fatal("close did not fence the capture and retain its slot")
		}
		// Even a fresh session reusing the fixture token cannot attach yet.
		next, _ = musicFixture(t, nil)
		other, _ := musicFD(t)
		if MusicCaptureBegin(next.token, other, next.size) || unix.Fstat(other, &unix.Stat_t{}) != unix.EBADF {
			t.Fatal("admitted another writer or leaked its descriptor")
		}
	}()

	// Close alone must eventually release the slot, without an explicit End.
	deadline := time.After(5 * time.Second)
	for musicForID(s.token) != nil {
		select {
		case <-deadline:
			t.Fatal("close leaked the capture slot")
		default:
			runtime.Gosched()
		}
	}
	if unix.Fstat(fd, &unix.Stat_t{}) != unix.EBADF || MusicCaptureCommit(s.token) {
		t.Fatal("closed capture retained a writer or allowed publication")
	}
	fresh, _, _ := attachMusic(t, next)
	c.join() // a late join of the old capture must not clear the new slot
	if musicForID(next.token) != fresh {
		t.Fatal("stale cleanup detached the next capture")
	}
}

func TestStreamMusicEndRacingClose(t *testing.T) {
	s, _ := musicFixture(t, nil)
	c, fd, _ := attachMusic(t, s)
	_, inflight := lookupStreamRequest(s.token, http.MethodGet)
	checkMusicGET(t, s, "", musicSample)
	checkMusicStatus(t, c, "pending")
	closed := make(chan struct{})
	go func() {
		streamClose(s.token)
		close(closed)
	}()
	MusicCaptureEnd(s.token)
	if unix.Fstat(fd, &unix.Stat_t{}) != unix.EBADF {
		t.Fatal("End returned with writer open")
	}
	<-closed
	inflight.capture(0, []byte(musicSample)) // may return after End
	checkMusicStatus(t, c, "failed")
}

type musicFailedWrite struct{ *httptest.ResponseRecorder }

func (musicFailedWrite) Write(p []byte) (int, error) { return 0, io.ErrClosedPipe }

func TestStreamMusicPlayerWriteFailure(t *testing.T) {
	s, _ := musicFixture(t, nil)
	c, _, _ := attachMusic(t, s)
	r := httptest.NewRequest("GET", "http://127.0.0.1/"+s.token+"/song", nil)
	serveStream(musicFailedWrite{httptest.NewRecorder()}, r)
	checkMusicStatus(t, c, "failed")
	if s.bytes.Load() != s.size || s.code != "" {
		t.Fatal("player write failed but remote read accounting changed")
	}
}

func TestStreamMusicQueueDropDoesNotWaitForWorker(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	c := &musicCapture{ctx: ctx, cancel: cancel, queue: make(chan musicBlock, 1)}
	returned := make(chan struct{})
	go func() {
		c.capture(0, []byte("a"))
		c.capture(1, []byte("b"))
		close(returned)
	}()
	select {
	case <-returned:
		if ctx.Err() == nil || len(c.queue) != 1 {
			t.Fatal("dropped bytes without abandoning capture")
		}
	case <-time.After(time.Second):
		t.Fatal("playback waited on a full queue")
	}
}

func TestStreamMusicStageRejectsConflictingDuplicateDuringMutation(t *testing.T) {
	fd, _ := musicFD(t)
	defer unix.Close(fd)
	size := int64(len(musicSample))
	stage := musicStage{fd: fd, scratch: make([]byte, musicBlockSize), snapshot: make([]byte, size)}
	if !stage.store(musicBlock{0, []byte(musicSample)}, size) {
		t.Fatal("write failed")
	}
	conflict := []byte{musicSample[1] ^ 1}
	if n, err := unix.Pwrite(fd, conflict, 1); err != nil || n != 1 {
		t.Fatal("mutation failed")
	}
	if stage.store(musicBlock{1, conflict}, size) {
		t.Fatal("accepted a duplicate matching the modified stage but not the first response")
	}
}

func TestStreamMusicStageReadbackRejectsSnapshotMismatch(t *testing.T) {
	fd, _ := musicFD(t)
	stage := musicStage{fd: fd, scratch: make([]byte, musicBlockSize), snapshot: make([]byte, len(musicSample))}
	defer func() {
		if stage.fd >= 0 {
			_ = unix.Close(stage.fd)
		}
	}()
	if !stage.store(musicBlock{0, []byte(musicSample)}, int64(len(musicSample))) {
		t.Fatal("write failed")
	}
	stage.snapshot[0] ^= 1
	if stage.verify(context.Background()) != "" {
		t.Fatal("published digest for mismatched overlap evidence")
	}
}

func TestStreamMusicStageReadbackRejectsSameSizeMutation(t *testing.T) {
	fd, _ := musicFD(t)
	stage := musicStage{fd: fd, scratch: make([]byte, musicBlockSize)}
	defer func() {
		if stage.fd >= 0 {
			_ = unix.Close(stage.fd)
		}
	}()
	if !stage.store(musicBlock{0, []byte(musicSample)}, int64(len(musicSample))) {
		t.Fatal("write failed")
	}
	if _, err := unix.Pwrite(fd, []byte("X"), 1); err != nil {
		t.Fatal("mutation failed")
	}
	if stage.verify(context.Background()) != "" {
		t.Fatal("published bytes differing from the response")
	}
}
