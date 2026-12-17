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
	updates  int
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

func (o *faultObject) Update(ctx context.Context, in io.Reader, src fs.ObjectInfo, options ...fs.OpenOption) error {
	o.owner.updates++
	return o.Object.Update(ctx, in, src, options...)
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
		var obj fs.Object
		var err error
		if f.move != nil {
			obj, err = f.move(ctx, unwrap(src), remote)
		} else {
			obj, err = f.innerMove(ctx, src, remote)
		}
		if obj != nil && f.remove != nil {
			obj = &faultObject{Object: unwrap(obj), owner: f}
		}
		return obj, err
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

func TestSaveLocalLongName(t *testing.T) {
	dir := t.TempDir()
	sp := spec{Kind: "local", Root: dir}
	name := strings.Repeat("n", 250) + ".txt"
	if got := callWrite(t, sp, name, "first", nil, true); !got.OK {
		t.Fatalf("create: %+v", got)
	}
	if got := callWrite(t, sp, name, "next", versionOf([]byte("first")), false); !got.OK {
		t.Fatalf("replace: %+v", got)
	}
	expectText(t, filepath.Join(dir, name), "next")
	expectClean(t, dir)
}

func TestSaveLocalRejectsCorruptStage(t *testing.T) {
	dir := t.TempDir()
	sp := spec{Kind: "local", Root: dir}
	file := filepath.Join(dir, "note")
	writeFile(t, file, "first", 0o600)
	withHook(t, func(string) {
		names := leftovers(t, dir)
		if len(names) != 1 {
			t.Fatalf("expected a private stage, got %v", names)
		}
		editLocal(t, filepath.Join(dir, names[0]), "other", false)
	})
	if got := callWrite(t, sp, "note", "later", versionOf([]byte("first")), false); got.OK {
		t.Fatalf("published corrupt stage: %+v", got)
	}
	expectText(t, file, "first")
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

// Another client creates the name while the original is aside. Rolling
// back must keep that file and report where the original and the new text
// are, not rename the original over it.
func TestSaveRemoteRollbackNeverReplacesANameTakenMeanwhile(t *testing.T) {
	dir := t.TempDir()
	f := newFaultFs(t, dir)
	file := filepath.Join(dir, "a.txt")
	writeFile(t, file, "original", 0o644)
	f.move = func(ctx context.Context, src fs.Object, remote string) (fs.Object, error) {
		if strings.Contains(src.Remote(), ".wharf-") && !strings.Contains(src.Remote(), "original") {
			writeFile(t, file, "someone else's", 0o644)
			return nil, errors.New("connection reset by peer")
		}
		return f.innerMove(ctx, src, remote)
	}
	_, err := saveRemote(context.Background(), f, "a.txt", &textSave{data: []byte("new")}, saveOptions{swap: true})
	got := decode(t, saveFailure(err, nil))
	temp, _ := got.Data["tempName"].(string)
	backup, _ := got.Data["backupName"].(string)
	if got.Code != "partial" || temp == "" || backup == "" {
		t.Fatalf("%+v", got)
	}
	expectText(t, file, "someone else's")
	expectText(t, filepath.Join(dir, backup), "original")
	expectText(t, filepath.Join(dir, temp), "new")
}

// The save succeeds but the original moved aside can't be removed: the
// result names it.
func TestSaveRemoteReportsLeftoverAfterSuccess(t *testing.T) {
	dir := t.TempDir()
	f := newFaultFs(t, dir)
	writeFile(t, filepath.Join(dir, "a.txt"), "original", 0o644)
	f.remove = func(ctx context.Context, obj fs.Object) error {
		if strings.Contains(obj.Remote(), "wharf-original") {
			return errors.New("connection reset by peer")
		}
		return obj.Remove(ctx)
	}
	result, err := saveRemote(context.Background(), f, "a.txt", &textSave{data: []byte("new"), expected: versionOf([]byte("original"))}, saveOptions{swap: true})
	leftover, _ := result["leftover"].(string)
	if err != nil || leftover == "" || !strings.Contains(leftover, "wharf-original") {
		t.Fatalf("%v %v", result, err)
	}
	expectText(t, filepath.Join(dir, "a.txt"), "new")
	expectText(t, filepath.Join(dir, leftover), "original")
}

// A server that refuses chmod and creates files 0644.
type noChmod struct{ dir string }

func (m noChmod) create(name string) error {
	p := filepath.Join(m.dir, name)
	file, err := os.OpenFile(p, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644)
	if err != nil {
		return err
	}
	file.Close()
	return os.Chmod(p, 0o644)
}
func (noChmod) chmod(string, os.FileMode) error          { return errors.New("operation unsupported") }
func (m noChmod) lstat(name string) (os.FileInfo, error) { return os.Lstat(filepath.Join(m.dir, name)) }

func TestSaveKeepModeRefusesTempMoreOpenThanOriginal(t *testing.T) {
	dir := t.TempDir()
	f := newFaultFs(t, dir)
	file := filepath.Join(dir, "group.txt")
	writeFile(t, file, "original", 0o640)
	var opt saveOptions
	opt.createTemp, opt.finishTemp = keepMode(noChmod{dir: dir}, 0o640)
	// Wrap objects so writes into the temporary file are counted.
	f.remove = func(ctx context.Context, obj fs.Object) error { return obj.Remove(ctx) }
	f.put = func(context.Context, io.Reader, fs.ObjectInfo, ...fs.OpenOption) (fs.Object, error) {
		t.Fatal("the draft was uploaded with Put")
		return nil, nil
	}
	_, err := saveRemote(context.Background(), f, "group.txt", &textSave{data: []byte("draft"), expected: versionOf([]byte("original"))}, opt)
	if err == nil || !strings.Contains(err.Error(), "permissions") {
		t.Fatalf("saved into a 0644 temporary file: %v", err)
	}
	if f.updates != 0 {
		t.Fatalf("the draft was written into the temporary file %d times", f.updates)
	}
	expectText(t, file, "original")
	if info, _ := os.Stat(file); info.Mode().Perm() != 0o640 {
		t.Fatalf("mode %o", info.Mode().Perm())
	}
	expectClean(t, dir)
}

func TestSaveKeepModeAcceptsTempNoMoreOpenThanOriginal(t *testing.T) {
	dir := t.TempDir()
	f := newFaultFs(t, dir)
	f.remove = func(ctx context.Context, obj fs.Object) error { return obj.Remove(ctx) }
	file := filepath.Join(dir, "group.txt")
	writeFile(t, file, "original", 0o640)
	privateServer := noChmodPrivate{noChmod{dir: dir}}
	var opt saveOptions
	opt.createTemp, opt.finishTemp = keepMode(privateServer, 0o640)
	if _, err := saveRemote(context.Background(), f, "group.txt", &textSave{data: []byte("draft"), expected: versionOf([]byte("original"))}, opt); err != nil {
		t.Fatal(err)
	}
	if f.updates != 1 {
		t.Fatalf("writes into the temporary file: %d", f.updates)
	}
	expectText(t, file, "draft")
	if info, _ := os.Stat(file); info.Mode().Perm() != 0o600 {
		t.Fatalf("mode %o", info.Mode().Perm())
	}
	expectClean(t, dir)
	// An executable original must keep its execute bits.
	_, finishExec := keepMode(privateServer, 0o750)
	if err := finishExec(context.Background(), "group.txt"); err == nil {
		t.Fatal("accepted a replacement that drops the execute bits")
	}
}

// Refuses chmod, creates files 0600.
type noChmodPrivate struct{ noChmod }

func (m noChmodPrivate) create(name string) error {
	p := filepath.Join(m.dir, name)
	if err := os.WriteFile(p, nil, 0o600); err != nil {
		return err
	}
	return os.Chmod(p, 0o600)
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
