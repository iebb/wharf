package engine

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/rclone/rclone/fs"
)

// faultFs is rclone's real local backend with failures injected into the
// calls a remote save makes, standing in for a network backend.
type faultFs struct {
	fs.Fs
	features fs.Features
	inner    fs.Fs
	put      func(ctx context.Context, in io.Reader, src fs.ObjectInfo, options ...fs.OpenOption) (fs.Object, error)
	move     func(ctx context.Context, src fs.Object, remote string) (fs.Object, error)
	remove   func(ctx context.Context, obj fs.Object) error
	moves    []string
}

type faultObject struct {
	fs.Object
	owner *faultFs
}

func (o *faultObject) Remove(ctx context.Context) error {
	if o.owner.remove != nil {
		return o.owner.remove(ctx, o.Object)
	}
	return o.Object.Remove(ctx)
}

func unwrap(obj fs.Object) fs.Object {
	if wrapped, ok := obj.(*faultObject); ok {
		return wrapped.Object
	}
	return obj
}

func newFaultFs(t *testing.T, root string) *faultFs {
	t.Helper()
	inner, _, err := openFs(context.Background(), spec{Kind: "local", Root: root})
	if err != nil {
		t.Fatal(err)
	}
	f := &faultFs{Fs: inner, inner: inner, features: *inner.Features()}
	f.features.Move = func(ctx context.Context, src fs.Object, remote string) (fs.Object, error) {
		f.moves = append(f.moves, src.Remote()+" -> "+remote)
		if f.move != nil {
			return f.move(ctx, unwrap(src), remote)
		}
		return f.innerMove(ctx, src, remote)
	}
	return f
}

func (f *faultFs) innerMove(ctx context.Context, src fs.Object, remote string) (fs.Object, error) {
	return f.inner.Features().Move(ctx, unwrap(src), remote)
}

func (f *faultFs) Features() *fs.Features { return &f.features }

func (f *faultFs) Put(ctx context.Context, in io.Reader, src fs.ObjectInfo, options ...fs.OpenOption) (fs.Object, error) {
	if f.put != nil {
		return f.put(ctx, in, src, options...)
	}
	return f.inner.Put(ctx, in, src, options...)
}

func (f *faultFs) NewObject(ctx context.Context, remote string) (fs.Object, error) {
	obj, err := f.inner.NewObject(ctx, remote)
	if err != nil || f.remove == nil {
		return obj, err
	}
	return &faultObject{Object: obj, owner: f}, nil
}

func versionOf(data []byte) *fileVersion {
	return &fileVersion{Size: int64(len(data)), SHA256: digest(data)}
}

func writeFile(t *testing.T, name, text string, mode os.FileMode) {
	t.Helper()
	if err := os.WriteFile(name, []byte(text), mode); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(name, mode); err != nil {
		t.Fatal(err)
	}
}

func expectText(t *testing.T, name, want string) {
	t.Helper()
	got, err := os.ReadFile(name)
	if err != nil {
		t.Fatalf("%s: %v", filepath.Base(name), err)
	}
	if string(got) != want {
		t.Fatalf("%s holds %q, want %q", filepath.Base(name), got, want)
	}
}

// leftovers lists the save's temporary and backup files in dir.
func leftovers(t *testing.T, dir string) []string {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, entry := range entries {
		if strings.Contains(entry.Name(), ".wharf-") {
			names = append(names, entry.Name())
		}
	}
	return names
}

func expectClean(t *testing.T, dir string) {
	t.Helper()
	if names := leftovers(t, dir); len(names) > 0 {
		t.Fatalf("files left behind: %v", names)
	}
}

type response struct {
	OK   bool           `json:"ok"`
	Code string         `json:"code"`
	Data map[string]any `json:"data"`
}

func decode(t *testing.T, raw string) response {
	t.Helper()
	var out response
	if err := json.Unmarshal([]byte(raw), &out); err != nil {
		t.Fatalf("%s: %v", raw, err)
	}
	return out
}

func callWrite(t *testing.T, sp spec, name, text string, expected *fileVersion, createOnly bool) response {
	t.Helper()
	body, _ := json.Marshal(map[string]any{
		"op": "writeText", "spec": sp, "path": name, "data": base64.StdEncoding.EncodeToString([]byte(text)),
		"expected": expected, "createOnly": createOnly,
	})
	return decode(t, Call(string(body)))
}

func withHook(t *testing.T, hook func(string)) {
	saveHook = hook
	t.Cleanup(func() { saveHook = nil })
}

