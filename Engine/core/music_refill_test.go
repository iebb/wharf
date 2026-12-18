package engine

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"

	"github.com/rclone/rclone/backend/webdav"
	"github.com/rclone/rclone/fs"
	"golang.org/x/sys/unix"
)

const musicWholeHead = "HTTP/1.1 200 OK\r\nContent-Type: audio/mp4\r\nContent-Length: 10\r\nETag: \"v1\"\r\nConnection: close\r\n\r\n"

func musicTestAuth() string {
	return "Basic " + base64.StdEncoding.EncodeToString([]byte("test:test"))
}

type musicCut struct{ cancel context.CancelFunc }

func (r musicCut) Read([]byte) (int, error) {
	if r.cancel != nil {
		r.cancel()
	}
	return 0, context.Canceled
}

func musicCutBody(prefix string, cancel context.CancelFunc) io.ReadCloser {
	return io.NopCloser(io.MultiReader(strings.NewReader(prefix), musicCut{cancel}))
}

func checkMusicCutGET(t *testing.T, s *streamSession, ctx context.Context, span, want string) {
	t.Helper()
	r := httptest.NewRequest("GET", "http://127.0.0.1/"+s.token+"/song", nil).WithContext(ctx)
	r.Header.Set("Range", span)
	w := httptest.NewRecorder()
	serveStream(w, r)
	if ctx.Err() != context.Canceled || w.Code != 206 || w.Body.String() != want {
		t.Fatal("expected player cancellation after partial response")
	}
}

func musicInterrupted(t *testing.T) (*streamSession, *musicCapture) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	s, _ := musicFixtureFor(t, "a b.m4a", musicSample, func(r *http.Response) {
		if r.Request.Header.Get("Range") == "bytes=0-9" {
			r.Body = musicCutBody("01234", cancel)
		}
	})
	c, _, _ := attachMusic(t, s)
	checkMusicCutGET(t, s, ctx, "bytes=0-9", "01234")
	status := checkMusicPayloadStatus(t, c, "failed", musicSample)
	if !status.Interrupted || status.Busy || MusicCaptureCommit(s.token) {
		t.Fatal("missing interrupted state or published the failed stage")
	}
	return s, c
}

func checkMusicNoRefill(t *testing.T, c *musicCapture) {
	t.Helper()
	status := checkMusicPayloadStatus(t, c, "failed", musicSample)
	if status.Interrupted || status.Busy || MusicVersion(c.id) != "" || MusicRefillClaim(c.id, musicTestAuth()) != "" ||
		MusicRefillValid(c.id) || MusicRefillHeaders(c.id, []byte(musicWholeHead)) || MusicRefillCommit(c.id) || MusicCaptureCommit(c.id) {
		t.Fatal("failed or retired capture admitted a refill")
	}
}

func TestStreamMusicRefillCanceledRange(t *testing.T) {
	// A clean probe and the observed player cancellation shape, before any
	// playback-time gate. No network, extra open or reuse of the old stage.
	sample := strings.Repeat("a", 99633)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	s, opens := musicFixtureFor(t, "a b.m4a", sample, func(r *http.Response) {
		r.Request.Header.Set("Depth", "0")
		r.Request.Header.Set("Referer", "https://dav.invalid/dav/")
		r.Request.Header.Set("User-Agent", "rclone/test")
		if r.ContentLength == int64(len(sample)) {
			r.Body = musicCutBody(sample[:49152], cancel)
		}
	})
	c, fd, file := attachMusic(t, s)
	checkMusicGET(t, s, "bytes=0-1", "aa")
	checkMusicCutGET(t, s, ctx, "bytes=0-", sample[:49152])
	status := checkMusicPayloadStatus(t, c, "failed", sample)
	if !status.Interrupted || status.Busy || ctx.Err() == nil || s.ctx.Err() != nil || s.bytes.Load() != 49154 ||
		unix.Fstat(fd, &unix.Stat_t{}) != unix.EBADF || os.Remove(file) != nil {
		t.Fatal("did not fence canceled writer independently of playback")
	}
	want := fmt.Sprintf("%x", sha256.Sum256([]byte(`"v1"`)))
	if MusicVersion(s.token) != want || MusicRefillValid(s.token) || MusicRefillCommit(s.token) || MusicCaptureCommit(s.token) {
		t.Fatal("bad version or premature commit")
	}
	var plan struct {
		Host    string
		Port    int
		Request []byte
	}
	data := MusicRefillClaim(s.token, musicTestAuth())
	if json.Unmarshal([]byte(data), &plan) != nil || plan.Host != "dav.invalid" || plan.Port != 443 ||
		string(plan.Request) != "GET /dav/music/a%20b.m4a HTTP/1.1\r\nHost: dav.invalid\r\nAuthorization: "+musicTestAuth()+
			"\r\nAccept-Encoding: identity\r\nIf-Match: \"v1\"\r\nConnection: close\r\n\r\n" {
		t.Fatal("claim was not the exact authorized conditional whole request")
	}
	head := strings.Replace(musicWholeHead, "Length: 10", "Length: 99633", 1)
	if !MusicRefillValid(s.token) || MusicRefillClaim(s.token, musicTestAuth()) != "" || MusicRefillCommit(s.token) ||
		!MusicRefillHeaders(s.token, []byte(head)) || !MusicRefillValid(s.token) || MusicRefillCommit(s.token) ||
		!MusicRefillChunk(s.token, []byte(sample[:1234])) || MusicRefillCommit(s.token) ||
		!MusicRefillChunk(s.token, []byte(sample[1234:])) || MusicRefillCommit("wrong") ||
		!MusicRefillCommit(s.token) || *opens != 2 || musicForID(s.token) != nil {
		t.Fatal("one-shot validation or publication fence failed")
	}
	checkMusicNoRefill(t, c)
}

