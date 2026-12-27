// Package engine is the in-process rclone bridge for Wharf.
// Passwords stay in memory for the call. This package never writes them to
// config, logs, or a loopback URL. The playback range bridge (stream.go)
// starts only while a file is open for playback.
package engine

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/rclone/rclone/backend/ftp"
	"github.com/rclone/rclone/backend/local"
	"github.com/rclone/rclone/backend/s3"
	"github.com/rclone/rclone/backend/sftp"
	"github.com/rclone/rclone/backend/smb"
	"github.com/rclone/rclone/backend/webdav"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/accounting"
	"github.com/rclone/rclone/fs/config/configmap"
	"github.com/rclone/rclone/fs/config/obscure"
	"github.com/rclone/rclone/fs/operations"
	"golang.org/x/crypto/ssh"
)

// Blank imports would not record which backends we meant to ship.
// Referencing the packages keeps the build honest if a registration is dropped.
var (
	_ = webdav.NewFs
	_ = s3.NewFs
	_ = ftp.NewFs
	_ = local.NewFs
	_ = sftp.NewFs
	_ = smb.NewFs
)

func init() {
	ci := fs.GetConfig(context.Background())
	ci.LogLevel = fs.LogLevelOff
	// rclone's operations package imports the crypt backend. Keep it out of
	// the registry so the app cannot open it. Only the shipped backends stay.
	allowed := map[string]bool{"local": true, "sftp": true, "smb": true, "webdav": true, "s3": true, "ftp": true}
	kept := fs.Registry[:0]
	for _, item := range fs.Registry {
		if allowed[item.Name] {
			kept = append(kept, item)
		}
	}
	fs.Registry = kept
}

type spec struct {
	URL       string `json:"url"`
	Endpoint  string `json:"endpoint"`
	Region    string `json:"region"`
	AccessKey string `json:"accessKey"`
	SecretKey string `json:"secretKey"`
	Provider  string `json:"provider"`
	Kind      string `json:"kind"`
	Root      string `json:"root"`
	Host      string `json:"host"`
	Port      string `json:"port"`
	User      string `json:"user"`
	Pass      string `json:"pass"`
	KeyPEM    string `json:"keyPEM"`
	KeyPass   string `json:"keyPass"`
	HostKey   string `json:"hostKey"`
	Share     string `json:"share"`
	Guest     bool   `json:"guest"`
}

type request struct {
	Op             string `json:"op"`
	Spec           *spec  `json:"spec"`
	Path           string `json:"path"`
	NewPath        string `json:"newPath"`
	IsDir          bool   `json:"isDir"`
	Action         string `json:"action"`
	Src            *spec  `json:"src"`
	Dst            *spec  `json:"dst"`
	SrcPath        string `json:"srcPath"`
	DstPath        string `json:"dstPath"`
	Replace        bool   `json:"replace"`
	ID             string `json:"id"`
	Host           string `json:"host"`
	Port           string `json:"port"`
	TrustedHostKey string `json:"trustedHostKey"`

	ExpectedLocalDelete     *localDeleteIdentity `json:"expectedLocalDelete"`
	ExpectedMoveFile        *approvedLocalFile   `json:"expectedMoveFile"`
	ExpectedReplacementFile *approvedLocalFile   `json:"expectedReplacementFile"`

	// Text editor reads and writes. Data is base64.
	Data       string       `json:"data"`
	MaxBytes   int64        `json:"maxBytes"`
	Expected   *fileVersion `json:"expected"`
	CreateOnly bool         `json:"createOnly"`

	// Header reads for thumbnails and track details (rangeread.go).
	Offset       int64  `json:"offset"`
	ExpectedSize *int64 `json:"expectedSize"`
}

// fileVersion identifies the content an editor opened. SHA-256 is computed
// by the engine over the bytes it read or wrote, so it works on every backend.
type fileVersion struct {
	Size    int64  `json:"size"`
	ModTime string `json:"modTime,omitempty"`
	SHA256  string `json:"sha256"`
}

type transfer struct {
	mu          sync.Mutex
	id          string
	action      string
	ctx         context.Context
	cancel      context.CancelFunc
	state       string
	bytes       int64
	total       int64
	hasTotal    bool
	errText     string
	code        string
	sourceKnown bool
	destKnown   bool
	sourceOK    bool
	destExists  bool
	destBytes   int64
	newNames    []string
	resumes     bool
	background  bool
	stats       *accounting.StatsInfo
	admission   *localTransfer
}

var (
	mutationMu  sync.Mutex
	transfersMu sync.Mutex
	transfers   = map[string]*transfer{}
)

// Call runs one JSON operation and returns JSON. It recovers panics and
// never echoes the request.
func Call(raw string) string {
	defer func() {
		if recover() != nil {
			// The request may contain secrets; do not include it.
		}
	}()
	if len(raw) > 8<<20 {
		return fail("other", "request is too large", nil)
	}
	var req request
	if err := json.Unmarshal([]byte(raw), &req); err != nil {
		return fail("other", "couldn't read the request", nil)
	}
	switch req.Op {
	case "ping":
		names := make([]string, 0, len(fs.Registry))
		for _, item := range fs.Registry {
			if item.Hide {
				continue
			}
			names = append(names, item.Name)
		}
		sort.Strings(names)
		return okData(map[string]any{
			"backends":             names,
			"resumes":              false,
			"backgroundCompletion": false,
			"rangeServer":          true,
		})
	case "probe":
		return probe(req)
	case "list":
		return list(req)
	case "mkdir":
		return mkdir(req)
	case "rename":
		return rename(req)
	case "localDirectoryStamp":
		if req.Spec == nil || req.Spec.Kind != "local" || !req.IsDir || req.ExpectedLocalDelete == nil || req.ExpectedLocalDelete.Inode == 0 {
			return fail("changed", "", nil)
		}
		return okData(map[string]any{"id": req.ExpectedLocalDelete.directoryStamp()})
	case "delete":
		return deletePath(req)
	case "stat":
		return stat(req)
	case "readText":
		return readText(req)
	case "writeText":
		return writeText(req)
	case "transferStart":
		return transferStart(req)
	case "transferStatus":
		return transferStatus(req.ID)
	case "transferCancel":
		return transferCancel(req.ID)
	case "streamOpen":
		return streamOpen(req)
	case "streamStats":
		return streamStats(req.ID)
	case "streamClose":
		return streamClose(req.ID)
	case "readRange":
		return readRange(req)
	case "cacheStatus", "cacheCancel":
		return offlinePlayback.call(raw)
	case "cacheStart", "cacheHTTPSFixtureStart":
		return fail("denied", "", nil)
	case "emailTest", "emailMailboxes", "emailAttachments", "emailMaterialize":
		return callEmail(req)
	case "emailCancel":
		return cancelEmail(req.ID)
	default:
		return fail("other", "unknown operation", nil)
	}
}

