package engine

// Loopback range bridge for playback. AVPlayer reads remote files through
// http://127.0.0.1:<random port>/<token>/<file name>. The listener binds the
// IPv4 loopback address only, each opened file gets its own unguessable
// token, and the URL never carries a server address, user name, password or
// key. Requests are answered from rclone's ranged reads, so only the bytes the
// player asks for are fetched from the remote.

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"path"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/rclone/rclone/fs"
)

type streamSession struct {
	token       string
	obj         fs.Object
	music       *musicSource
	musicUsed   bool // streamMu
	size        int64
	contentType string
	secrets     []string
	ctx         context.Context
	cancel      context.CancelFunc
	bytes       atomic.Int64
	requests    atomic.Int64
	ranged      atomic.Int64
	mu          sync.Mutex
	code        string
	errText     string
}

var (
	streamMu       sync.Mutex
	streamListener net.Listener
	streamServer   *http.Server
	streams        = map[string]*streamSession{}
	errBadRange    = errors.New("unsatisfiable range")
)

// byteRange is an inclusive byte span.
type byteRange struct {
	start, end int64
}

func (r byteRange) length() int64 { return r.end - r.start + 1 }

// parseRange reads a single "bytes=" range against a known size. ok is false
// when there is no Range header. Multiple ranges and malformed or
// unsatisfiable ranges return errBadRange; the player only sends single ranges.
func parseRange(header string, size int64) (r byteRange, ok bool, err error) {
	header = strings.TrimSpace(header)
	if header == "" {
		return byteRange{}, false, nil
	}
	const prefix = "bytes="
	if !strings.HasPrefix(header, prefix) || size <= 0 {
		return byteRange{}, true, errBadRange
	}
	spec := strings.TrimSpace(header[len(prefix):])
	if spec == "" || strings.Contains(spec, ",") {
		return byteRange{}, true, errBadRange
	}
	dash := strings.IndexByte(spec, '-')
	if dash < 0 {
		return byteRange{}, true, errBadRange
	}
	first, last := strings.TrimSpace(spec[:dash]), strings.TrimSpace(spec[dash+1:])
	if first == "" {
		// Suffix range: the final n bytes.
		n, convErr := strconv.ParseInt(last, 10, 64)
		if convErr != nil || n <= 0 {
			return byteRange{}, true, errBadRange
		}
		if n > size {
			n = size
		}
		return byteRange{start: size - n, end: size - 1}, true, nil
	}
	start, convErr := strconv.ParseInt(first, 10, 64)
	if convErr != nil || start < 0 || start >= size {
		return byteRange{}, true, errBadRange
	}
	end := size - 1
	if last != "" {
		end, convErr = strconv.ParseInt(last, 10, 64)
		if convErr != nil || end < start {
			return byteRange{}, true, errBadRange
		}
		if end > size-1 {
			end = size - 1
		}
	}
	return byteRange{start: start, end: end}, true, nil
}

func newStreamToken() (string, error) {
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(raw), nil
}

func contentTypeFor(name string) string {
	switch strings.ToLower(path.Ext(name)) {
	case ".mp4", ".m4v":
		return "video/mp4"
	case ".mov", ".qt":
		return "video/quicktime"
	case ".3gp":
		return "video/3gpp"
	case ".m4a", ".m4b", ".alac":
		return "audio/mp4"
	case ".aac":
		return "audio/aac"
	case ".mp3":
		return "audio/mpeg"
	case ".wav":
		return "audio/wav"
	case ".aif", ".aiff", ".aifc":
		return "audio/aiff"
	case ".caf":
		return "audio/x-caf"
	case ".flac":
		return "audio/flac"
	case ".opus", ".ogg", ".oga":
		return "audio/ogg"
	case ".mkv":
		return "video/x-matroska"
	case ".webm":
		return "video/webm"
	case ".avi":
		return "video/x-msvideo"
	case ".jpg", ".jpeg":
		return "image/jpeg"
	case ".png":
		return "image/png"
	case ".gif":
		return "image/gif"
	case ".heic":
		return "image/heic"
	case ".webp":
		return "image/webp"
	default:
		return "application/octet-stream"
	}
}

