package engine

import (
	"bytes"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"slices"
	"strconv"
)

// Attached only to a direct signed-in M4A. Retain neither credentials nor
// fresh response bytes; transport and the new descriptor belong to Swift.
type musicRefill struct {
	host, authority, target string
	port                    int
	invalid                 bool
	snapshot                []byte
	blocks                  []musicBlock
	bytes                   int
	received                int64
}

// Compare every matching transit byte, including dropped queue entries and
// later GETs made after the writer closed. Never read from the old stage.
func (r *musicRefill) matches(b musicBlock) bool {
	end := b.offset + int64(len(b.data))
	for _, old := range r.blocks {
		lo := max(old.offset, b.offset)
		hi := min(old.offset+int64(len(old.data)), end)
		if lo < hi && !bytes.Equal(old.data[lo-old.offset:hi-old.offset], b.data[lo-b.offset:hi-b.offset]) {
			return false
		}
	}
	return true
}

// Small songs use the existing passive snapshot with disjoint coverage
// intervals. For larger objects keep only a bounded set of immutable transit
// blocks; exceeding that budget rules out refill but not passive capture.
func (r *musicRefill) observe(b musicBlock, size int64) bool {
	lo, hi := b.offset, b.offset+int64(len(b.data))
	if lo < 0 || hi < lo || hi > size || !r.matches(b) {
		return false
	}
	if size > musicSnapshotLimit {
		// Keep sparse blocks in offset order. Repeated seeks entirely
		// covered by one or several matching blocks cost no extra space.
		pos, covered := 0, lo
		for _, old := range r.blocks {
			if old.offset > covered {
				break
			}
			if old.offset <= lo {
				pos++
			}
			covered = max(covered, old.offset+int64(len(old.data)))
			if covered >= hi {
				return true
			}
		}
		if len(r.blocks) >= 256 || r.bytes+cap(b.data) > musicSnapshotLimit {
			r.invalid = true
			return true
		}
		r.blocks = slices.Insert(r.blocks, pos, b)
		r.bytes += cap(b.data)
		return true
	}
	if r.snapshot == nil {
		r.snapshot = make([]byte, size)
	}
	copy(r.snapshot[lo:hi], b.data)
	kept := r.blocks[:0]
	for _, old := range r.blocks {
		end := old.offset + int64(len(old.data))
		if old.offset > hi || end < lo {
			kept = append(kept, old)
		} else {
			lo, hi = min(lo, old.offset), max(hi, end)
		}
	}
	if len(kept) >= 256 {
		return false
	}
	r.blocks = append(kept, musicBlock{lo, r.snapshot[lo:hi]})
	return true
}

// Retire only the interrupted GET. Other active and future GETs still have
// to prove their responses, including clean close or their own interruption.
func (c *musicCapture) interrupt(reason musicRefusal) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.refill == nil || c.refill.invalid || c.sealed || c.veto.Load() || c.session.ctx.Err() != nil {
		c.reject(reason)
		return
	}
	c.replay.note(reason)
	c.active--
	c.interruptions++
	c.cancel() // writer only; the session and the slot stay live
}

// Caller holds c.mu and has observed the writer's done fence.
func (c *musicCapture) interrupted() bool {
	return c.interruptions > 0 && c.refill != nil && !c.refill.invalid && !c.sealed && !c.veto.Load() && c.session.ctx.Err() == nil
}

// MusicVersion exposes only a hash of the exact quoted strong ETag. The
// caller scopes deduplication by owner, object and size, not by tag alone.
func MusicVersion(id string) string {
	var version string
	withFinishedMusic(id, func(c *musicCapture) bool {
		if !c.complete() && !c.interrupted() {
			return false
		}
		digest := sha256.Sum256([]byte(c.tag))
		version = hex.EncodeToString(digest[:])
		return true
	})
	return version
}