func TestStreamMusicRefillPendingOrHealthy(t *testing.T) {
	s, _ := musicFixtureFor(t, "Track.m4a", musicSample, nil)
	c, _, _ := attachMusic(t, s)
	checkMusicGET(t, s, "bytes=0-1", "01")
	if MusicVersion(c.id) != "" || MusicRefillClaim(c.id, musicTestAuth()) != "" {
		t.Fatal("rescued healthy pending capture")
	}
	checkMusicGET(t, s, "bytes=2-9", "23456789")
	checkMusicStatus(t, c, "complete")
	if MusicVersion(c.id) != fmt.Sprintf("%x", sha256.Sum256([]byte(`"v1"`))) ||
		MusicRefillClaim(c.id, musicTestAuth()) != "" || !MusicCaptureCommit(c.id) {
		t.Fatal("healthy passive capture changed")
	}
}

func TestStreamMusicRefillWaitingAndLateConflicts(t *testing.T) {
	for _, mode := range []string{"same", "replaced", "overlap", "unproven", "no-store", "unknown", "ambiguous EOF"} {
		t.Run(mode, func(t *testing.T) {
			s, c := musicInterrupted(t)
			open := s.music.open
			s.music.open = func(ctx context.Context, observe func(*http.Response), opts ...fs.OpenOption) (io.ReadCloser, error) {
				status := checkMusicPayloadStatus(t, c, "failed", musicSample)
				if !status.Busy || !status.Interrupted || MusicRefillClaim(c.id, musicTestAuth()) != "" || MusicVersion(c.id) != "" {
					t.Fatal("claim allowed while a later request was opening")
				}
				return open(ctx, func(r *http.Response) {
					switch mode {
					case "replaced":
						r.Header.Set("ETag", `"v2"`)
					case "overlap":
						r.Body = io.NopCloser(musicExactBody{strings.NewReader("X56789")})
					case "unproven":
						return // no observation, e.g. the backend retried
					case "no-store":
						r.Header.Set("Cache-Control", "no-store")
					case "unknown":
						r.Header.Set("X-Unknown", "yes")
					case "ambiguous EOF":
						r.Body = io.NopCloser(strings.NewReader("456789"))
					}
					observe(r)
				}, opts...)
			}
			want := "456789"
			if mode == "overlap" {
				want = "X56789"
			}
			checkMusicGET(t, s, "bytes=4-9", want)
			if mode != "same" {
				checkMusicNoRefill(t, c)
			} else if MusicRefillClaim(c.id, musicTestAuth()) == "" {
				t.Fatal("matching overlap did not retire")
			}
		})
	}
}

func TestStreamMusicRefillAlreadyOpening(t *testing.T) {
	// The second open is still outstanding when the first range ends. It
	// must be observed even though the writer is now irrevocably finished.
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	var s *streamSession
	var c *musicCapture
	s, _ = musicFixtureFor(t, "Track.m4a", musicSample, func(r *http.Response) {
		if r.ContentLength == int64(len(musicSample)) {
			r.Body = musicCutBody("01234", cancel)
			return
		}
		checkMusicCutGET(t, s, ctx, "bytes=0-9", "01234")
		status := checkMusicPayloadStatus(t, c, "failed", musicSample)
		if !status.Interrupted || !status.Busy || MusicRefillClaim(c.id, musicTestAuth()) != "" {
			t.Fatal("claimed while another exchange was outstanding")
		}
		r.Header.Set("ETag", `"replacement"`)
	})
	c, _, _ = attachMusic(t, s)
	checkMusicGET(t, s, "bytes=5-9", "56789")
	checkMusicNoRefill(t, c)
}

