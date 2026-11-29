package engine

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/sys/unix"
)

// This is not a WebDAV client. The Debug-only app admission layer binds a
// listed item, connection and configured URL to a trusted fixture digest.
// This worker independently checks the narrow transport and staging envelope.
const (
	cacheByteLimit  = 8_000_000_000
	cacheDeadline   = 5 * time.Minute
	cacheRetention  = 5 * time.Minute
	cacheRecords    = 32
	cacheHeaderMax  = 32 << 10
	cachePayload    = "payload"
	cacheStaging    = ".staging"
)

// Reuses the existing Swift wire fields without widening the ordinary request
// type. Reject unknown fields at this boundary, including in the specs.
type cacheRequest struct {
	Op       string       `json:"op"`
	Spec     *spec        `json:"spec"`
	Path     string       `json:"path"`
	Dst      *spec        `json:"dst"`
	ID       string       `json:"id"`
	MaxBytes int64        `json:"maxBytes"`
	Expected *fileVersion `json:"expected"`
}

type cacheSnapshot struct {
	State  string `json:"state"`
	Bytes  int64  `json:"bytes"`
	Total  int64  `json:"total"`
	SHA256 string `json:"sha256,omitempty"`
	Code   string `json:"code,omitempty"`
}

type cacheJob struct {
	data     cacheSnapshot
	cancel   context.CancelFunc // non-nil until all worker I/O is finished
	finished time.Time
}

type cacheJobs struct {
	mu       sync.Mutex
	jobs     map[string]*cacheJob
	cacheDir func() (string, error)
}

var offlinePlayback = cacheJobs{cacheDir: os.UserCacheDir}

// CallCacheStart is the only app entry for a fixture start. The permit remains
// live for the worker, even if a start reply is held or malformed.
func CallCacheStart(raw string, permit func() bool) string {
	var header struct{ Op string }
	if permit == nil || len(raw) > 8<<10 || json.Unmarshal([]byte(raw), &header) != nil {
		return fail("invalid", "", nil)
	}
	switch header.Op {
	case "cacheStart":
		return offlinePlayback.callWithPermit(raw, permit)
	case "cacheHTTPSFixtureStart":
		return offlinePlayback.callHTTPSFixture(raw, permit)
	default:
		return fail("denied", "", nil)
	}
}

func (c *cacheJobs) call(raw string) string { return c.callWithPermit(raw, nil) }

func (c *cacheJobs) callWithPermit(raw string, permit func() bool) string {
	var req cacheRequest
	dec := json.NewDecoder(strings.NewReader(raw))
	dec.DisallowUnknownFields()
	if len(raw) > 8<<10 || dec.Decode(&req) != nil || dec.Decode(new(any)) != io.EOF || !cacheUUID(req.ID) {
		return fail("invalid", "", nil)
	}
	id := strings.ToLower(req.ID)
	if req.Op != "cacheStart" {
		if (req.Op != "cacheStatus" && req.Op != "cacheCancel") || req.Spec != nil || req.Dst != nil || req.Expected != nil || req.Path != "" || req.MaxBytes != 0 {
			return fail("invalid", "", nil)
		}
		c.mu.Lock()
		defer c.mu.Unlock()
		c.prune(time.Now(), false)
		job := c.jobs[id]
		if job == nil {
			return fail("notfound", "", nil)
		}
		if req.Op == "cacheCancel" && job.cancel != nil {
			job.cancel()
		}
		return okData(job.data)
	}

	u, valid := cacheSource(req)
	if !valid {
		return fail("invalid", "", nil)
	}
	return c.start(req, id, u, cacheWriteGET, permit)
}

type cacheExchange func(context.Context, net.Conn, *http.Request) (net.Conn, string)

