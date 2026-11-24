// Package engine is the in-process rclone bridge for Wharf.
// Passwords stay in memory for the call. This package never writes them to
// config, logs, or a loopback URL. No range server is started.
package engine

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"path"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/rclone/rclone/backend/local"
	"github.com/rclone/rclone/backend/sftp"
	"github.com/rclone/rclone/backend/smb"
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
	_ = local.NewFs
	_ = sftp.NewFs
	_ = smb.NewFs
)

func init() {
	ci := fs.GetConfig(context.Background())
	ci.LogLevel = fs.LogLevelOff
	// rclone's operations package imports the crypt backend. Keep it out of
	// the registry so the app cannot open it. local, sftp, and smb stay.
	allowed := map[string]bool{"local": true, "sftp": true, "smb": true}
	kept := fs.Registry[:0]
	for _, item := range fs.Registry {
		if allowed[item.Name] {
			kept = append(kept, item)
		}
	}
	fs.Registry = kept
}

type spec struct {
	Kind    string `json:"kind"`
	Root    string `json:"root"`
	Host    string `json:"host"`
	Port    string `json:"port"`
	User    string `json:"user"`
	Pass    string `json:"pass"`
	KeyPEM  string `json:"keyPEM"`
	KeyPass string `json:"keyPass"`
	HostKey string `json:"hostKey"`
	Share   string `json:"share"`
	Guest   bool   `json:"guest"`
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
	sourceOK    bool
	destExists  bool
	destBytes   int64
	newNames    []string
	resumes     bool
	background  bool
	stats       *accounting.StatsInfo
}