func TestStreamMusicRefillLargeSparseProof(t *testing.T) {
	// A distant range on a large object does not require a large snapshot.
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	sample := strings.Repeat("a", musicSnapshotLimit) + musicSample
	s, _ := musicFixtureFor(t, "Track.m4a", sample, func(r *http.Response) {
		r.Body = musicCutBody("01234", cancel)
	})
	c, _, _ := attachMusic(t, s)
	checkMusicCutGET(t, s, ctx, "bytes=-10", "01234")
	checkMusicStatus(t, c, "failed")
	head := strings.Replace(musicWholeHead, "Length: 10", fmt.Sprintf("Length: %d", len(sample)), 1)
	if MusicRefillClaim(c.id, musicTestAuth()) == "" || !MusicRefillHeaders(c.id, []byte(head)) ||
		!MusicRefillChunk(c.id, []byte(sample[:musicSnapshotLimit])) || MusicRefillChunk(c.id, []byte("X123456789")) {
		t.Fatal("failed to compare sparse overlap beyond snapshot limit")
	}
	checkMusicNoRefill(t, c)
}

func TestStreamMusicRefillOverlapAndLength(t *testing.T) {
	for _, mode := range []string{"same", "first", "late", "overrun", "empty", "before headers"} {
		t.Run(mode, func(t *testing.T) {
			s, c := musicInterrupted(t)
			checkMusicGET(t, s, "bytes=8-9", "89")
			if MusicRefillClaim(c.id, musicTestAuth()) == "" || (mode != "before headers" && !MusicRefillHeaders(c.id, []byte(musicWholeHead))) {
				t.Fatal("claim failed")
			}
			body := musicSample
			switch mode {
			case "first":
				body = "0123X56789"
			case "late":
				body = "012345678X"
			case "overrun":
				body += "X"
			case "empty":
				body = ""
			}
			if mode == "same" {
				if !MusicRefillChunk(c.id, []byte(body[:4])) || MusicRefillCommit(c.id) ||
					!MusicRefillChunk(c.id, []byte(body[4:])) || !MusicRefillCommit(c.id) {
					t.Fatal("ordered chunks failed")
				}
			} else if MusicRefillChunk(c.id, []byte(body)) {
				t.Fatal("accepted unsafe fresh body")
			}
			checkMusicNoRefill(t, c)
		})
	}
}

type musicTruncated struct{}

func (musicTruncated) Read([]byte) (int, error) { return 0, io.ErrUnexpectedEOF }

func TestStreamMusicRefillOnlyProvenInterruptions(t *testing.T) {
	for _, mode := range []string{"whole", "mp3", "upstream cancellation", "truncated", "clean short", "no EOF", "closed badly", "trailer", "invalid auth", "invalid depth",
		"foreign referer", "rewritten referer", "credential referer", "weak", "no-store", "disk", "open", "write"} {
		t.Run(mode, func(t *testing.T) {
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			name := "Track.m4a"
			if mode == "mp3" {
				name = "Track.mp3"
			}
			s, _ := musicFixtureFor(t, name, musicSample, func(r *http.Response) {
				if mode == "write" {
					return
				}
				r.Body = musicCutBody("01234", cancel)
				switch mode {
				case "upstream cancellation":
					r.Body = musicCutBody("01234", nil)
				case "truncated":
					r.Body = io.NopCloser(io.MultiReader(strings.NewReader("01234"), musicTruncated{}))
				case "clean short":
					r.Body = io.NopCloser(strings.NewReader("01234"))
				case "no EOF":
					r.Body = io.NopCloser(strings.NewReader(musicSample))
				case "closed badly":
					r.Body = musicFailedClose{r.Body}
				case "trailer":
					r.Trailer = http.Header{"X-Test": {"invalid"}}
				case "invalid auth":
					r.Request.SetBasicAuth("wrong", "test")
				case "invalid depth":
					r.Request.Header.Set("Depth", "1")
				case "foreign referer":
					r.Request.Header.Set("Referer", "https://other.invalid/dav/")
				case "rewritten referer":
					r.Request.Header.Set("Referer", "https://dav.invalid/dav/music/")
				case "credential referer":
					r.Request.Header.Set("Referer", "https://user:test@dav.invalid/dav/")
				case "weak":
					r.Header.Set("ETag", `W/"v1"`)
				case "no-store":
					r.Header.Set("Cache-Control", "no-store")
				}
			})
			if mode == "open" {
				s.music.open = func(context.Context, func(*http.Response), ...fs.OpenOption) (io.ReadCloser, error) {
					return nil, context.Canceled
				}
			}
			c, _, file := attachMusic(t, s)
			if mode == "disk" && os.Remove(file) != nil {
				t.Fatal("unlink failed")
			}
			r := httptest.NewRequest("GET", "http://127.0.0.1/"+s.token+"/song", nil).WithContext(ctx)
			if mode != "whole" {
				r.Header.Set("Range", "bytes=0-")
			}
			if mode == "write" {
				serveStream(musicFailedWrite{httptest.NewRecorder()}, r)
				if !checkMusicPayloadStatus(t, c, "failed", musicSample).Interrupted {
					t.Fatal("player write interruption not recognized")
				}
				return
			}
			serveStream(httptest.NewRecorder(), r)
			checkMusicNoRefill(t, c)
		})
	}
}

