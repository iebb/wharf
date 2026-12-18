package engine

import (
	"context"
	"crypto/sha256"
	"fmt"
	"io"
	"net/http"
	"strings"
	"testing"
)

func musicLargeSample() string {
	const size = 2 << 20
	var b strings.Builder
	b.Grow(size)
	// M4A file type followed by an mdat box extending to EOF.
	b.WriteString("\x00\x00\x00\x18ftypM4A \x00\x00\x00\x00M4A isom\x00\x00\x00\x00mdat")
	for i := b.Len(); i < size; i++ {
		b.WriteByte(byte(i ^ (i >> 8) ^ (i >> 16)))
	}
	return b.String()
}

type musicLargeTailBody struct {
	io.ReadCloser
	atEOF func()
}

func (b musicLargeTailBody) Read(p []byte) (int, error) {
	n, err := b.ReadCloser.Read(p)
	if err == io.EOF {
		b.atEOF() // still inside the player's last read, before close
	}
	return n, err
}

func musicLargeBuffered(t *testing.T, sample, abandoned, field, value string) *musicCapture {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	var c *musicCapture
	tail := sample[32768:]
	atEOF := false
	s, opens := musicFixtureFor(t, "Track.m4a", sample, func(r *http.Response) {
		switch r.ContentLength {
		case int64(len(sample)):
			r.Body = musicCutBody(abandoned, cancel)
		case int64(len(tail)):
			if field != "" {
				r.Header.Set(field, value)
			}
			r.Body = musicLargeTailBody{r.Body, func() {
				atEOF = true
				if MusicRefillClaim(c.id, musicTestAuth()) != "" || MusicVersion(c.id) != "" {
					t.Fatal("refill available during the player's tail read")
				}
			}}
		}
	})
	c, _, _ = attachMusic(t, s)
	checkMusicGET(t, s, "bytes=0-1", sample[:2])
	checkMusicCutGET(t, s, ctx, "bytes=0-", abandoned)
	status := checkMusicPayloadStatus(t, c, "failed", sample)
	if !status.Interrupted || status.Busy || MusicCaptureCommit(c.id) {
		t.Fatal("player cancellation did not retire the interrupted writer")
	}
	checkMusicGET(t, s, "bytes=32768-", tail)
	if !atEOF || s.ctx.Err() != nil || s.bytes.Load() != int64(2+49152+len(tail)) {
		t.Fatal("player did not receive the full overlapping tail")
	}
	t.Cleanup(func() {
		if *opens != 3 || s.requests.Load() != 3 || s.ranged.Load() != 3 {
			t.Error("expected only the player's three range opens")
		}
	})
	return c
}

func TestStreamMusicRefillLargeBufferedBody(t *testing.T) {
	sample := musicLargeSample()
	version := fmt.Sprintf("%x", sha256.Sum256([]byte(`"v1"`)))
	head := strings.Replace(musicWholeHead, "Length: 10", fmt.Sprintf("Length: %d", len(sample)), 1)
	for _, tc := range []struct {
		name string
		flip int
	}{
		{"matching", -1}, {"near start", 137}, {"inside overlap", 40961},
		{"digest-only interior", len(sample)/2 + 5}, {"near end", len(sample) - 17},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c := musicLargeBuffered(t, sample, sample[:49152], "", "")
			status := checkMusicPayloadStatus(t, c, "failed", sample)
			if !status.Interrupted || status.Busy || MusicVersion(c.id) != version || MusicCaptureCommit(c.id) {
				t.Fatal("lost interrupted version after clean tail")
			}
			if MusicRefillClaim(c.id, musicTestAuth()) == "" || MusicRefillClaim(c.id, musicTestAuth()) != "" ||
				!MusicRefillValid(c.id) || !MusicRefillHeaders(c.id, []byte(head)) {
				t.Fatal("expected one authorized refill with the original strong tag")
			}
			// Reuse a buffer with different boundaries from the player reads.
			chunk := make([]byte, 31<<10)
			for lo := 0; lo < len(sample); lo += len(chunk) {
				n := copy(chunk, sample[lo:])
				if lo+n == len(sample) && MusicRefillCommit(c.id) {
					t.Fatal("committed before the last chunk")
				}
				if tc.flip >= lo && tc.flip < lo+n {
					chunk[tc.flip-lo] ^= 1
				}
				if !MusicRefillChunk(c.id, chunk[:n]) {
					if tc.flip < 0 || tc.flip >= lo+n {
						t.Fatalf("rejected matching body at offset %d", lo)
					}
					checkMusicNoRefill(t, c)
					return
				}
			}
			if MusicRefillCommit(c.id) != (tc.flip < 0) {
				t.Fatal("only a byte-identical refill may commit")
			}
			checkMusicNoRefill(t, c)
		})
	}
}

// The tag and the final object match, but a prior range gave the listener
// a different byte in the overlap. No fresh request may be authorized.
func TestStreamMusicRefillLargeBufferedPlaybackConflict(t *testing.T) {
	sample := musicLargeSample()
	abandoned := []byte(sample[:49152])
	abandoned[40961] ^= 1
	c := musicLargeBuffered(t, sample, string(abandoned), "", "")
	checkMusicNoRefill(t, c)
}

func TestStreamMusicRefillLargeBufferedTailPolicy(t *testing.T) {
	sample := musicLargeSample()
	for _, tc := range []struct{ field, value string }{
		{"ETag", `"v2"`}, {"Cache-Control", "no-store"},
	} {
		t.Run(tc.field, func(t *testing.T) {
			c := musicLargeBuffered(t, sample, sample[:49152], tc.field, tc.value)
			checkMusicNoRefill(t, c)
		})
	}
}
