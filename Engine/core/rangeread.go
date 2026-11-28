package engine

// Bounded header reads for thumbnails and track details. The app asks for a
// span of a file (EXIF, ID3/MP4/FLAC tags, an embedded preview) and never
// gets more than maxRangeBytes per call, so a folder view can't turn into a
// download of whole files. Opened locations are kept briefly so a screenful
// of reads reuses the same connections instead of signing in per file.

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"io"
	"sync"
	"time"

	"github.com/rclone/rclone/fs"
)

// Hard cap for one readRange call. Base64 grows it by a third, which stays
// well under Call's 8 MiB request and response bound.
const maxRangeBytes = 4 << 20

const (
	rangeFsIdle    = 2 * time.Minute
	rangeFsEntries = 4
)

type rangeRemote struct {
	f       fs.Fs
	secrets []string
	used    time.Time
}

var (
	rangeFsMu sync.Mutex
	rangeFss  = map[string]*rangeRemote{}
)

// rangeFsKey hashes the whole spec, credentials included, so an edited
// connection never reuses the previous sign-in. The key stays in memory.
func rangeFsKey(s spec) string {
	raw, _ := json.Marshal(s)
	sum := sha256.Sum256(raw)
	return string(sum[:])
}

// rangeFs returns an opened location, reusing one opened in the last couple
// of minutes. Backends keep the context they were opened with for pooled
// connections, so it must outlive this call; the timeout only bounds the wait.
func rangeFs(s spec, timeout time.Duration) (fs.Fs, []string, error) {
	key := rangeFsKey(s)
	now := time.Now()
	rangeFsMu.Lock()
	for k, r := range rangeFss {
		if now.Sub(r.used) > rangeFsIdle {
			delete(rangeFss, k)
		}
	}
	if r := rangeFss[key]; r != nil {
		r.used = now
		rangeFsMu.Unlock()
		return r.f, r.secrets, nil
	}
	rangeFsMu.Unlock()

	type opened struct {
		f       fs.Fs
		secrets []string
		err     error
	}
	done := make(chan opened, 1)
	go func() {
		f, secrets, err := openFsFor(context.Background(), s, true)
		done <- opened{f, secrets, err}
	}()
	var result opened
	select {
	case result = <-done:
	case <-time.After(timeout):
		return nil, secretValues(s), context.DeadlineExceeded
	}
	if result.err != nil {
		return nil, result.secrets, result.err
	}
	rangeFsMu.Lock()
	if len(rangeFss) >= rangeFsEntries {
		var oldestKey string
		var oldest time.Time
		for k, r := range rangeFss {
			if oldestKey == "" || r.used.Before(oldest) {
				oldestKey, oldest = k, r.used
			}
		}
		delete(rangeFss, oldestKey)
	}
	rangeFss[key] = &rangeRemote{f: result.f, secrets: result.secrets, used: time.Now()}
	rangeFsMu.Unlock()
	return result.f, result.secrets, nil
}

// readRange returns at most maxBytes (capped at maxRangeBytes) starting at
// offset, plus the file's size so the caller can plan a second header read.
// Reading past the end returns no data. An optional size precondition is
// checked against the existing object lookup before opening its body.
func readRange(req request) string {
	if req.Spec == nil {
		return fail("other", "missing location", nil)
	}
	remote, err := cleanRemote(req.Path)
	if err != nil || remote == "" {
		return fail("other", "Enter a name this location allows.", nil)
	}
	if req.Offset < 0 {
		return fail("other", "invalid range", nil)
	}
	limit := req.MaxBytes
	if limit <= 0 || limit > maxRangeBytes {
		limit = maxRangeBytes
	}
	f, secrets, err := rangeFs(*req.Spec, 30*time.Second)
	if err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	obj, err := f.NewObject(ctx, remote)
	if err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	size := obj.Size()
	if req.ExpectedSize != nil && (size < 0 || size != *req.ExpectedSize) {
		return fail("changed", "The file size changed.", nil)
	}
	result := map[string]any{"size": size, "hasSize": size >= 0, "bytes": int64(0), "data": ""}
	if size >= 0 && req.Offset >= size {
		return okData(result)
	}
	end := req.Offset + limit - 1
	if size >= 0 && end > size-1 {
		end = size - 1
	}
	rc, err := obj.Open(ctx, &fs.RangeOption{Start: req.Offset, End: end})
	if err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	// A backend that can only seek may keep sending past End; stop at the
	// span and close, so the bound holds whatever the server does.
	data, err := io.ReadAll(io.LimitReader(rc, end-req.Offset+1))
	_ = rc.Close()
	if err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	result["data"] = base64.StdEncoding.EncodeToString(data)
	result["bytes"] = int64(len(data))
	return okData(result)
}