var (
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
			"rangeServer":          false,
		})
	case "probe":
		return probe(req)
	case "list":
		return list(req)
	case "mkdir":
		return mkdir(req)
	case "rename":
		return rename(req)
	case "delete":
		return deletePath(req)
	case "stat":
		return stat(req)
	case "transferStart":
		return transferStart(req)
	case "transferStatus":
		return transferStatus(req.ID)
	case "transferCancel":
		return transferCancel(req.ID)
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
		User: "wharf",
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
	if req.IsDir {
		err = operations.Purge(ctx, f, remote)
	} else {
		obj, objErr := f.NewObject(ctx, remote)
		if objErr != nil {
			err = objErr
		} else {
			err = obj.Remove(ctx)
		}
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

func simple(req request, fn func(context.Context, fs.Fs, string) error) string {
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
	if err = fn(ctx, f, remote); err != nil {
		code, msg := classify(err, secrets)
		return fail(code, msg, nil)
	}
	return okData(map[string]any{})
}

func transferStart(req request) string {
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

func runTransfer(tr *transfer, srcSpec, dstSpec spec, srcPath, dstPath string, replace bool) {
	defer func() {
		if recover() != nil {
			tr.mu.Lock()
			if tr.state == "waiting" || tr.state == "copying" || tr.state == "moving" {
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
	ctx, ci := fs.AddConfig(tr.ctx)
	ci.LowLevelRetries = 2
	ci.Timeout = 0
	ci.CheckSum = false
	group := "wharf-" + tr.id
	ctx = accounting.WithStatsGroup(ctx, group)
	stats := accounting.Stats(ctx)
	tr.mu.Lock()
	tr.stats = stats
	tr.mu.Unlock()

	srcFs, secrets, err := openFs(ctx, srcSpec)
	if err != nil {
		finishErr(tr, secrets, err)
		return
	}
	dstFs, dstSecrets, err := openFs(ctx, dstSpec)
	secrets = append(secrets, dstSecrets...)
	if err != nil {
		finishErr(tr, secrets, err)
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
	existed, _, _, _ := objectInfo(ctx, dstFs, dstPath)
	if existed && !replace {
		tr.mu.Lock()
		tr.state = "failed"
		tr.code = "exists"
		tr.errText = "An item with that name already exists here."
		tr.mu.Unlock()
		return
	}
	srcObj, err := srcFs.NewObject(ctx, srcPath)
	if err != nil {
		finishErr(tr, secrets, err)
		return
	}
	total := srcObj.Size()
	tr.mu.Lock()
	if total >= 0 {
		tr.total = total
		tr.hasTotal = true
	}
	tr.mu.Unlock()
	var dstObj fs.Object
	if existed && replace {
		dstObj, _ = dstFs.NewObject(ctx, dstPath)
	}
	stop := make(chan struct{})
	go func() {
		ticker := time.NewTicker(200 * time.Millisecond)
		defer ticker.Stop()
		for {
			select {
			case <-stop:
				return
			case <-ticker.C:
				n := stats.GetBytes()
				if pending := stats.GetBytesWithPending(); pending > n {
					n = pending
				}
				tr.mu.Lock()
				if n > tr.bytes {
					tr.bytes = n
				}
				tr.mu.Unlock()
			}
		}
	}()
	_, err = operations.Copy(ctx, dstFs, dstObj, dstPath, srcObj)
	close(stop)
	n := stats.GetBytes()
	if pending := stats.GetBytesWithPending(); pending > n {
		n = pending
	}
	tr.mu.Lock()
	if n > tr.bytes {
		tr.bytes = n
	}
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
		if tr.ctx.Err() != nil {
			tr.mu.Lock()
			tr.state = "canceled"
			tr.code = "canceled"
			tr.mu.Unlock()
			recordOutcome(tr, srcFs, dstFs, srcPath, dstPath, before)
			return
		}
		setState("moving")
		delCtx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
		delErr := srcObj.Remove(delCtx)
		cancel()
		recordOutcome(tr, srcFs, dstFs, srcPath, dstPath, before)
		if delErr != nil {
			tr.mu.Lock()
			tr.state = "failed"
			tr.code = "source-delete"
			tr.errText = scrub(delErr.Error(), secrets)
			tr.mu.Unlock()
			return
		}
	}
	tr.mu.Lock()
	tr.state = "completed"
	tr.code = ""
	if tr.hasTotal && tr.bytes < tr.total {
		tr.bytes = tr.total
	}
	tr.mu.Unlock()
}

func recordOutcome(tr *transfer, srcFs, dstFs fs.Fs, srcPath, dstPath string, before map[string]bool) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	sourceOK, _, _, _ := objectInfo(ctx, srcFs, srcPath)
	destExists, destBytes, _, _ := objectInfo(ctx, dstFs, dstPath)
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
	tr.sourceOK = sourceOK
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

func transferStatus(id string) string {
	transfersMu.Lock()
	tr := transfers[id]
	transfersMu.Unlock()
	if tr == nil {
		return fail("other", "transfer not found", nil)
	}
	tr.mu.Lock()
	defer tr.mu.Unlock()
	if tr.stats != nil && (tr.state == "copying" || tr.state == "moving" || tr.state == "waiting") {
		n := tr.stats.GetBytes()
		if pending := tr.stats.GetBytesWithPending(); pending > n {
			n = pending
		}
		if n > tr.bytes {
			tr.bytes = n
		}
	}
	return okData(map[string]any{
		"id":                   tr.id,
		"state":                tr.state,
		"bytes":                tr.bytes,
		"total":                tr.total,
		"hasTotal":             tr.hasTotal,
		"error":                tr.errText,
		"code":                 tr.code,
		"sourcePresent":        tr.sourceOK,
		"destinationExists":    tr.destExists,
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
	tr.cancel()
	return okData(map[string]any{"id": id})
}

func openFs(ctx context.Context, spec spec) (fs.Fs, []string, error) {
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
		opened, err := f.NewFs(ctx, "wharf-local", root, configmap.Simple{})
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
		info, err := fs.Find("sftp")
		if err != nil {
			return nil, secrets, err
		}
		root := strings.Trim(spec.Root, "/")
		opened, err := info.NewFs(ctx, "wharf-sftp", root, m)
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
		opened, err := info.NewFs(ctx, "wharf-smb", root, m)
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
	for _, value := range []string{spec.Pass, spec.KeyPEM, spec.KeyPass} {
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
	lower := strings.ToLower(err.Error())
	if strings.Contains(lower, "is a directory") || strings.Contains(lower, "not a file") {
		return true, -1, true, nil
	}
	return false, -1, false, err
}

func cleanRemote(p string) (string, error) {
	p = strings.TrimSpace(p)
	p = strings.ReplaceAll(p, "\\", "/")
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
