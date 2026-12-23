package engine

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"

	"golang.org/x/sys/unix"
)

const (
	musicSizeLimit = 8_000_000_000
	musicBlockSize = 64 << 10
	musicQueueSize = 64
	// Bound the extra proof retained for small, fully buffered songs.
	musicSnapshotLimit = 1 << 20
)

// streamMu protects attachment. Retain the slot even after streamClose
// removes the stream. Concurrent End callers must join the same fd owner.
var musicSlot *musicCapture

// Only host-side capture tests collect refusal diagnostics.
// The observer never participates in a capture decision or retains a request.
type musicReplay struct {
	first atomic.Pointer[musicRefusal]
}

type musicRefusal string

const (
	proofNoEOF     musicRefusal = "proofnoeof"
	proofBody      musicRefusal = "proofbody"
	proofClose     musicRefusal = "proofclose"
	proofAbort     musicRefusal = "proofabort"
	proofOpen      musicRefusal = "proofopen"
	proofValidator musicRefusal = "proofvalidator"
	proofPressure  musicRefusal = "proofpressure"
	proofSealed    musicRefusal = "proofsealed"
	proofDisk      musicRefusal = "proofdisk"
	proofDigest    musicRefusal = "proofdigest"
)

func (r *musicReplay) note(reason musicRefusal) {
	if r != nil && r.first.Load() == nil {
		first := reason
		r.first.CompareAndSwap(nil, &first)
	}
}

// Close and End must be able to veto without waiting for c.mu. Cancelling
// the writer alone is not a veto: one verified range may have been cut off.
func (c *musicCapture) reject(reason musicRefusal) {
	c.veto.Store(true)
	c.replay.note(reason)
	c.cancel()
}

type musicCapture struct {
	session *streamSession
	id      string
	size    int64
	ctx     context.Context
	cancel  context.CancelFunc
	queue   chan musicBlock
	done    chan struct{}
	bytes   atomic.Int64
	digest  string // published only via done, after closing the stage
	replay  *musicReplay
	veto    atomic.Bool

	// Never hold this mutex over disk, network, blocking sends, or a join.
	mu       sync.Mutex
	tag      string
	requests int
	active   int // open GETs, excluding already served queued markers
	inflight int // includes all markers not yet consumed by the worker
	sealed   bool
	snapshot []byte // immutable from seal through Commit/End, or nil for large files

	refill        *musicRefill // only for a canonical signed-in M4A
	interruptions int
	claimed       bool // writes also hold streamMu
	headers       bool
}

type musicBlock struct {
	offset int64
	data   []byte // nil marks a fully served and closed response
}

func musicFileOK(fd int, size int64) bool {
	var st unix.Stat_t
	return unix.Fstat(fd, &st) == nil && st.Mode&unix.S_IFMT == unix.S_IFREG &&
		st.Mode&07777 == 0600 && st.Nlink == 1 && int(st.Uid) == os.Geteuid() && st.Size == size
}

// MusicCaptureBegin consumes fd on every outcome. Only the dedicated native
// bridge can transfer ownership. No JSON request can nominate a file or fd.
func MusicCaptureBegin(id string, fd int, size int64) bool {
	if fd < 0 {
		return false
	}
	flags, err := unix.FcntlInt(uintptr(fd), unix.F_GETFL, 0)
	if err != nil || flags&unix.O_ACCMODE != unix.O_RDWR || flags&unix.O_APPEND != 0 ||
		size <= 0 || size > musicSizeLimit || !musicFileOK(fd, 0) {
		_ = unix.Close(fd)
		return false
	}
	var replay *musicReplay
	// GOOS is constant: neither iOS archive includes the test environment probe.
	if runtime.GOOS != "ios" && os.Getenv("WHARF_REPLAY_PHASE") == "capture" {
		if device := os.Getenv("SIMULATOR_UDID"); device != "" && strings.EqualFold(device, os.Getenv("WHARF_REPLAY_DEVICE")) {
			replay = &musicReplay{}
		}
	}
	streamMu.Lock()
	s := streams[id]
	if s == nil || s.music == nil || s.musicUsed || s.size != size || s.requests.Load() != 0 || musicSlot != nil {
		streamMu.Unlock()
		_ = unix.Close(fd)
		return false
	}
	ctx, cancel := context.WithCancel(context.Background())
	c := &musicCapture{
		session: s, id: id, size: size, ctx: ctx, cancel: cancel, replay: replay,
		refill: s.music.refillTarget(),
		queue:  make(chan musicBlock, musicQueueSize), done: make(chan struct{}),
	}
	s.musicUsed = true
	musicSlot = c
	streamMu.Unlock()
	go c.run(fd)
	return true
}