// Both workers share admission to the app-owned stage and the same job lock.
// The exchange is the only transport-specific part; it cannot publish a file.
func (c *cacheJobs) start(req cacheRequest, id string, u *url.URL, exchange cacheExchange, permit func() bool) string {
	if permit != nil && !permit() {
		return fail("canceled", "", nil)
	}
	if req.Dst == nil || *req.Dst != (spec{Kind: "local", Root: req.Dst.Root}) ||
		len(req.Dst.Root) > 2048 || !filepath.IsAbs(req.Dst.Root) || filepath.Clean(req.Dst.Root) != req.Dst.Root {
		return fail("invalid", "", nil)
	}
	stageName := filepath.Base(req.Dst.Root)
	if !cacheUUID(stageName) || strings.ToLower(stageName) != id {
		return fail("invalid", "", nil)
	}

	// Resolve only the platform cache parent (e.g. the iOS /var alias). No
	// request-provided path, or cache layout component, is ever resolved.
	base, err := c.cacheDir()
	if err != nil || !filepath.IsAbs(base) || filepath.Clean(base) != base || base == "/" {
		return fail("stage", "", nil)
	}
	parent, err := filepath.EvalSymlinks(filepath.Dir(base))
	if err != nil {
		return fail("stage", "", nil)
	}
	base = filepath.Join(parent, filepath.Base(base))
	if req.Dst.Root != filepath.Join(base, "Wharf", "OfflinePlayback", cacheStaging, stageName) {
		return fail("stage", "", nil)
	}

	c.mu.Lock()
	defer c.mu.Unlock()
	c.prune(time.Now(), false)
	for jobID, job := range c.jobs {
		if jobID == id || job.cancel != nil {
			return fail("busy", "", nil)
		}
	}
	c.prune(time.Now(), true)
	if c.jobs == nil {
		c.jobs = make(map[string]*cacheJob)
	}
	ctx, cancel := context.WithTimeout(context.Background(), cacheDeadline)
	job := &cacheJob{data: cacheSnapshot{State: "waiting", Total: req.Expected.Size}, cancel: cancel}
	c.jobs[id] = job
	var workerContext context.Context = ctx
	if permit != nil {
		workerContext = context.WithValue(ctx, cachePermitKey{}, permit)
	}
	go c.run(workerContext, job, u, base, stageName, *req.Expected, exchange)
	return okData(job.data)
}

// Caller holds mu. Drop only finished records, including when making room.
func (c *cacheJobs) prune(now time.Time, room bool) {
	var oldestID string
	var oldest time.Time
	for id, job := range c.jobs {
		if job.cancel != nil {
			continue
		}
		if now.Sub(job.finished) >= cacheRetention {
			delete(c.jobs, id)
		} else if oldestID == "" || job.finished.Before(oldest) {
			oldestID, oldest = id, job.finished
		}
	}
	if room && len(c.jobs) >= cacheRecords && oldestID != "" {
		delete(c.jobs, oldestID)
	}
}

func cacheUUID(s string) bool {
	if len(s) != 36 || (s != strings.ToLower(s) && s != strings.ToUpper(s)) {
		return false
	}
	for i, b := range []byte(strings.ToLower(s)) {
		if i == 8 || i == 13 || i == 18 || i == 23 {
			if b != '-' {
				return false
			}
		} else if !(b >= '0' && b <= '9' || b >= 'a' && b <= 'f') {
			return false
		}
	}
	return s != "00000000-0000-0000-0000-000000000000"
}

func cacheSource(req cacheRequest) (*url.URL, bool) {
	if req.Spec == nil || *req.Spec != (spec{Kind: "webdav", URL: req.Spec.URL}) ||
		req.Expected == nil || req.Expected.ModTime != "" || req.Expected.Size <= 0 ||
		req.MaxBytes < req.Expected.Size || req.MaxBytes > cacheByteLimit || !cacheValidDigest(req.Expected.SHA256) {
		return nil, false
	}
	return cacheFixtureURL(req.Spec.URL, req.Path, "http")
}

func cacheValidDigest(digest string) bool {
	if len(digest) != 64 || digest != strings.ToLower(digest) {
		return false
	}
	_, err := hex.DecodeString(digest)
	return err == nil
}

func cacheFixtureHost(origin, scheme string) (string, bool) {
	// Compare the whole original value. No empty queries, slash, credentials,
	// alternate host spellings, default ports or parser normalization.
	prefix := scheme + "://127.0.0.1:"
	if !strings.HasPrefix(origin, prefix) || len(origin) > len(prefix)+5 {
		return "", false
	}
	port, err := strconv.ParseUint(origin[len(prefix):], 10, 16)
	if err != nil || port == 0 || origin != prefix+strconv.FormatUint(port, 10) {
		return "", false
	}
	return origin[len(scheme)+3:], true
}