// Swift re-obtains the credential and enforces playback, time, Wi-Fi and TLS.
// Only the checked origin and the exact original authorization may be used.
// Marshal []byte directly for base64; never retain or log the returned plan.
func MusicRefillClaim(id, authorization string) string {
	var plan []byte
	withFinishedMusic(id, func(c *musicCapture) bool {
		if !c.interrupted() || c.claimed {
			return false
		}
		c.claimed = true
		if len(authorization) > 8192 {
			c.reject(proofValidator)
			return false
		}
		auth := sha256.Sum256([]byte(authorization))
		if subtle.ConstantTimeCompare(auth[:], c.session.music.auth[:]) != 1 {
			c.reject(proofValidator)
			return false
		}
		r := c.refill
		request := "GET " + r.target + " HTTP/1.1\r\nHost: " + r.authority +
			"\r\nAuthorization: " + authorization + "\r\nAccept-Encoding: identity\r\nIf-Match: " +
			c.tag + "\r\nConnection: close\r\n\r\n"
		plan, _ = json.Marshal(struct {
			Host    string `json:"host"`
			Port    int    `json:"port"`
			Request []byte `json:"request"`
		}{r.host, r.port, []byte(request)})
		return true
	})
	return string(plan)
}

func MusicRefillValid(id string) bool {
	return withFinishedMusic(id, func(c *musicCapture) bool {
		return c.claimed && c.interrupted()
	})
}

// MusicRefillHeaders validates one raw head from Swift's authenticated TLS
// connection. Never manufacture a transport response or take a second head.
func MusicRefillHeaders(id string, head []byte) bool {
	h := musicResponseHead(head)
	return withFinishedMusic(id, func(c *musicCapture) bool {
		if !c.claimed || !c.interrupted() {
			return false
		}
		if c.headers || h == nil || !musicHeader(h, "ETag", c.tag) ||
			!musicHeader(h, "Content-Length", strconv.FormatInt(c.size, 10)) ||
			!musicHeader(h, "Content-Range", "") || !c.session.music.cacheable(h) {
			c.reject(proofValidator)
			return false
		}
		c.headers = true
		return true
	})
}

const MusicRefillChunkLimit = musicSnapshotLimit

// Swift supplies the sole response in order. Borrow each chunk just for this
// comparison. Even with a matching validator, every overlap must agree.
func MusicRefillChunk(id string, chunk []byte) bool {
	return withFinishedMusic(id, func(c *musicCapture) bool {
		if !c.claimed || !c.interrupted() {
			return false
		}
		r := c.refill
		if !c.headers || len(chunk) == 0 || len(chunk) > MusicRefillChunkLimit || int64(len(chunk)) > c.size-r.received ||
			!r.matches(musicBlock{r.received, chunk}) {
			c.reject(proofDigest)
			return false
		}
		r.received += int64(len(chunk))
		return true
	})
}

// MusicRefillCommit consumes the slot after Swift has verified the one new
// file. It cannot authorize publication of the interrupted stage.
func MusicRefillCommit(id string) bool {
	return withFinishedMusic(id, func(c *musicCapture) bool {
		if !c.claimed || !c.headers || !c.interrupted() || c.refill.received != c.size {
			return false
		}
		musicSlot = nil
		return true
	})
}

const MusicRefillHeaderLimit = 32 << 10

// Parse raw framing before any library can coalesce identical length fields,
// unfold continuation lines, ignore transfer codings or tolerate a bare LF.
func musicResponseHead(head []byte) http.Header {
	if len(head) > MusicRefillHeaderLimit || !bytes.HasSuffix(head, []byte("\r\n\r\n")) {
		return nil
	}
	lines := bytes.Split(head[:len(head)-4], []byte("\r\n"))
	if len(lines) > 32 || !bytes.HasPrefix(lines[0], []byte("HTTP/1.1 200 ")) || !musicASCII(string(lines[0])) {
		return nil
	}
	h := make(http.Header)
	for _, line := range lines[1:] {
		name, value, ok := bytes.Cut(line, []byte(":"))
		key := http.CanonicalHeaderKey(string(name))
		if !ok || h[key] != nil {
			return nil
		}
		h[key] = []string{string(bytes.Trim(value, " "))}
	}
	if !musicRefillFields(h, false) {
		return nil
	}
	return h
}
