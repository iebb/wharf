package engine

import (
	"bytes"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"hash"
	"net/http"
	"slices"
	"strconv"
)

// Attached only to a direct signed-in M4A. Retain neither credentials nor
// fresh response buffers; transport and the new descriptor belong to Swift.
type musicRefill struct {
	host, authority, target string
	port                    int
	invalid                 bool
	snapshot                []byte
	blocks                  []musicBlock
	runs                    []*musicProofRun // large songs only, sorted and disjoint
	verified                int
	fresh                   hash.Hash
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
// intervals. Larger songs never retain a queue buffer.
func (r *musicRefill) observe(b musicBlock, size int64) bool {
	lo, hi := b.offset, b.offset+int64(len(b.data))
	if lo < 0 || hi < lo || hi > size {
		return false
	}
	if size > musicSnapshotLimit {
		return r.observeLarge(b)
	}
	if !r.matches(b) {
		return false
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

// At most 512 KiB of edge bytes, eight live SHA-256 states and one fresh
// state. Keep the first window for repeated probes and the most recent one
// for a seek that overlaps an abandoned range. The digest covers the entire
// run, including the middle that no longer has a byte-for-byte witness.
const (
	musicProofWindow = 32 << 10
	musicProofRuns   = 8
)

type musicProofRun struct {
	lo, hi     int64 // absolute [lo, hi), append only
	live       hash.Hash
	head, tail [musicProofWindow]byte
}

func (s *musicProofRun) extend(data []byte) {
	off := s.hi - s.lo
	s.live.Write(data)
	s.hi += int64(len(data))
	if off < musicProofWindow {
		copy(s.head[off:], data)
	}
	for len(data) > 0 {
		n := copy(s.tail[off%musicProofWindow:], data)
		off += int64(n)
		data = data[n:]
	}
}

// Return a contiguous piece of known bytes at pos, or nil if only a hash
// remains. A partial repeat of a hashed interior cannot be authenticated.
func (s *musicProofRun) edge(pos int64) []byte {
	off := pos - s.lo
	if off < musicProofWindow {
		return s.head[off:]
	}
	if pos >= s.hi-musicProofWindow {
		return s.tail[off%musicProofWindow:]
	}
	return nil
}

// Serialize under c.mu just like small-song overlap checks. Compare every
// duplicate before a claim is possible. Hash each new byte once, extending
// the preceding run only up to the next observed offset. Ambiguous repeats
// or exhausted metadata disable only the refill; the ordinary passive writer
// still has its own overlap checks. A known mismatch vetoes both.
func (r *musicRefill) observeLarge(b musicBlock) bool {
	end := b.offset + int64(len(b.data))
	i := 0
	for pos := b.offset; pos < end; {
		for i < len(r.runs) && r.runs[i].hi <= pos {
			i++
		}
		limit := end
		if i < len(r.runs) {
			s := r.runs[i]
			if s.lo <= pos {
				old := s.edge(pos)
				if len(old) == 0 {
					r.invalid = true
					return true
				}
				limit = min(end, s.hi, pos+int64(len(old)))
				if !bytes.Equal(old[:limit-pos], b.data[pos-b.offset:limit-b.offset]) {
					return false
				}
				pos = limit
				continue
			}
			limit = min(limit, s.lo)
		}
		if i == 0 || r.runs[i-1].hi != pos {
			if len(r.runs) >= musicProofRuns {
				r.invalid = true
				return true
			}
			r.runs = slices.Insert(r.runs, i, &musicProofRun{lo: pos, hi: pos, live: sha256.New()})
			i++
		}
		r.runs[i-1].extend(b.data[pos-b.offset : limit-b.offset])
		pos = limit
	}
	return true
}

// No GET can add evidence after claim. Walk the frozen runs once in order,
// skipping only gaps, regardless of how Swift split the whole response.
func (r *musicRefill) verifyChunk(chunk []byte) bool {
	if len(r.runs) == 0 {
		return r.matches(musicBlock{r.received, chunk})
	}
	end := r.received + int64(len(chunk))
	for r.verified < len(r.runs) {
		s := r.runs[r.verified]
		if end <= s.lo {
			break
		}
		lo, hi := max(r.received, s.lo), min(end, s.hi)
		if lo >= hi {
			return false
		}
		if r.fresh == nil {
			r.fresh = sha256.New()
		}
		r.fresh.Write(chunk[lo-r.received : hi-r.received])
		if hi < s.hi {
			break
		}
		if !bytes.Equal(r.fresh.Sum(nil), s.live.Sum(nil)) {
			return false
		}
		r.verified++
		r.fresh.Reset()
	}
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
	return c.interruptions > 0 && c.refill != nil && !c.refill.invalid && !c.sealed && !c.veto.Load() &&
		c.session.ctx.Err() == nil && (c.size <= musicSnapshotLimit || len(c.refill.runs) != 0)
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
			!r.verifyChunk(chunk) {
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
		if !c.claimed || !c.headers || !c.interrupted() || c.refill.received != c.size ||
			c.refill.verified != len(c.refill.runs) {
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
	if !musicRefillFields(h, nil) {
		return nil
	}
	return h
}