func TestStreamMusicRefillClaimFences(t *testing.T) {
	for _, mode := range []string{"credential", "end", "close", "GET", "HEAD", "headers twice"} {
		t.Run(mode, func(t *testing.T) {
			s, c := musicInterrupted(t)
			if mode == "credential" {
				if MusicRefillClaim(c.id, "Basic wrong") != "" {
					t.Fatal("reused a different authorization")
				}
			} else {
				if MusicRefillClaim(c.id, musicTestAuth()) == "" || !MusicRefillHeaders(c.id, []byte(musicWholeHead)) ||
					!MusicRefillChunk(c.id, []byte(musicSample)) {
					t.Fatal("claim failed")
				}
				switch mode {
				case "end":
					MusicCaptureEnd(c.id)
				case "close":
					streamClose(c.id)
				case "GET":
					s.obj = musicReplacement{}
					checkMusicGET(t, s, "", "abcdefghij")
				case "HEAD":
					lookupStreamRequest(c.id, http.MethodHead)
				case "headers twice":
					if MusicRefillHeaders(c.id, []byte(musicWholeHead)) {
						t.Fatal("accepted a second response")
					}
				}
			}
			checkMusicNoRefill(t, c)
		})
	}
}

func TestStreamMusicRefillResponseFraming(t *testing.T) {
	for name, change := range map[string][2]string{
		"status":        {"200", "206"},
		"protocol":      {"1.1", "1.0"},
		"new version":   {`"v1"`, `"v2"`},
		"duplicate tag": {"ETag:", "etag: \"v1\"\r\nETag:"},
		"length":        {"Length: 10", "Length: 9"},
		"duplicate":     {"ETag:", "content-length: 10\r\nETag:"},
		"comma":         {"Length: 10", "Length: 10, 10"},
		"missing":       {"Content-Length: 10\r\n", ""},
		"coding":        {"ETag:", "Transfer-Encoding: chunked\r\nETag:"},
		"encoding":      {"ETag:", "Content-Encoding: gzip\r\nETag:"},
		"range":         {"ETag:", "Content-Range: bytes 0-9/10\r\nETag:"},
		"no-store":      {"ETag:", "Cache-Control: no-store\r\nETag:"},
		"unknown":       {"ETag:", "X-Unknown: test\r\nETag:"},
		"fold":          {"ETag:", " ETag:"},
		"control":       {"OK", "O\x00K"},
		"non-ASCII":     {"OK", "\xff"},
		"truncated":     {"\r\n\r\n", "\r\n"},
		"extra":         {"\r\n\r\n", "\r\n\r\nX"},
	} {
		t.Run(name, func(t *testing.T) {
			_, c := musicInterrupted(t)
			bad := strings.Replace(musicWholeHead, change[0], change[1], 1)
			if MusicRefillClaim(c.id, musicTestAuth()) == "" || MusicRefillHeaders(c.id, []byte(bad)) {
				t.Fatal("unsafe response head accepted or failed to claim")
			}
			checkMusicNoRefill(t, c)
		})
	}
}

func TestStreamMusicRefillOrigin(t *testing.T) {
	for _, origin := range []string{"http://dav.invalid", "https://user@dav.invalid", "https://127.1", "https://0177.0.0.1",
		"https://dav..invalid", "https://dav.invalid.", "https://dav.invalid:0443", "https://dav.invalid:0", "https://dav.invalid:65536",
		"https://dav.invalid/%2F", "https://dav.invalid/%250d", "https://dav.invalid/%0A", "https://dav.invalid/%2e%2e", "https://dav.invalid//"} {
		s := musicSourceFor(spec{Kind: "webdav", URL: origin, User: "test"}, "Track.m4a", &webdav.Object{})
		if s != nil && s.refillTarget() != nil {
			t.Fatal("ambiguous origin allowed")
		}
	}
	s := musicSourceFor(spec{Kind: "webdav", URL: "https://127.0.0.1:8443", User: "test"}, "Track.m4a", &webdav.Object{})
	if r := s.refillTarget(); r == nil || r.host != "127.0.0.1" || r.port != 8443 || r.authority != "127.0.0.1:8443" {
		t.Fatal("lost original authority")
	}
	for _, op := range []string{"musicVersion", "musicRefillClaim", "musicRefillValid", "musicRefillHeaders", "musicRefillCommit"} {
		if strings.Contains(Call(`{"op":"`+op+`"}`), `"ok":true`) {
			t.Fatal("generic bridge admitted native refill")
		}
	}
}