func cacheFixtureURL(origin, relativePath, scheme string) (*url.URL, bool) {
	host, valid := cacheFixtureHost(origin, scheme)
	if !valid || len(relativePath) > 512 {
		return nil, false
	}
	for _, component := range strings.Split(relativePath, "/") {
		if len(component) == 0 || len(component) > 255 || component[0] == '.' || component[0] == ' ' ||
			component[len(component)-1] == ' ' || component[len(component)-1] == '.' {
			return nil, false
		}
		for _, b := range []byte(component) {
			if !(b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' || b >= '0' && b <= '9' || strings.ContainsRune(" ._-", rune(b))) {
				return nil, false
			}
		}
	}
	ext := strings.ToLower(path.Ext(relativePath))
	if ext != ".m4a" && ext != ".mp4" {
		return nil, false
	}
	return &url.URL{Scheme: scheme, Host: host, Path: "/" + relativePath}, true
}

// The app creates the UUID stage in its private cache. Walk from a trusted
// anchor without following any symlink and pin the stage for all leaf I/O.
// Never create directories, access completed entries or reuse any payload.
func cacheOpenStage(base, name string) (int, error) {
	flags := unix.O_RDONLY | unix.O_DIRECTORY | unix.O_NOFOLLOW | unix.O_CLOEXEC
	fd, err := unix.Open("/", flags, 0)
	if err != nil {
		return -1, err
	}
	owned := []string{"Wharf", "OfflinePlayback", cacheStaging, name}
	parents := strings.Split(strings.TrimPrefix(base, "/"), "/")
	for i, part := range append(parents, owned...) {
		next, err := unix.Openat(fd, part, flags, 0)
		unix.Close(fd)
		if err != nil {
			return -1, err
		}
		fd = next
		if i >= len(parents) {
			var st unix.Stat_t
			if unix.Fstat(fd, &st) != nil || st.Uid != uint32(os.Geteuid()) || st.Mode&0077 != 0 {
				unix.Close(fd)
				return -1, errors.New("untrusted cache directory")
			}
		}
	}
	var payload unix.Stat_t
	if err := unix.Fstatat(fd, cachePayload, &payload, unix.AT_SYMLINK_NOFOLLOW); !errors.Is(err, unix.ENOENT) {
		unix.Close(fd)
		return -1, errors.New("stage not empty")
	}
	return fd, nil
}

func (c *cacheJobs) run(ctx context.Context, job *cacheJob, u *url.URL, base, stageName string, expected fileVersion, exchange cacheExchange) {
	fd, err := cacheOpenStage(base, stageName)
	created, code := false, "stage"
	if err == nil && ctx.Err() == nil {
		created, code = cacheCopy(ctx, fd, u, expected, func(n int64) {
			c.mu.Lock()
			job.data.State = "copying"
			job.data.Bytes += n
			c.mu.Unlock()
		}, exchange)
	}
	// Only the worker clears job.cancel; a concurrent cancel just calls it.
	defer job.cancel()
	state := "failed"
	deadline, _ := ctx.Deadline()
	switch {
	case ctx.Err() == context.Canceled || !cachePermitAllows(ctx):
		state, code = "canceled", ""
	case ctx.Err() == context.DeadlineExceeded || !time.Now().Before(deadline):
		code = "timeout"
	case code == "":
		state = "staged"
	}
	if fd >= 0 {
		if state != "staged" && created {
			if err := unix.Unlinkat(fd, cachePayload, 0); err != nil && !errors.Is(err, unix.ENOENT) {
				code = "cleanup" // App must remove the abandoned stage.
			}
		}
		unix.Close(fd)
	}
	// Stage I/O is complete before advertising a terminal result. A cancel
	// after cleanup/verification may still see "staged"; only Swift may publish
	// it, and there the reservation has already been fenced.
	c.mu.Lock()
	defer c.mu.Unlock()
	job.data.State, job.data.Code = state, code
	if state == "staged" {
		job.data.SHA256 = expected.SHA256
	}
	job.finished, job.cancel = time.Now(), nil
}

type cachePermitKey struct{}

func cachePermitAllows(ctx context.Context) bool {
	permit, _ := ctx.Value(cachePermitKey{}).(func() bool)
	return permit == nil || permit()
}

func cacheWriteGET(ctx context.Context, conn net.Conn, req *http.Request) (net.Conn, string) {
	if ctx.Err() != nil || !cachePermitAllows(ctx) || req.Write(conn) != nil {
		return nil, "network"
	}
	return conn, ""
}