// --- Local saves ----------------------------------------------------------

func TestSaveLocalKeepsPrivateAndExecutableModes(t *testing.T) {
	dir := t.TempDir()
	sp := spec{Kind: "local", Root: dir}
	for name, mode := range map[string]os.FileMode{"secret.env": 0o600, "run.sh": 0o755, "group.txt": 0o640} {
		file := filepath.Join(dir, name)
		writeFile(t, file, "old\n", mode)
		got := callWrite(t, sp, name, "new text\n", versionOf([]byte("old\n")), false)
		if !got.OK || got.Data["method"] != "rename" {
			t.Fatalf("%s: %+v", name, got)
		}
		expectText(t, file, "new text\n")
		info, _ := os.Stat(file)
		if info.Mode().Perm() != mode {
			t.Fatalf("%s: mode %o, want %o", name, info.Mode().Perm(), mode)
		}
	}
	expectClean(t, dir)
}

func TestSaveLocalRefusesChangeDuringUpload(t *testing.T) {
	dir := t.TempDir()
	file := filepath.Join(dir, "a.txt")
	writeFile(t, file, "opened", 0o644)
	withHook(t, func(string) { writeFile(t, file, "changed elsewhere", 0o644) })
	got := callWrite(t, spec{Kind: "local", Root: dir}, "a.txt", "mine", versionOf([]byte("opened")), false)
	if got.OK || got.Code != "changed" || got.Data["sha256"] != digest([]byte("changed elsewhere")) {
		t.Fatalf("%+v", got)
	}
	expectText(t, file, "changed elsewhere")
	expectClean(t, dir)
}

func TestSaveLocalCopyNeverReplacesANameTakenDuringUpload(t *testing.T) {
	dir := t.TempDir()
	file := filepath.Join(dir, "copy.txt")
	withHook(t, func(string) { writeFile(t, file, "someone else's", 0o644) })
	got := callWrite(t, spec{Kind: "local", Root: dir}, "copy.txt", "draft", nil, true)
	if got.OK || got.Code != "exists" {
		t.Fatalf("%+v", got)
	}
	expectText(t, file, "someone else's")
	expectClean(t, dir)

	saveHook = nil
	got = callWrite(t, spec{Kind: "local", Root: dir}, "new.txt", "draft", nil, true)
	if !got.OK || got.Data["method"] != "link" {
		t.Fatalf("%+v", got)
	}
	expectText(t, filepath.Join(dir, "new.txt"), "draft")
	expectClean(t, dir)
}

func TestSaveLocalHonoursReadOnlyFile(t *testing.T) {
	dir := t.TempDir()
	file := filepath.Join(dir, "locked.txt")
	writeFile(t, file, "locked", 0o444)
	got := callWrite(t, spec{Kind: "local", Root: dir}, "locked.txt", "nope", nil, false)
	if got.OK || got.Code != "denied" {
		t.Fatalf("%+v", got)
	}
	expectText(t, file, "locked")
	expectClean(t, dir)
}

// --- Remote saves (rclone backend with injected failures) -----------------

func TestSaveRemoteRefusedRenameKeepsOriginal(t *testing.T) {
	dir := t.TempDir()
	f := newFaultFs(t, dir)
	writeFile(t, filepath.Join(dir, "a.txt"), "original", 0o644)
	f.move = func(context.Context, fs.Object, string) (fs.Object, error) {
		return nil, errors.New("permission denied")
	}
	_, err := saveRemote(context.Background(), f, "a.txt", &textSave{data: []byte("new"), expected: versionOf([]byte("original"))}, saveOptions{})
	if got := decode(t, saveFailure(err, nil)); got.Code != "denied" {
		t.Fatalf("%+v", got)
	}
	if len(f.moves) != 1 {
		t.Fatalf("a refused rename must not be retried another way: %v", f.moves)
	}
	expectText(t, filepath.Join(dir, "a.txt"), "original")
	expectClean(t, dir)
}

// SMB-like: renaming onto an existing name is refused, so the original is
// moved aside first and removed only once the new text is in place.
func TestSaveRemoteSwapWhenRenameOntoExistingIsRefused(t *testing.T) {
	dir := t.TempDir()
	f := newFaultFs(t, dir)
	writeFile(t, filepath.Join(dir, "a.txt"), "original", 0o644)
	f.move = func(ctx context.Context, src fs.Object, remote string) (fs.Object, error) {
		if _, err := os.Stat(filepath.Join(dir, remote)); err == nil {
			return nil, errors.New("STATUS_OBJECT_NAME_COLLISION")
		}
		return f.innerMove(ctx, src, remote)
	}
	result, err := saveRemote(context.Background(), f, "a.txt", &textSave{data: []byte("new"), expected: versionOf([]byte("original"))}, saveOptions{})
	if err != nil || result["method"] != "backup-rename" {
		t.Fatalf("%v %v", result, err)
	}
	expectText(t, filepath.Join(dir, "a.txt"), "new")
	expectClean(t, dir)
}