// ensureStreamServer starts the loopback listener on a random port.
func ensureStreamServer() (int, error) {
	if streamListener != nil {
		return streamListener.Addr().(*net.TCPAddr).Port, nil
	}
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return 0, err
	}
	srv := &http.Server{
		Handler:           http.HandlerFunc(serveStream),
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       60 * time.Second,
		// Request lines contain the session token. Never log them.
		ErrorLog: log.New(io.Discard, "", 0),
	}
	streamListener = l
	streamServer = srv
	go func() { _ = srv.Serve(l) }()
	return l.Addr().(*net.TCPAddr).Port, nil
}

func streamOpen(req request) string {
	if req.Spec == nil {
		return fail("other", "missing location", nil)
	}
	remote, err := cleanRemote(req.Path)
	if err != nil || remote == "" {
		return fail("other", "Enter a name this location allows.", nil)
	}
	// The session context outlives this call: backends may keep it for the
	// connections they reuse while the player reads.
	ctx, cancel := context.WithCancel(context.Background())
	type opened struct {
		obj     fs.Object
		secrets []string
		err     error
	}
	done := make(chan opened, 1)
	go func() {
		f, secrets, openErr := openFs(ctx, *req.Spec)
		if openErr != nil {
			done <- opened{nil, secrets, openErr}
			return
		}
		obj, objErr := f.NewObject(ctx, remote)
		done <- opened{obj, secrets, objErr}
	}()
	var result opened
	select {
	case result = <-done:
	case <-time.After(30 * time.Second):
		cancel()
		return fail("timeout", "The server didn't respond.", nil)
	}
	if result.err != nil {
		cancel()
		code, msg := classify(result.err, result.secrets)
		return fail(code, msg, nil)
	}
	token, err := newStreamToken()
	if err != nil {
		cancel()
		return fail("other", "couldn't open the file", nil)
	}
	name := path.Base(remote)
	s := &streamSession{
		token:       token,
		obj:         result.obj,
		music:       musicSourceFor(*req.Spec, remote, result.obj),
		size:        result.obj.Size(),
		contentType: contentTypeFor(name),
		secrets:     result.secrets,
		ctx:         ctx,
		cancel:      cancel,
	}
	streamMu.Lock()
	port, err := ensureStreamServer()
	if err == nil {
		streams[token] = s
	}
	streamMu.Unlock()
	if err != nil {
		cancel()
		return fail("other", "couldn't start playback", nil)
	}
	return okData(map[string]any{
		"id":          token,
		"url":         fmt.Sprintf("http://127.0.0.1:%d/%s/%s", port, token, url.PathEscape(name)),
		"size":        s.size,
		"hasSize":     s.size >= 0,
		"seekable":    s.size > 0,
		"contentType": s.contentType,
	})
}

func streamStats(id string) string {
	s := lookupStream(id)
	if s == nil {
		return fail("notfound", "", nil)
	}
	s.mu.Lock()
	code, errText := s.code, s.errText
	s.mu.Unlock()
	return okData(map[string]any{
		"id":       id,
		"bytes":    s.bytes.Load(),
		"requests": s.requests.Load(),
		"ranged":   s.ranged.Load(),
		"size":     s.size,
		"hasSize":  s.size >= 0,
		"code":     code,
		"error":    errText,
	})
}