// One HTTP/1.1 exchange on a fresh, literal TCP4 connection. There is no proxy,
// redirect, cookie, retry, decompression or reuse. The EOF check also rejects
// surplus plaintext that a normal HTTP transport can hide after Content-Length.
func cacheCopy(ctx context.Context, fd int, u *url.URL, expected fileVersion, progress func(int64), exchange cacheExchange) (created bool, code string) {
	dialer := net.Dialer{Timeout: 10 * time.Second}
	if ctx.Err() != nil || !cachePermitAllows(ctx) {
		return false, "network"
	}
	conn, err := dialer.DialContext(ctx, "tcp4", u.Host)
	if err != nil {
		return false, "network"
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	deadline, ok := ctx.Deadline()
	if !ok || conn.SetDeadline(deadline) != nil {
		return false, "network"
	}
	req := &http.Request{Method: http.MethodGet, URL: u, Close: true, Header: http.Header{"Accept-Encoding": {"identity"}}}
	stream, code := exchange(ctx, conn, req)
	if code != "" {
		return false, code
	}
	br, valid := cacheReadHead(stream)
	if !valid {
		return false, "response"
	}
	res, err := http.ReadResponse(br, req)
	if err != nil {
		return false, "response"
	}
	defer func() {
		// Don't drain an inadmissible or canceled body.
		conn.Close()
		res.Body.Close()
	}()
	if u.Scheme == "https" && res.ProtoMajor == 1 && res.ProtoMinor == 1 && res.StatusCode == http.StatusUnauthorized {
		return false, "auth"
	}
	enc := res.Header.Values("Content-Encoding")
	if res.ProtoMajor != 1 || res.ProtoMinor != 1 || res.StatusCode != http.StatusOK ||
		len(res.TransferEncoding) != 0 || len(res.Header.Values("Content-Range")) != 0 ||
		(len(enc) != 0 && (len(enc) != 1 || !(enc[0] == "" || strings.EqualFold(enc[0], "identity")))) {
		return false, "response"
	}
	length := res.Header.Values("Content-Length")
	if len(length) != 1 || length[0] != strconv.FormatInt(expected.Size, 10) || res.ContentLength != expected.Size {
		return false, "size"
	}
	if ctx.Err() != nil {
		return false, "network"
	}
	leaf, err := unix.Openat(fd, cachePayload, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return false, "stage"
	}
	file := os.NewFile(uintptr(leaf), cachePayload)
	defer file.Close()
	hash := sha256.New()
	buf := make([]byte, 64<<10)
	remaining := expected.Size
	for remaining > 0 {
		if ctx.Err() != nil {
			return true, "network"
		}
		n, readErr := res.Body.Read(buf[:min(remaining, int64(len(buf)))])
		if n > 0 {
			p := buf[:n]
			written, err := file.Write(p)
			if written > 0 {
				progress(int64(written))
			}
			if err != nil || written != n {
				return true, "stage"
			}
			hash.Write(p)
			remaining -= int64(n)
		}
		if readErr != nil && (readErr != io.EOF || remaining != 0) {
			return true, "size"
		}
	}
	if n, err := res.Body.Read(buf[:1]); n != 0 || err != io.EOF {
		return true, "size"
	}
	if err := res.Body.Close(); err != nil {
		return true, "response"
	}
	if _, err := br.ReadByte(); err != io.EOF {
		return true, "size"
	}
	if hex.EncodeToString(hash.Sum(nil)) != expected.SHA256 {
		return true, "digest"
	}
	if err := file.Sync(); err != nil {
		return true, "stage"
	}
	if err := file.Close(); err != nil {
		return true, "stage"
	}
	return true, ""
}

// Bound headers and reject ambiguous framing before net/http can coalesce
// duplicate Content-Length fields or consume Transfer-Encoding.
func cacheReadHead(r io.Reader) (*bufio.Reader, bool) {
	br := bufio.NewReader(r)
	var head bytes.Buffer
	seenLength := false
	for {
		line, err := br.ReadSlice('\n')
		if err != nil || len(line) < 2 || line[len(line)-2] != '\r' || head.Len()+len(line) > cacheHeaderMax {
			return nil, false
		}
		if head.Len() != 0 && len(line) > 2 {
			key, _, ok := bytes.Cut(line, []byte(":"))
			if !ok || len(key) == 0 || bytes.ContainsAny(key, " \t") || bytes.EqualFold(key, []byte("Transfer-Encoding")) {
				return nil, false
			}
			if bytes.EqualFold(key, []byte("Content-Length")) {
				if seenLength {
					return nil, false
				}
				seenLength = true
			}
		}
		head.Write(line)
		if len(line) == 2 {
			return bufio.NewReader(io.MultiReader(&head, br)), true
		}
	}
}