func TestSaveRemoteSwapRollsBackWhenNewTextCantMoveIn(t *testing.T) {
	dir := t.TempDir()
	f := newFaultFs(t, dir)
	writeFile(t, filepath.Join(dir, "a.txt"), "original", 0o644)
	f.move = func(ctx context.Context, src fs.Object, remote string) (fs.Object, error) {
		if strings.Contains(src.Remote(), ".wharf-") && !strings.Contains(src.Remote(), "original") {
			return nil, errors.New("connection reset by peer")
		}
		return f.innerMove(ctx, src, remote)
	}
	_, err := saveRemote(context.Background(), f, "a.txt", &textSave{data: []byte("new")}, saveOptions{swap: true})
	if got := decode(t, saveFailure(err, nil)); got.OK || got.Code != "timeout" {
		t.Fatalf("%+v", got)
	}
	expectText(t, filepath.Join(dir, "a.txt"), "original")
	expectClean(t, dir)
}

func TestSaveRemoteFailedRollbackReportsBothFiles(t *testing.T) {
	dir := t.TempDir()
	f := newFaultFs(t, dir)
	writeFile(t, filepath.Join(dir, "a.txt"), "original", 0o644)
	calls := 0
	f.move = func(ctx context.Context, src fs.Object, remote string) (fs.Object, error) {
		calls++
		if calls == 1 {
			return f.innerMove(ctx, src, remote) // the original moves aside
		}
		return nil, errors.New("connection reset by peer")
	}
	_, err := saveRemote(context.Background(), f, "a.txt", &textSave{data: []byte("new")}, saveOptions{swap: true})
	got := decode(t, saveFailure(err, nil))
	temp, _ := got.Data["tempName"].(string)
	backup, _ := got.Data["backupName"].(string)
	if got.Code != "partial" || temp == "" || backup == "" {
		t.Fatalf("%+v", got)
	}
	expectText(t, filepath.Join(dir, temp), "new")
	expectText(t, filepath.Join(dir, backup), "original")
}

func TestSaveRemoteRefusesChangeDuringUpload(t *testing.T) {
	dir := t.TempDir()
	f := newFaultFs(t, dir)
	file := filepath.Join(dir, "a.txt")
	writeFile(t, file, "opened", 0o644)
	f.put = func(ctx context.Context, in io.Reader, src fs.ObjectInfo, options ...fs.OpenOption) (fs.Object, error) {
		obj, err := f.inner.Put(ctx, in, src, options...)
		writeFile(t, file, "changed elsewhere", 0o644)
		return obj, err
	}
	_, err := saveRemote(context.Background(), f, "a.txt", &textSave{data: []byte("mine"), expected: versionOf([]byte("opened"))}, saveOptions{})
	if got := decode(t, saveFailure(err, nil)); got.Code != "changed" {
		t.Fatalf("%+v", got)
	}
	expectText(t, file, "changed elsewhere")
	expectClean(t, dir)
}

// On the swap path the original renamed aside is itself checked, closing
// the gap between the last check and that rename.
func TestSaveRemoteSwapRestoresChangeMadeJustBeforeTheRename(t *testing.T) {
	dir := t.TempDir()
	f := newFaultFs(t, dir)
	file := filepath.Join(dir, "a.txt")
	writeFile(t, file, "opened", 0o644)
	f.move = func(ctx context.Context, src fs.Object, remote string) (fs.Object, error) {
		if src.Remote() == "a.txt" {
			writeFile(t, file, "changed elsewhere", 0o644)
		}
		return f.innerMove(ctx, src, remote)
	}
	_, err := saveRemote(context.Background(), f, "a.txt", &textSave{data: []byte("mine"), expected: versionOf([]byte("opened"))}, saveOptions{swap: true})
	if got := decode(t, saveFailure(err, nil)); got.Code != "changed" {
		t.Fatalf("%+v", got)
	}
	expectText(t, file, "changed elsewhere")
	expectClean(t, dir)
}