func probe(req request) string {
	host := strings.TrimSpace(req.Host)
	port := strings.TrimSpace(req.Port)
	if port == "" {
		port = "22"
	}
	if host == "" {
		return fail("other", "Enter an address.", nil)
	}
	fp, hostKey, err := probeHostKey(host, port, 15*time.Second)
	if err != nil {
		code, msg := classify(err, nil)
		return fail(code, msg, nil)
	}
	data := map[string]any{"fingerprint": fp, "hostKey": hostKey, "algorithm": "SHA256"}
	trusted := strings.TrimSpace(req.TrustedHostKey)
	if trusted == "" {
		return failData("fingerprint", "", data)
	}
	if trusted != hostKey {
		return failData("fingerprint-changed", "", data)
	}
	return okData(data)
}

func probeHostKey(host, port string, timeout time.Duration) (fingerprint, hostKey string, err error) {
	var captured ssh.PublicKey
	cfg := &ssh.ClientConfig{
		User:    "wharf",
		Timeout: timeout,
		HostKeyCallback: func(_ string, _ net.Addr, key ssh.PublicKey) error {
			captured = key
			// Returning an error stops the handshake before authentication.
			return errors.New("fingerprint captured")
		},
	}
	conn, dialErr := ssh.Dial("tcp", net.JoinHostPort(host, port), cfg)
	if conn != nil {
		conn.Close()
	}
	if captured == nil {
		if dialErr == nil {
			dialErr = errors.New("server did not present a host key")
		}
		return "", "", dialErr
	}
	blob := base64.StdEncoding.EncodeToString(captured.Marshal())
	return ssh.FingerprintSHA256(captured), captured.Type() + " " + blob, nil
}