func musicForID(id string) *musicCapture {
	streamMu.Lock()
	defer streamMu.Unlock()
	if musicSlot != nil && musicSlot.id == id {
		return musicSlot
	}
	return nil
}

// GET registration, close and abort all take streamMu. No new reader can
// slip between a check and detach. Never wait for the writer here.
func withFinishedMusic(id string, action func(*musicCapture) bool) bool {
	streamMu.Lock()
	defer streamMu.Unlock()
	c := musicSlot
	if c == nil || c.id != id || streams[id] != c.session || c.session.ctx.Err() != nil {
		return false
	}
	select {
	case <-c.done:
	default:
		return false
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	return !c.veto.Load() && c.requests > 0 && c.active == 0 && c.tag != "" && action(c)
}

func (c *musicCapture) complete() bool {
	return c.sealed && c.inflight == 0 && c.ctx.Err() == nil && c.digest != "" && c.bytes.Load() == c.size
}

// MusicCaptureCommit is the passive publication fence. An unsuccessful
// caller must abort with End, which joins the writer even after failure.
func MusicCaptureCommit(id string) bool {
	return withFinishedMusic(id, func(c *musicCapture) bool {
		if !c.complete() {
			return false
		}
		musicSlot = nil
		c.cancel()
		return true
	})
}

func MusicCaptureEnd(id string) {
	streamMu.Lock()
	c := musicSlot
	if c == nil || c.id != id {
		streamMu.Unlock()
		return
	}
	c.reject(proofAbort)
	streamMu.Unlock()
	c.join()
}

// End must join the fd owner even if streamClose is already joining it.
// Only release this capture's slot, never a subsequent attachment.
func (c *musicCapture) join() {
	<-c.done
	c.mu.Lock()
	c.snapshot = nil
	c.refill = nil
	c.mu.Unlock()
	streamMu.Lock()
	if musicSlot == c {
		musicSlot = nil
	}
	streamMu.Unlock()
}

type musicRejection struct {
	Reason musicRefusal `json:"reason"`
	Reads  int          `json:"reads"`
	Clean  int          `json:"clean"`
}

type musicStatus struct {
	State       string          `json:"state"`
	Bytes       int64           `json:"bytes"`
	Digest      string          `json:"digest"`
	Interrupted bool            `json:"interrupted,omitempty"`
	Busy        bool            `json:"busy,omitempty"`
	Rejection   *musicRejection `json:"rejection,omitempty"`
}

func MusicCapturePoll(id string) string {
	status := musicStatus{State: "failed"}
	if c := musicForID(id); c != nil {
		status.Bytes = c.bytes.Load()
		select {
		case <-c.done:
			c.mu.Lock()
			if c.interrupted() && !c.claimed {
				status.Interrupted = true
				status.Busy = c.active != 0
			}
			if c.digest != "" && c.ctx.Err() == nil {
				if c.inflight == 0 {
					status = musicStatus{State: "complete", Bytes: c.size, Digest: c.digest}
				} else {
					status.State = "pending"
				}
			} else if c.replay != nil {
				if reason := c.replay.first.Load(); reason != nil {
					status.Rejection = &musicRejection{*reason, c.requests, c.requests - c.active - c.interruptions}
				}
			}
			c.mu.Unlock()
		default:
			status.State = "pending"
		}
	}
	data, _ := json.Marshal(status)
	return string(data)
}

// Called under streamMu at token lookup, before the remote open. A concurrent
// request must never let a duplicate finish while its own proof is pending.
func (s *streamSession) startMusicReadLocked() *musicCapture {
	c := musicSlot
	if c == nil || c.session != s {
		return nil
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	// AVPlayer can re-request the tail after buffering the whole song. A
	// sealed stage cannot be reopened: require independent overlap evidence
	// or abandon just the fill. Register before opening even for duplicates.
	if c.veto.Load() || (c.ctx.Err() != nil && c.interruptions == 0) {
		return nil
	}
	if c.requests >= 4096 || c.active >= 8 {
		c.reject(proofPressure)
		return nil
	}
	if c.sealed && int64(len(c.snapshot)) != c.size {
		c.reject(proofSealed)
		return nil
	}
	c.requests++
	c.active++
	c.inflight++
	return c
}

func (c *musicCapture) accept(tag string, refillOK bool) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if tag == "" || (c.tag != "" && tag != c.tag) {
		c.reject(proofValidator)
		return false
	}
	if c.veto.Load() {
		return false
	}
	if c.refill != nil && !refillOK {
		c.refill.invalid = true
		if c.interruptions != 0 {
			c.reject(proofValidator)
			return false
		}
	}
	c.tag = tag
	return true
}

// Never close queue: a late player read is allowed to outlive End. Serialize
// only the nonblocking offer against teardown, never against file operations.
func (c *musicCapture) offer(block musicBlock) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.veto.Load() {
		return false
	}
	if r := c.refill; r != nil && block.data != nil {
		if !r.observe(block, c.size) {
			c.reject(proofDigest)
			return false
		}
		if r.invalid && (c.interruptions != 0 || c.size > musicSnapshotLimit) {
			c.refill = nil
			if c.interruptions != 0 {
				c.reject(proofPressure)
				return false
			}
		}
	}
	if c.interruptions != 0 {
		if block.data == nil {
			c.active--
		}
		return true // validate only, never write to the failed stage
	}
	if c.ctx.Err() != nil {
		return false
	}
	if c.sealed {
		// No queued writer remains. Compare each bounded block in memory;
		// only serveStream's clean EOF/close marker can retire this GET.
		if block.data == nil {
			c.active--
			c.inflight--
			return true
		}
		end := block.offset + int64(len(block.data))
		if block.offset < 0 || end < block.offset || end > int64(len(c.snapshot)) ||
			!bytes.Equal(c.snapshot[block.offset:end], block.data) {
			c.reject(proofDigest)
			return false
		}
		return true
	}
	select {
	case c.queue <- block:
		if block.data == nil {
			c.active--
		}
		return true
	default:
		c.reject(proofPressure)
		return false
	}
}