func streamClose(id string) string {
	streamMu.Lock()
	s := streams[id]
	var capture *musicCapture
	if s != nil && musicSlot != nil && musicSlot.id == id && musicSlot.session == s {
		capture = musicSlot
		capture.reject(proofAbort)
	}
	delete(streams, id)
	var srv *http.Server
	if len(streams) == 0 && streamServer != nil {
		// Nothing is playing: stop listening. The next file gets a new port.
		srv = streamServer
		streamServer = nil
		streamListener = nil
	}
	streamMu.Unlock()
	if s != nil {
		s.cancel()
	}
	if srv != nil {
		_ = srv.Close()
	}
	if capture != nil {
		// Don't hold up the next stream open on a pending disk operation.
		select {
		case <-capture.done:
			capture.join()
		default:
			go capture.join()
		}
	}
	return okData(map[string]any{})
}

// lookupStream compares the token in constant time against every open session.
func lookupStream(token string) *streamSession {
	s, _ := lookupStreamRequest(token, "")
	return s
}

// Lookup and register in one critical section with capture Begin/Commit/End.
func lookupStreamRequest(token, method string) (*streamSession, *musicCapture) {
	if token == "" {
		return nil, nil
	}
	streamMu.Lock()
	defer streamMu.Unlock()
	var found *streamSession
	for key, s := range streams {
		if len(key) == len(token) && subtle.ConstantTimeCompare([]byte(key), []byte(token)) == 1 {
			found = s
		}
	}
	var tap *musicCapture
	if found != nil && method != "" && musicSlot != nil && musicSlot.session == found && musicSlot.claimed {
		// Even a HEAD or invalid range after the handoff revokes publication.
		musicSlot.reject(proofAbort)
	}
	if found != nil && (method == http.MethodGet || method == http.MethodHead) {
		found.requests.Add(1)
		if method == http.MethodGet {
			tap = found.startMusicReadLocked()
		}
	}
	return found, tap
}

// countingReader counts bytes fetched from the remote and keeps the remote's
// own read error apart from a failed write to the player.
type countingReader struct {
	r      io.Reader
	n      *atomic.Int64
	err    error
	eof    bool
	tap    *musicCapture
	offset int64
}

func (c *countingReader) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	c.n.Add(int64(n))
	if c.tap != nil && n > 0 {
		c.tap.capture(c.offset, p[:n])
		c.offset += int64(n)
	}
	if err == io.EOF {
		c.eof = true
	} else if err != nil {
		c.err = err
	}
	return n, err
}

func (s *streamSession) record(err error) {
	if err == nil || errors.Is(err, context.Canceled) {
		return
	}
	code, msg := classify(err, s.secrets)
	s.mu.Lock()
	s.code, s.errText = code, msg
	s.mu.Unlock()
}