func list(req request) string {
	if req.Spec == nil {
		return fail("other", "missing location", nil)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	f, secrets, err := openFs(ctx, *req.Spec)
	if err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	remote, err := cleanRemote(req.Path)
	if err != nil {
		return fail("other", "Enter a name this location allows.", nil)
	}
	entries, err := f.List(ctx, remote)
	if err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	items := make([]map[string]any, 0, len(entries))
	for _, entry := range entries {
		name := path.Base(entry.Remote())
		if name == "" || name == "." || name == "/" {
			continue
		}
		item := map[string]any{
			"name":    name,
			"path":    strings.Trim(entry.Remote(), "/"),
			"isDir":   false,
			"size":    int64(0),
			"hasSize": false,
		}
		if dir, ok := entry.(fs.Directory); ok {
			item["isDir"] = true
			if n := dir.Items(); n >= 0 {
				item["count"] = n
			}
		}
		size := entry.Size()
		if size >= 0 {
			item["size"] = size
			item["hasSize"] = true
		}
		if mod := entry.ModTime(ctx); !mod.IsZero() && mod.Year() > 1971 {
			item["modTime"] = mod.UTC().Format(time.RFC3339)
		}
		items = append(items, item)
	}
	return okData(map[string]any{"items": items})
}

func mkdir(req request) string {
	return simple(req, func(ctx context.Context, f fs.Fs, remote string) error {
		return operations.Mkdir(ctx, f, remote)
	})
}

func rename(req request) string {
	mutationMu.Lock()
	defer mutationMu.Unlock()
	if req.Spec == nil {
		return fail("other", "missing location", nil)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	f, secrets, err := openFs(ctx, *req.Spec)
	if err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	from, err := cleanRemote(req.Path)
	if err != nil {
		return fail("other", "Enter a name this location allows.", nil)
	}
	to, err := cleanRemote(req.NewPath)
	if err != nil {
		return fail("other", "Enter a name this location allows.", nil)
	}
	if from == to {
		return okData(map[string]any{})
	}
	exists, _, _, checkErr := objectInfo(ctx, f, to)
	if checkErr != nil {
		code, msg := classify(checkErr, secrets)
		return fail(code, msg, nil)
	}
	if exists {
		return fail("exists", "An item with that name already exists here.", nil)
	}
	changed, err := mutationAncestors(*req.Spec, from, to)
	if err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	defer changed.retire() // a partial rename can also change the subtree
	if req.IsDir {
		err = operations.DirMove(ctx, f, from, to)
	} else {
		obj, objErr := f.NewObject(ctx, from)
		if objErr != nil {
			err = objErr
		} else {
			_, err = operations.Move(ctx, f, nil, to, obj)
		}
	}
	if err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	return okData(map[string]any{})
}

func deletePath(req request) string {
	mutationMu.Lock()
	defer mutationMu.Unlock()
	if req.Spec == nil {
		return fail("other", "missing location", nil)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	f, secrets, err := openFs(ctx, *req.Spec)
	if err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	remote, err := cleanRemote(req.Path)
	if err != nil {
		return fail("other", "Enter a name this location allows.", nil)
	}
	var obj fs.Object
	if !req.IsDir {
		obj, err = f.NewObject(ctx, remote)
		if err != nil {
			code, msg := classify(err, secrets)
			return fail(code, msg, nil)
		}
	}
	changed, err := mutationAncestors(*req.Spec, remote)
	if err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	// A Move holding mutationMu can publish a new occupant after Swift's
	// confirmation check. Never refresh that consent from the queued path.
	if !req.ExpectedLocalDelete.matches(*req.Spec, remote, req.IsDir) {
		return fail("changed", "", nil)
	}
	if req.IsDir && req.ExpectedLocalDelete != nil {
		id := req.ExpectedLocalDelete
		changed = append(changed, directoryKey{id.Device, id.Inode})
	}
	defer changed.retire() // includes a partial purge
	if req.IsDir {
		err = operations.Purge(ctx, f, remote)
	} else {
		err = obj.Remove(ctx)
	}
	if err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	return okData(map[string]any{})
}

func stat(req request) string {
	if req.Spec == nil {
		return fail("other", "missing location", nil)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	f, secrets, err := openFs(ctx, *req.Spec)
	if err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	remote, err := cleanRemote(req.Path)
	if err != nil {
		return fail("other", "Enter a name this location allows.", nil)
	}
	exists, size, isDir, statErr := objectInfo(ctx, f, remote)
	if statErr != nil {
		code, msg := classify(statErr, secrets)
		return fail(code, msg, nil)
	}
	return okData(map[string]any{"exists": exists, "size": size, "isDir": isDir, "hasSize": size >= 0})
}

// Hard bound for editor reads and writes; the app requests a smaller limit.
// Call rejects requests above 8 MiB, and base64 grows data by a third.
const maxTextBytes = 5 << 20

func readText(req request) string {
	if req.Spec == nil {
		return fail("other", "missing location", nil)
	}
	limit := req.MaxBytes
	if limit <= 0 || limit > maxTextBytes {
		limit = maxTextBytes
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	f, secrets, err := openFs(ctx, *req.Spec)
	if err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	remote, err := cleanRemote(req.Path)
	if err != nil || remote == "" {
		return fail("other", "Enter a name this location allows.", nil)
	}
	obj, err := f.NewObject(ctx, remote)
	if err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	if obj.Size() > limit {
		return failData("too-large", "", map[string]any{"size": obj.Size()})
	}
	data, err := readObject(ctx, obj, limit)
	if err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	if int64(len(data)) > limit {
		return failData("too-large", "", map[string]any{"size": len(data)})
	}
	result := map[string]any{
		"data":   base64.StdEncoding.EncodeToString(data),
		"size":   int64(len(data)),
		"sha256": digest(data),
	}
	if mod := modTimeText(ctx, obj); mod != "" {
		result["modTime"] = mod
	}
	// Only the local backend can answer this before a write. Elsewhere a
	// refused write is reported when it happens.
	if req.Spec.Kind == "local" {
		result["writable"] = syscall.Access(filepath.Join(req.Spec.Root, filepath.FromSlash(remote)), 2) == nil
	}
	return okData(result)
}

// writeText saves an editor's text. With an expected version it refuses to
// overwrite different content (code "changed") unless Replace is set. See
// save.go for how each backend replaces the file and what it can't promise.
func writeText(req request) string {
	mutationMu.Lock()
	defer mutationMu.Unlock()
	if req.Spec == nil {
		return fail("other", "missing location", nil)
	}
	data, err := base64.StdEncoding.DecodeString(req.Data)
	if err != nil {
		return fail("other", "couldn't read the request", nil)
	}
	if int64(len(data)) > maxTextBytes {
		return failData("too-large", "", map[string]any{"size": len(data)})
	}
	remote, err := cleanRemote(req.Path)
	if err != nil || remote == "" {
		return fail("other", "Enter a name this location allows.", nil)
	}
	save := &textSave{data: data, createOnly: req.CreateOnly}
	if req.Expected != nil && !req.Replace {
		save.expected = req.Expected
	}
	if req.Spec.Kind == "local" {
		if req.Spec.Root == "" {
			return fail("other", "local folder is missing", nil)
		}
		target := filepath.Join(req.Spec.Root, filepath.FromSlash(remote))
		changed, err := localAncestors(target)
		if err != nil {
			return saveFailure(err, nil)
		}
		defer changed.retire() // the post-commit stat can fail after publication
		result, err := saveLocal(target, save)
		if err != nil {
			return saveFailure(err, nil)
		}
		return okData(result)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	f, secrets, err := openFs(ctx, *req.Spec)
	if err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	var opt saveOptions
	if req.Spec.Kind == "sftp" {
		sftpOpt, closeFn, err := sftpSaveOptions(ctx, *req.Spec, remote)
		if err != nil {
			code, msg := classify(err, secrets)
			return fail(code, msg, nil)
		}
		defer closeFn()
		opt = sftpOpt
	}
	if req.Spec.Kind == "smb" {
		// SMB refuses to rename onto an existing name.
		opt.swap = true
	}
	result, err := saveRemote(ctx, f, remote, save, opt)
	if err != nil {
		return saveFailure(err, secrets)
	}
	return okData(result)
}

func readObject(ctx context.Context, obj fs.Object, limit int64) ([]byte, error) {
	reader, err := obj.Open(ctx)
	if err != nil {
		return nil, err
	}
	defer reader.Close()
	return io.ReadAll(io.LimitReader(reader, limit+1))
}

func digest(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func modTimeText(ctx context.Context, obj fs.Object) string {
	if mod := obj.ModTime(ctx); !mod.IsZero() && mod.Year() > 1971 {
		return mod.UTC().Format(time.RFC3339Nano)
	}
	return ""
}

func simple(req request, fn func(context.Context, fs.Fs, string) error) string {
	mutationMu.Lock()
	defer mutationMu.Unlock()
	if req.Spec == nil {
		return fail("other", "missing location", nil)
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	f, secrets, err := openFs(ctx, *req.Spec)
	if err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	remote, err := cleanRemote(req.Path)
	if err != nil {
		return fail("other", "Enter a name this location allows.", nil)
	}
	changed, err := mutationAncestors(*req.Spec, remote)
	if err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	if err = fn(ctx, f, remote); err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	changed.retire()
	return okData(map[string]any{})
}

// A remote path identifies neither the object to remove nor the bytes at
// the destination. This applies even within one account or share. Decide
// before admission, without opening either backend or starting a job.
func moveAvailable(src, dst *spec) bool {
	return src != nil && dst != nil && src.Kind == "local" && dst.Kind == "local" && src.Root != "" && dst.Root != ""
}

func transferStart(req request) string {
	if req.Action == "move" && !moveAvailable(req.Src, req.Dst) {
		return fail("move-unavailable", errMoveUnavailable.Error(), nil)
	}
	if req.Src == nil || req.Dst == nil {
		return fail("other", "missing location", nil)
	}
	if req.Action != "copy" && req.Action != "move" {
		return fail("other", "unknown transfer", nil)
	}
	srcPath, err := cleanRemote(req.SrcPath)
	if err != nil {
		return fail("other", "Enter a name this location allows.", nil)
	}
	dstPath, err := cleanRemote(req.DstPath)
	if err != nil {
		return fail("other", "Enter a name this location allows.", nil)
	}
	files := admitLocal(*req.Src, *req.Dst, srcPath, dstPath)
	if (req.ExpectedMoveFile != nil && (req.Action != "move" || !req.ExpectedMoveFile.matches(files.src))) ||
		(req.ExpectedReplacementFile != nil && (!req.Replace || !req.ExpectedReplacementFile.matches(files.dst))) {
		return fail("changed", "", nil)
	}
	idBytes := make([]byte, 8)
	if _, err = rand.Read(idBytes); err != nil {
		return fail("other", "couldn't start the transfer", nil)
	}
	id := hex.EncodeToString(idBytes)
	ctx, cancel := context.WithCancel(context.Background())
	tr := &transfer{
		id:         id,
		action:     req.Action,
		ctx:        ctx,
		cancel:     cancel,
		state:      "waiting",
		resumes:    false,
		background: false,
		admission:  files,
	}
	transfersMu.Lock()
	transfers[id] = tr
	transfersMu.Unlock()
	src := *req.Src
	dst := *req.Dst
	replace := req.Replace
	go runTransfer(tr, src, dst, srcPath, dstPath, replace)
	return okData(map[string]any{"id": id, "resumes": false, "backgroundCompletion": false})
}

// checkAfterCopy lets tests simulate external edits between publication and removal.
var checkAfterCopy func()

// checkStagedCopy lets tests simulate changes before a local copy is published.
var checkStagedCopy func(string)

// Tests substitute disposable local filesystems and inject removal outcomes.
var openTransferFs = openFs
var removeMoveSource = func(ctx context.Context, obj fs.Object) error { return obj.Remove(ctx) }

func runTransfer(tr *transfer, srcSpec, dstSpec spec, srcPath, dstPath string, replace bool) {
	files := tr.admission
	tr.admission = nil // completed status entries need not retain local paths
	if tr.action == "move" && !moveAvailable(&srcSpec, &dstSpec) {
		finishErr(tr, nil, errMoveUnavailable)
		return
	}
	if files == nil {
		files = admitLocal(srcSpec, dstSpec, srcPath, dstPath)
	}
	if tr.action == "move" && files.err == nil && files.src.name == "" {
		finishErr(tr, nil, errMoveUnavailable)
		return
	}
	mutationMu.Lock()
	defer mutationMu.Unlock()
	if tr.ctx.Err() != nil {
		finishErr(tr, nil, tr.ctx.Err())
		return
	}
	if sameTarget(srcSpec, dstSpec, srcPath, dstPath) {
		finishErr(tr, nil, errors.New("Choose a different destination."))
		return
	}
	defer func() {
		if recover() != nil {
			tr.mu.Lock()
			tr.sampleBytesLocked()
			tr.stats = nil
			if tr.state == "moving" {
				tr.failRemovalLocked()
			} else if tr.state == "waiting" || tr.state == "copying" {
				tr.state = "failed"
				tr.code = "other"
				tr.errText = "couldn't finish the transfer"
			}
			tr.mu.Unlock()
		}
	}()
	setState := func(state string) {
		tr.mu.Lock()
		tr.state = state
		tr.mu.Unlock()
	}
	setState("copying")
	// Only the copy itself writes. A permission failure anywhere else is about
	// access to either side, not a refused change, so it is not "denied".
	finishWithoutWrite := func(secrets []string, err error) {
		finishErr(tr, secrets, err)
		tr.mu.Lock()
		if tr.code == "denied" {
			tr.code = "access-denied"
		}
		tr.mu.Unlock()
	}
	ctx, ci := fs.AddConfig(tr.ctx)
	ci.LowLevelRetries = 2
	ci.Timeout = 0
	ci.CheckSum = false
	ctx = accounting.WithStatsGroup(ctx, "wharf-"+tr.id)

	srcFs, secrets, err := openTransferFs(ctx, srcSpec)
	if err != nil {
		finishWithoutWrite(secrets, err)
		return
	}
	dstFs, dstSecrets, err := openTransferFs(ctx, dstSpec)
	secrets = append(secrets, dstSecrets...)
	if err != nil {
		finishWithoutWrite(secrets, err)
		return
	}
	parent := path.Dir(dstPath)
	if parent == "." {
		parent = ""
	}
	before := map[string]bool{}
	if entries, listErr := dstFs.List(ctx, parent); listErr == nil {
		for _, entry := range entries {
			before[path.Base(entry.Remote())] = true
		}
	}
	// Hash an upload move before checking the remote name. A file created
	// during the read must still trigger the ordinary no-Replace conflict.
	// Leave missing or invalid endpoints to their existing checks below.
	uploadMove := tr.action == "move" && files.src.name != "" && files.dst.name == ""
	if uploadMove && files.err == nil && files.src.size >= 0 {
		files.copied, err = files.src.digest(ctx, errSourceChanged)
		if err != nil {
			recordOutcome(tr, srcFs, dstFs, srcPath, dstPath, before)
			finishWithoutWrite(secrets, err)
			return
		}
	}
	existed, _, destinationIsDir, statErr := objectInfo(ctx, dstFs, dstPath)
	if statErr != nil {
		finishWithoutWrite(secrets, statErr)
		return
	}
	if existed && destinationIsDir {
		finishErr(tr, secrets, errors.New("A folder with that name already exists here."))
		return
	}
	if !replace && (existed || (files.dst.name != "" && files.dst.size >= 0)) {
		tr.mu.Lock()
		tr.state = "failed"
		tr.code = "exists"
		tr.errText = "An item with that name already exists here."
		tr.mu.Unlock()
		return
	}
	if err := files.check(); err != nil {
		recordOutcome(tr, srcFs, dstFs, srcPath, dstPath, before)
		finishWithoutWrite(secrets, err)
		return
	}
	srcObj, err := srcFs.NewObject(ctx, srcPath)
	if err != nil {
		finishWithoutWrite(secrets, err)
		return
	}
	total := srcObj.Size()
	stats := accounting.Stats(ctx)
	tr.mu.Lock()
	tr.stats = stats
	if total >= 0 {
		tr.total = total
		tr.hasTotal = true
	}
	tr.mu.Unlock()
	var dstObj fs.Object
	if existed && replace && files.dst.name == "" {
		dstObj, _ = dstFs.NewObject(ctx, dstPath)
	}
	if files.dst.name != "" {
		err = files.stage(ctx, dstFs, dstPath, srcObj, tr.action == "move")
	} else {
		dstObj, err = operations.Copy(ctx, dstFs, dstObj, dstPath, srcObj)
	}
	if err == nil && checkAfterCopy != nil {
		checkAfterCopy()
	}
	// Freeze even a partial copy before publishing an outcome, whether or
	// not anyone requested status while it was running.
	tr.mu.Lock()
	tr.sampleBytesLocked()
	tr.stats = nil
	tr.mu.Unlock()
	recordOutcome(tr, srcFs, dstFs, srcPath, dstPath, before)
	if err != nil {
		if errors.Is(err, context.Canceled) || tr.ctx.Err() != nil {
			tr.mu.Lock()
			tr.state = "canceled"
			tr.code = "canceled"
			tr.errText = ""
			tr.mu.Unlock()
			return
		}
		finishErr(tr, secrets, err)
		return
	}
	if tr.action == "move" {
		// Finish full-file reads before the final identity checks.
		if err := files.verifyMove(ctx); err != nil {
			finishWithoutWrite(secrets, err)
			return
		}
		if files.dst.name == "" {
			destination, verifyErr := dstFs.NewObject(ctx, dstPath)
			if verifyErr == nil {
				verifyErr = files.verifyUpload(ctx, dstObj, destination)
			}
			if verifyErr != nil {
				finishWithoutWrite(secrets, verifyErr)
				return
			}
		}
		removed, err := localAncestors(files.src.name)
		if err != nil {
			finishWithoutWrite(secrets, err)
			return
		}
		tr.mu.Lock()
		if tr.ctx.Err() != nil {
			tr.state = "canceled"
			tr.code = "canceled"
			tr.mu.Unlock()
			recordOutcome(tr, srcFs, dstFs, srcPath, dstPath, before)
			return
		}
		// Last identity/version check after any wait on the status lock.
		// Neither unlink nor replacement rename is a compare-and-swap with
		// another process; keep the final check-to-mutation window short.
		if err := files.check(); err != nil {
			tr.mu.Unlock()
			finishWithoutWrite(secrets, err)
			return
		}
		// No poll after dispatch may report the pre-removal observation.
		tr.state = "moving"
		tr.sourceKnown, tr.sourceOK = false, false
		tr.mu.Unlock()
		delCtx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
		// A Delete can also be approved while the published copy is being
		// checked. Retire both chains before mutationMu unlocks, even when
		// removal fails or an adapter panics and the result is unknown.
		defer removed.retire()
		defer files.published.retire()
		defer cancel()
		if err := removeMoveSource(delCtx, srcObj); err != nil {
			tr.mu.Lock()
			tr.failRemovalLocked()
			tr.mu.Unlock()
			return
		}
		recordOutcome(tr, srcFs, dstFs, srcPath, dstPath, before)
	}
	tr.mu.Lock()
	tr.state = "completed"
	tr.code = ""
	if tr.hasTotal && tr.bytes < tr.total {
		tr.bytes = tr.total
	}
	tr.mu.Unlock()
}

// An error after dispatch cannot establish whether the original survived.
// source-delete with sourcePresent: null maps to Move Not Confirmed.
func (tr *transfer) failRemovalLocked() {
	tr.state = "failed"
	tr.code = "source-delete"
	tr.errText = "Check both folders to see whether the original was removed."
	tr.sourceKnown, tr.sourceOK = false, false
}

func recordOutcome(tr *transfer, srcFs, dstFs fs.Fs, srcPath, dstPath string, before map[string]bool) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	sourceOK, _, _, sourceErr := objectInfo(ctx, srcFs, srcPath)
	destExists, destBytes, _, destErr := objectInfo(ctx, dstFs, dstPath)
	parent := path.Dir(dstPath)
	if parent == "." {
		parent = ""
	}
	var created []string
	if entries, err := dstFs.List(ctx, parent); err == nil {
		for _, entry := range entries {
			name := path.Base(entry.Remote())
			if name != "" && !before[name] {
				created = append(created, name)
			}
		}
		sort.Strings(created)
	}
	tr.mu.Lock()
	// Even after a successful Remove a new occupant can have the same name.
	tr.sourceKnown = sourceErr == nil && (tr.state != "moving" || !sourceOK)
	tr.destKnown = destErr == nil
	tr.sourceOK = tr.sourceKnown && sourceOK
	tr.destExists = destExists
	tr.destBytes = destBytes
	tr.newNames = created
	tr.mu.Unlock()
}

func finishErr(tr *transfer, secrets []string, err error) {
	code, msg := classify(err, secrets)
	state := "failed"
	if code == "canceled" || errors.Is(err, context.Canceled) {
		state = "canceled"
		code = "canceled"
		msg = ""
	}
	tr.mu.Lock()
	tr.state = state
	tr.code = code
	tr.errText = msg
	tr.mu.Unlock()
}

// Called with tr.mu held. GetBytes reads the locked, per-job counter. The
// pending estimate also counts unread bytes and races with rclone attaching
// and detaching the account during Copy.
func (tr *transfer) sampleBytesLocked() {
	if tr.stats == nil || tr.state != "copying" {
		return
	}
	n := tr.stats.GetBytes()
	if tr.hasTotal {
		n = min(n, tr.total) // retries can count the same bytes twice
	}
	tr.bytes = max(tr.bytes, n)
}

func transferStatus(id string) string {
	transfersMu.Lock()
	tr := transfers[id]
	transfersMu.Unlock()
	if tr == nil {
		return fail("other", "transfer not found", nil)
	}
	tr.mu.Lock()
	defer tr.mu.Unlock()
	tr.sampleBytesLocked()
	return okData(map[string]any{
		"id":                   tr.id,
		"state":                tr.state,
		"bytes":                tr.bytes,
		"total":                tr.total,
		"hasTotal":             tr.hasTotal,
		"error":                tr.errText,
		"code":                 tr.code,
		"sourcePresent":        knownBool(tr.sourceKnown, tr.sourceOK),
		"destinationExists":    knownBool(tr.destKnown, tr.destExists),
		"destinationBytes":     tr.destBytes,
		"newNames":             tr.newNames,
		"resumes":              false,
		"backgroundCompletion": false,
	})
}

func transferCancel(id string) string {
	transfersMu.Lock()
	tr := transfers[id]
	transfersMu.Unlock()
	if tr == nil {
		return fail("other", "transfer not found", nil)
	}
	tr.mu.Lock()
	defer tr.mu.Unlock()
	if tr.state == "moving" {
		return fail("finishing", "The copy is complete and the original is being removed.", nil)
	}
	if tr.state == "waiting" || tr.state == "copying" {
		tr.cancel()
	}
	return okData(map[string]any{"id": id})
}

func openFs(ctx context.Context, spec spec) (fs.Fs, []string, error) {
	return openFsFor(ctx, spec, false)
}

// openFsFor opens a location. bounded is for header reads: the SFTP backend
// pumps a whole file through WriteTo with up to 64 requests in flight, which
// ignores the span a caller wants and sends the server's entire file. Bounded
// opens use one request at a time, so at most one packet passes the span.
func openFsFor(ctx context.Context, spec spec, bounded bool) (fs.Fs, []string, error) {
	ctx, _ = fs.AddConfig(ctx)
	secrets := secretValues(spec)
	switch spec.Kind {
	case "local":
		root := spec.Root
		if root == "" {
			return nil, secrets, errors.New("local folder is missing")
		}
		f, err := fs.Find("local")
		if err != nil {
			return nil, secrets, err
		}
		opened, err := f.NewFs(ctx, "wharf-local", root, backendConfig(f, configmap.Simple{}))
		return opened, secrets, err
	case "sftp":
		if strings.TrimSpace(spec.HostKey) == "" {
			return nil, secrets, errFingerprintRequired
		}
		port := spec.Port
		if port == "" {
			port = "22"
		}
		m := configmap.Simple{}
		m.Set("host", spec.Host)
		m.Set("port", port)
		m.Set("user", spec.User)
		if spec.Pass != "" {
			obscured, err := obscure.Obscure(spec.Pass)
			if err != nil {
				return nil, secrets, err
			}
			secrets = append(secrets, obscured)
			m.Set("pass", obscured)
		}
		if spec.KeyPEM != "" {
			pem := strings.ReplaceAll(spec.KeyPEM, "\r\n", "\n")
			pem = strings.ReplaceAll(pem, "\n", `\n`)
			m.Set("key_pem", pem)
		}
		if spec.KeyPass != "" {
			obscured, err := obscure.Obscure(spec.KeyPass)
			if err != nil {
				return nil, secrets, err
			}
			secrets = append(secrets, obscured)
			m.Set("key_file_pass", obscured)
		}
		// Explicit pin. Never enable pin_host_key (that would trust on first use).
		m.Set("host_keys", spec.HostKey)
		m.Set("key_use_agent", "false")
		if bounded {
			m.Set("disable_concurrent_reads", "true")
			m.Set("concurrency", "1")
		}
		info, err := fs.Find("sftp")
		if err != nil {
			return nil, secrets, err
		}
		root := strings.Trim(spec.Root, "/")
		opened, err := info.NewFs(ctx, "wharf-sftp", root, backendConfig(info, m))
		if errors.Is(err, fs.ErrorIsFile) && opened != nil {
			return opened, secrets, nil
		}
		return opened, secrets, err
	case "smb":
		port := spec.Port
		if port == "" {
			port = "445"
		}
		user := spec.User
		if spec.Guest {
			user = "guest"
		}
		m := configmap.Simple{}
		m.Set("host", spec.Host)
		m.Set("port", port)
		m.Set("user", user)
		if spec.Pass != "" && !spec.Guest {
			obscured, err := obscure.Obscure(spec.Pass)
			if err != nil {
				return nil, secrets, err
			}
			secrets = append(secrets, obscured)
			m.Set("pass", obscured)
		}
		info, err := fs.Find("smb")
		if err != nil {
			return nil, secrets, err
		}
		share := strings.Trim(spec.Share, "/")
		if share == "" {
			return nil, secrets, errors.New("share is required")
		}
		root := share
		if extra := strings.Trim(spec.Root, "/"); extra != "" {
			root = share + "/" + extra
		}
		opened, err := info.NewFs(ctx, "wharf-smb", root, backendConfig(info, m))
		if errors.Is(err, fs.ErrorIsFile) && opened != nil {
			return opened, secrets, nil
		}
		return opened, secrets, err
	case "webdav", "s3", "ftp":
		m := configmap.Simple{}
		root := strings.Trim(spec.Root, "/")
		switch spec.Kind {
		case "webdav":
			if err := serviceURL(spec.URL); err != nil {
				return nil, secrets, err
			}
			m.Set("url", spec.URL)
			m.Set("vendor", "other")
			m.Set("user", spec.User)
		case "ftp":
			if strings.TrimSpace(spec.Host) == "" {
				return nil, secrets, errors.New("host is required")
			}
			port := spec.Port
			if port == "" {
				port = "21"
			}
			m.Set("host", spec.Host)
			m.Set("port", port)
			m.Set("user", spec.User)
			m.Set("tls", "false")
			m.Set("explicit_tls", "false")
		case "s3":
			provider := spec.Provider
			if provider == "" {
				provider = "AWS"
			}
			if provider != "AWS" && provider != "Other" {
				return nil, secrets, errors.New("unsupported S3 provider")
			}
			if spec.AccessKey == "" || spec.SecretKey == "" {
				return nil, secrets, errors.New("S3 access key and secret key are required")
			}
			if spec.Endpoint != "" {
				if err := serviceURL(spec.Endpoint); err != nil {
					return nil, secrets, err
				}
			} else if provider == "Other" {
				return nil, secrets, errors.New("S3 endpoint is required")
			}
			region := spec.Region
			if region == "" {
				region = "us-east-1"
			}
			m.Set("provider", provider)
			m.Set("region", region)
			m.Set("endpoint", spec.Endpoint)
			// Static per-call credentials. Never consult AWS environment, profiles,
			// metadata services or shared credential/config files.
			m.Set("env_auth", "false")
			m.Set("access_key_id", spec.AccessKey)
			m.Set("secret_access_key", spec.SecretKey)
			m.Set("session_token", "")
			if spec.Endpoint != "" {
				m.Set("force_path_style", "true")
				// AWS's trailer checksum path requires HTTPS. With a custom
				// HTTP endpoint use rclone's documented non-seeking signer.
				if strings.HasPrefix(spec.Endpoint, "http://") {
					m.Set("use_unsigned_payload", "true")
				}
			}
		}
		if spec.Kind != "s3" && spec.Pass != "" {
			obscured, err := obscure.Obscure(spec.Pass)
			if err != nil {
				return nil, secrets, err
			}
			secrets = append(secrets, obscured)
			m.Set("pass", obscured)
		}
		info, err := fs.Find(spec.Kind)
		if err != nil {
			return nil, secrets, err
		}
		opened, err := info.NewFs(ctx, "wharf-"+spec.Kind, root, backendConfig(info, m))
		if errors.Is(err, fs.ErrorIsFile) && opened != nil {
			return opened, secrets, nil
		}
		return opened, secrets, err
	default:
		return nil, secrets, fmt.Errorf("unsupported location")
	}
}

var errFingerprintRequired = errors.New("sftp host key is not trusted")

func secretValues(spec spec) []string {
	var out []string
	for _, value := range []string{spec.Pass, spec.KeyPEM, spec.KeyPass, spec.AccessKey, spec.SecretKey} {
		if len(value) >= 3 {
			out = append(out, value)
		}
	}
	return out
}

func objectInfo(ctx context.Context, f fs.Fs, remote string) (exists bool, size int64, isDir bool, err error) {
	if remote == "" {
		return true, -1, true, nil
	}
	obj, err := f.NewObject(ctx, remote)
	if err == nil {
		return true, obj.Size(), false, nil
	}
	if errors.Is(err, fs.ErrorNotAFile) || errors.Is(err, fs.ErrorIsDir) {
		return true, -1, true, nil
	}
	if errors.Is(err, fs.ErrorObjectNotFound) {
		return false, -1, false, nil
	}
	// A directory is not an object on some backends.
	if entries, listErr := f.List(ctx, remote); listErr == nil {
		_ = entries
		return true, -1, true, nil
	}
	// Some SMB servers return a status which is not wrapped as
	// ErrorObjectNotFound. A successful parent listing establishes absence
	// without treating an auth/permission/stat error as "safe to overwrite".
	parent := path.Dir(remote)
	if parent == "." {
		parent = ""
	}
	if entries, listErr := f.List(ctx, parent); listErr == nil {
		for _, entry := range entries {
			matches := path.Base(entry.Remote()) == path.Base(remote)
			if f.Features().CaseInsensitive {
				matches = strings.EqualFold(path.Base(entry.Remote()), path.Base(remote))
			}
			if matches {
				_, dir := entry.(fs.Directory)
				return true, entry.Size(), dir, nil
			}
		}
		return false, -1, false, nil
	}
	lower := strings.ToLower(err.Error())
	if strings.Contains(lower, "is a directory") || strings.Contains(lower, "not a file") {
		return true, -1, true, nil
	}
	return false, -1, false, err
}

func cleanRemote(p string) (string, error) {
	if strings.Contains(p, "\\") {
		return "", errors.New("invalid path")
	}
	p = strings.Trim(p, "/")
	if p == "" || p == "." {
		return "", nil
	}
	var parts []string
	for _, part := range strings.Split(p, "/") {
		if part == "" || part == "." {
			continue
		}
		if part == ".." || strings.Contains(part, "\x00") {
			return "", errors.New("invalid path")
		}
		parts = append(parts, part)
	}
	return strings.Join(parts, "/"), nil
}

func classify(err error, secrets []string) (code, message string) {
	if err == nil {
		return "", ""
	}
	switch err {
	case errSourceChanged:
		return "source-changed", err.Error()
	case errDestinationChanged:
		return "destination-changed", err.Error()
	case errLongComponent:
		return "name-too-long", err.Error()
	case errVerifyTransfer:
		return "verification-failed", err.Error()
	case errMoveCopyUnverified:
		return "move-copy-unverified", err.Error()
	case errMoveUnavailable:
		return "move-unavailable", err.Error()
	}
	if errors.Is(err, errFingerprintRequired) {
		return "fingerprint", ""
	}
	if errors.Is(err, context.Canceled) {
		return "canceled", ""
	}
	if errors.Is(err, context.DeadlineExceeded) || errors.Is(err, fs.ErrorPermissionDenied) {
		if errors.Is(err, fs.ErrorPermissionDenied) {
			return "denied", "You don't have permission to open this folder."
		}
		return "timeout", "The server didn't respond."
	}
	if errors.Is(err, fs.ErrorObjectNotFound) || errors.Is(err, fs.ErrorDirNotFound) {
		return "notfound", "It may have been moved or deleted."
	}
	var netErr net.Error
	if errors.As(err, &netErr) && netErr.Timeout() {
		return "timeout", "The server didn't respond."
	}
	msg := strings.ToLower(err.Error())
	switch {
	case strings.Contains(msg, "host key mismatch"), strings.Contains(msg, "no key is pinned"):
		return "fingerprint-changed", ""
	case strings.Contains(msg, "unable to authenticate"),
		strings.Contains(msg, "authentication failed"),
		strings.Contains(msg, "logon failure"),
		strings.Contains(msg, "status_logon_failure"),
		strings.Contains(msg, "bad user name or password"),
		strings.Contains(msg, "invalid password"):
		return "auth", "Check the sign-in details."
	case strings.Contains(msg, "permission denied"), strings.Contains(msg, "access is denied"), strings.Contains(msg, "forbidden"):
		return "denied", "You don't have permission to open this folder."
	case strings.Contains(msg, "no such file"), strings.Contains(msg, "not found"), strings.Contains(msg, "no such directory"), strings.Contains(msg, "object not found"):
		return "notfound", "It may have been moved or deleted."
	case strings.Contains(msg, "network is unreachable"), strings.Contains(msg, "network unreachable"):
		return "offline", "Connect to a network, then try again."
	case strings.Contains(msg, "i/o timeout"), strings.Contains(msg, "timed out"), strings.Contains(msg, "connection refused"), strings.Contains(msg, "connection reset"), strings.Contains(msg, "no route to host"):
		return "timeout", "The server didn't respond."
	default:
		return "other", scrub(err.Error(), secrets)
	}
}

func scrub(message string, secrets []string) string {
	for _, secret := range secrets {
		if len(secret) >= 3 {
			message = strings.ReplaceAll(message, secret, "[redacted]")
		}
	}
	if i := strings.Index(message, "-----BEGIN"); i >= 0 {
		message = message[:i] + "[redacted]"
	}
	message = strings.TrimSpace(message)
	if message == "" {
		return "Try again."
	}
	if len(message) > 300 {
		message = message[:300]
	}
	return message
}

func okData(data any) string {
	body, err := json.Marshal(map[string]any{"ok": true, "data": data})
	if err != nil {
		return `{"ok":false,"code":"other","error":"couldn't encode the result"}`
	}
	return string(body)
}

func fail(code, message string, data any) string {
	return failData(code, message, data)
}

func failData(code, message string, data any) string {
	payload := map[string]any{"ok": false, "code": code}
	if message != "" {
		payload["error"] = scrub(message, nil)
	}
	if data != nil {
		payload["data"] = data
	}
	body, err := json.Marshal(payload)
	if err != nil {
		return `{"ok":false,"code":"other","error":"couldn't encode the result"}`
	}
	return string(body)
}

// Guard self-copy/move even when different saved locations point to the same root.
func sameTarget(a, b spec, src, dst string) bool {
	if a.Kind != b.Kind {
		return false
	}
	if a.Kind == "local" {
		left, _ := filepath.Abs(filepath.Join(a.Root, src))
		right, _ := filepath.Abs(filepath.Join(b.Root, dst))
		leftInfo, leftErr := os.Stat(left)
		rightInfo, rightErr := os.Stat(right)
		if leftErr == nil && rightErr == nil && os.SameFile(leftInfo, rightInfo) {
			return true
		}
		if real, err := filepath.EvalSymlinks(left); err == nil {
			left = real
		}
		if real, err := filepath.EvalSymlinks(right); err == nil {
			right = real
		}
		return left == right
	}
	if a.Kind == "webdav" {
		left, leftErr := url.Parse(a.URL)
		right, rightErr := url.Parse(b.URL)
		if leftErr != nil || rightErr != nil {
			return false
		}
		return serviceAuthority(left) == serviceAuthority(right) && path.Join(left.Path, a.Root, src) == path.Join(right.Path, b.Root, dst)
	}
	if a.Kind == "s3" && s3Identity(a.Endpoint) != s3Identity(b.Endpoint) {
		return false
	}
	if a.Kind == "ftp" {
		if a.Port == "" {
			a.Port = "21"
		}
		if b.Port == "" {
			b.Port = "21"
		}
	}
	if !strings.EqualFold(a.Host, b.Host) || a.Port != b.Port || a.User != b.User || !strings.EqualFold(a.Share, b.Share) {
		return false
	}
	left := path.Join(a.Root, src)
	right := path.Join(b.Root, dst)
	if a.Kind == "smb" {
		return strings.EqualFold(left, right)
	}
	return left == right
}

func knownBool(known, value bool) any {
	if !known {
		return nil
	}
	return value
}

// Direct NewFs calls need registered defaults (including SFTP's subsystem).
// Read only these defaults plus the explicit in-memory settings. No config file,
// environment overrides, or config setter ever receives credentials.
func backendConfig(info *fs.RegInfo, explicit configmap.Simple) *configmap.Map {
	defaults := configmap.Simple{}
	for _, option := range info.Options {
		defaults[option.Name] = option.String()
	}
	mapper := configmap.New()
	mapper.AddGetter(explicit, configmap.PriorityNormal)
	mapper.AddGetter(defaults, configmap.PriorityDefault)
	return mapper
}

// Credentials belong in explicit fields, never in a persisted URL or its query.
func serviceURL(raw string) error {
	parsed, err := url.Parse(raw)
	if err != nil || parsed.Host == "" || (parsed.Scheme != "http" && parsed.Scheme != "https") || parsed.User != nil || parsed.RawQuery != "" || parsed.Fragment != "" {
		return errors.New("Enter an HTTP or HTTPS service URL without credentials, query, or fragment.")
	}
	return nil
}

func serviceAuthority(u *url.URL) string {
	port := u.Port()
	scheme := strings.ToLower(u.Scheme)
	if (scheme == "http" && port == "80") || (scheme == "https" && port == "443") {
		port = ""
	}
	return scheme + "://" + strings.ToLower(u.Hostname()) + ":" + port
}

func s3Identity(endpoint string) string {
	if endpoint == "" {
		return "aws"
	}
	u, err := url.Parse(endpoint)
	if err != nil {
		return endpoint
	}
	host := strings.ToLower(u.Hostname())
	// AWS bucket identity is independent of its regional/global service address.
	if (host == "s3.amazonaws.com" || (strings.HasPrefix(host, "s3.") || strings.HasPrefix(host, "s3-")) && (strings.HasSuffix(host, ".amazonaws.com") || strings.HasSuffix(host, ".amazonaws.com.cn"))) && strings.Trim(u.Path, "/") == "" {
		return "aws"
	}
	return serviceAuthority(u) + "/" + strings.Trim(u.Path, "/")
}