func (c *musicCapture) capture(offset int64, p []byte) {
	for len(p) > 0 && !c.veto.Load() {
		n := min(len(p), musicBlockSize)
		if !c.offer(musicBlock{offset: offset, data: append([]byte(nil), p[:n]...)}) {
			return
		}
		offset += int64(n)
		p = p[n:]
	}
}

func (c *musicCapture) run(fd int) {
	defer close(c.done)
	stage := musicStage{fd: fd, scratch: make([]byte, musicBlockSize), replay: c.replay}
	// A refill candidate builds the same bounded snapshot from transit in
	// offer, not a second copy on the disk worker. It freezes at seal.
	c.mu.Lock()
	if c.size <= musicSnapshotLimit && c.refill == nil {
		stage.snapshot = make([]byte, c.size)
	}
	c.mu.Unlock()
	defer func() {
		if stage.fd >= 0 && !c.veto.Load() && c.ctx.Err() != nil && stage.readback(c.session.ctx, true) == "" {
			c.reject(proofDisk)
		}
		if stage.fd >= 0 && unix.Close(stage.fd) != nil {
			c.reject(proofDisk)
		}
		if c.digest == "" {
			c.cancel()
		}
		c.mu.Lock()
		c.queue = nil // release every discarded buffer before End returns
		c.mu.Unlock()
	}()
	for c.ctx.Err() == nil {
		select {
		case <-c.ctx.Done():
			return
		case block := <-c.queue:
			if block.data != nil {
				if !stage.store(block, c.size) {
					c.reject(proofDisk)
					return
				}
				c.bytes.Store(stage.covered)
				continue
			}
			c.mu.Lock()
			c.inflight--
			seal := c.inflight == 0 && stage.covered == c.size
			if seal {
				c.sealed = true
				if c.refill != nil {
					stage.snapshot = c.refill.snapshot
				}
				c.snapshot = stage.snapshot
				c.refill = nil
			}
			c.mu.Unlock()
			if seal {
				c.digest = stage.verify(c.ctx)
				return
			}
		}
	}
}