func serveStream(w http.ResponseWriter, r *http.Request) {
	h := w.Header()
	h.Set("Cache-Control", "no-store")
	// Only the loopback literal is accepted, which refuses DNS-rebound names.
	host := r.Host
	if hostOnly, _, err := net.SplitHostPort(host); err == nil {
		host = hostOnly
	}
	if host != "127.0.0.1" {
		http.Error(w, "", http.StatusForbidden)
		return
	}
	token, _, _ := strings.Cut(strings.TrimPrefix(r.URL.Path, "/"), "/")
	s, tap := lookupStreamRequest(token, r.Method)
	if s == nil {
		http.Error(w, "", http.StatusNotFound)
		return
	}
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		h.Set("Allow", "GET, HEAD")
		http.Error(w, "", http.StatusMethodNotAllowed)
		return
	}
	h.Set("Content-Type", s.contentType)
	if s.size > 0 {
		h.Set("Accept-Ranges", "bytes")
	}
	span, ranged, err := parseRange(r.Header.Get("Range"), s.size)
	if err != nil {
		if tap != nil {
			tap.reject(proofValidator)
		}
		h.Set("Content-Range", fmt.Sprintf("bytes */%d", s.size))
		http.Error(w, "", http.StatusRequestedRangeNotSatisfiable)
		return
	}
	status := http.StatusOK
	length := s.size
	var options []fs.OpenOption
	if ranged {
		s.ranged.Add(1)
		status = http.StatusPartialContent
		length = span.length()
		h.Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", span.start, span.end, s.size))
		options = append(options, &fs.RangeOption{Start: span.start, End: span.end})
	}
	if length >= 0 {
		h.Set("Content-Length", strconv.FormatInt(length, 10))
	}
	if r.Method == http.MethodHead {
		w.WriteHeader(status)
		return
	}
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	stop := context.AfterFunc(s.ctx, cancel)
	defer stop()
	if length == 0 {
		w.WriteHeader(status)
		return
	}
	var rc io.ReadCloser
	var proof *http.Response
	if tap == nil {
		rc, err = s.obj.Open(ctx, options...)
	} else {
		if !ranged {
			span = byteRange{0, length - 1}
		}
		rc, err = s.music.open(ctx, func(resp *http.Response) {
			if proof != nil {
				tap.reject(proofOpen)
				return
			}
			tag := s.music.validator(resp, span, ranged, s.size)
			if tap.accept(tag, tag != "" && s.music.ext == ".m4a" && s.music.refillExchange(resp, tag)) {
				proof = resp
			}
		}, options...)
		if err != nil || proof == nil {
			// accept already recorded a rejected validator, if observed.
			tap.reject(proofOpen)
			tap = nil
		} else if len(r.Header.Values("Range")) > 1 {
			tap.reject(proofValidator)
			tap = nil
		}
	}
	if err != nil {
		s.record(err)
		h.Del("Content-Range")
		h.Del("Content-Length")
		http.Error(w, "", http.StatusBadGateway)
		return
	}
	served, interrupted := false, false
	unserved := proofAbort
	defer func() {
		closeErr := rc.Close()
		if tap != nil {
			// Never count an aborted seek, short/error write, late trailer,
			// or a response whose body didn't close successfully.
			switch {
			case interrupted && closeErr == nil && len(proof.Trailer) == 0 && s.ctx.Err() == nil:
				tap.interrupt(unserved)
			case !served:
				tap.reject(unserved)
			case closeErr != nil:
				tap.reject(proofClose)
			case ctx.Err() != nil || s.ctx.Err() != nil:
				tap.reject(proofAbort)
			case len(proof.Trailer) != 0:
				tap.reject(proofValidator)
			default:
				tap.offer(musicBlock{})
			}
		}
	}()
	w.WriteHeader(status)
	counter := &countingReader{r: rc, n: &s.bytes, tap: tap, offset: span.start}
	var body io.Reader = counter
	if length > 0 {
		body = io.LimitReader(body, length)
	}
	written, copyErr := io.Copy(w, body)
	// LimitReader may synthesize EOF. Require the underlying transport's
	// own EOF alongside the last byte; never issue a probe or wait for it.
	served = copyErr == nil && counter.err == nil && counter.eof && written == length
	if !served && tap != nil {
		// Only a failed delivery of a validated 206 can interrupt capture.
		// Reject clean short bodies and an exact count without a real EOF,
		// even if the player also happened to cancel the request.
		read := counter.offset - span.start
		// A remote error alone (including a truncated or corrupt TLS body)
		// is not evidence that AVPlayer abandoned this range.
		playerCanceled := r.Context().Err() == context.Canceled &&
			(errors.Is(counter.err, context.Canceled) || errors.Is(counter.err, net.ErrClosed))
		writeFailed := counter.err == nil && copyErr != nil
		interrupted = ranged && (playerCanceled || writeFailed) && read > 0 && written < length &&
			((read < length && !counter.eof) || (read == length && counter.eof))
		switch {
		case counter.err != nil || (copyErr == nil && written != length):
			unserved = proofBody
		case copyErr == nil && !counter.eof:
			// Exactly the promised bytes, but EOF came only from LimitReader.
			unserved = proofNoEOF
		}
	}
	// A player that stops reading is normal during seeks; only remote read
	// failures are kept for the app to explain.
	if counter.err != nil && ctx.Err() == nil {
		s.record(counter.err)
	}
}