func TestSaveRemoteCopyRefusesNameTakenDuringUpload(t *testing.T) {
	dir := t.TempDir()
	f := newFaultFs(t, dir)
	file := filepath.Join(dir, "copy.txt")
	f.put = func(ctx context.Context, in io.Reader, src fs.ObjectInfo, options ...fs.OpenOption) (fs.Object, error) {
		obj, err := f.inner.Put(ctx, in, src, options...)
		writeFile(t, file, "someone else's", 0o644)
		return obj, err
	}
	_, err := saveRemote(context.Background(), f, "copy.txt", &textSave{data: []byte("draft"), createOnly: true}, saveOptions{})
	if got := decode(t, saveFailure(err, nil)); got.Code != "exists" {
		t.Fatalf("%+v", got)
	}
	expectText(t, file, "someone else's")
	expectClean(t, dir)
}

// The upload runs out the save's deadline. Cleanup must not reuse it.
func TestSaveRemoteTimeoutCleansUpWithFreshDeadline(t *testing.T) {
	dir := t.TempDir()
	f := newFaultFs(t, dir)
	writeFile(t, filepath.Join(dir, "a.txt"), "original", 0o644)
	f.put = func(ctx context.Context, in io.Reader, src fs.ObjectInfo, options ...fs.OpenOption) (fs.Object, error) {
		_, _ = f.inner.Put(context.Background(), in, src, options...)
		<-ctx.Done()
		return nil, ctx.Err()
	}
	// Like a network backend, nothing works on an expired context.
	f.remove = func(ctx context.Context, obj fs.Object) error {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return obj.Remove(ctx)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	_, err := saveRemote(ctx, f, "a.txt", &textSave{data: []byte("new")}, saveOptions{})
	got := decode(t, saveFailure(err, nil))
	if got.Code != "timeout" || got.Data != nil {
		t.Fatalf("%+v", got)
	}
	expectText(t, filepath.Join(dir, "a.txt"), "original")
	expectClean(t, dir)
}

func TestSaveRemoteReportsTempItCouldNotRemove(t *testing.T) {
	dir := t.TempDir()
	f := newFaultFs(t, dir)
	writeFile(t, filepath.Join(dir, "a.txt"), "original", 0o644)
	f.put = func(ctx context.Context, in io.Reader, src fs.ObjectInfo, options ...fs.OpenOption) (fs.Object, error) {
		_, _ = f.inner.Put(context.Background(), in, src, options...)
		<-ctx.Done()
		return nil, ctx.Err()
	}
	f.remove = func(context.Context, fs.Object) error { return errors.New("connection reset by peer") }
	ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	_, err := saveRemote(ctx, f, "a.txt", &textSave{data: []byte("new")}, saveOptions{})
	got := decode(t, saveFailure(err, nil))
	temp, _ := got.Data["tempName"].(string)
	if got.Code != "timeout" || got.Data["retained"] != true || temp == "" {
		t.Fatalf("%+v", got)
	}
	expectText(t, filepath.Join(dir, temp), "new")
	expectText(t, filepath.Join(dir, "a.txt"), "original")
}

// --- SFTP fixture (started by Engine/test-ios.sh) -------------------------

func TestSaveSFTPKeepsModes(t *testing.T) {
	root := os.Getenv("WHARF_SFTP_FIXTURE_ROOT")
	if root == "" {
		t.Skip("WHARF_SFTP_FIXTURE_ROOT is not set")
	}
	probe := decode(t, Call(`{"op":"probe","host":"127.0.0.1","port":"2222"}`))
	hostKey, _ := probe.Data["hostKey"].(string)
	if hostKey == "" {
		t.Fatalf("%+v", probe)
	}
	sp := spec{Kind: "sftp", Host: "127.0.0.1", Port: "2222", User: "fixture", Pass: "fixture", HostKey: hostKey}
	for name, mode := range map[string]os.FileMode{"save-secret.env": 0o600, "save-run.sh": 0o755} {
		file := filepath.Join(root, name)
		writeFile(t, file, "old\n", mode)
		got := callWrite(t, sp, name, "new text\n", versionOf([]byte("old\n")), false)
		if !got.OK {
			t.Fatalf("%s: %+v", name, got)
		}
		expectText(t, file, "new text\n")
		info, _ := os.Stat(file)
		if info.Mode().Perm() != mode {
			t.Fatalf("%s: mode %o, want %o (method %v)", name, info.Mode().Perm(), mode, got.Data["method"])
		}
		os.Remove(file)
	}
	expectClean(t, root)
}
