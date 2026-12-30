package engine

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"github.com/rclone/rclone/fs"
	"golang.org/x/sys/unix"
)

func confirmedDelete(t *testing.T, location *spec, dir bool) request {
	t.Helper()
	var st unix.Stat_t
	if err := unix.Lstat(filepath.Join(location.Root, "x"), &st); err != nil {
		t.Fatal(err)
	}
	id := &localDeleteIdentity{
		Device: int64(st.Dev), Inode: uint64(st.Ino), ChangedSeconds: st.Ctim.Sec, ChangedNanoseconds: st.Ctim.Nsec,
	}
	if dir {
		id.DirectoryStamp = id.directoryStamp()
	}
	return request{Op: "delete", Spec: location, Path: "x", IsDir: dir, ExpectedLocalDelete: id}
}

func TestLocalDeleteQueuedBehindReplaceMove(t *testing.T) {
	r := localRequest(t, "move", true)
	src, dst := filepath.Join(r.Src.Root, "x"), filepath.Join(r.Dst.Root, "x")
	writeFile(t, dst, "older", 0o600)
	tr := &transfer{id: t.Name(), action: r.Action, state: "waiting", ctx: context.Background()}
	var deleted chan string
	checkStagedCopy = func(stage string) {
		expectText(t, stage, "first")
		expectText(t, dst, "older")
		// Confirmation and its last preflight both succeed while Move is
		// paused. Queue that exact request, not one built after publication.
		req := confirmedDelete(t, r.Dst, false)
		if !req.ExpectedLocalDelete.matches(*r.Dst, "x", false) {
			t.Fatal("old destination failed preflight")
		}
		payload, err := json.Marshal(req)
		if err != nil {
			t.Fatal(err)
		}
		deleted = make(chan string, 1)
		queued := make(chan bool)
		go func() {
			if mutationMu.TryLock() {
				mutationMu.Unlock()
				queued <- false
				return
			}
			queued <- true
			deleted <- Call(string(payload))
		}()
		if !<-queued {
			t.Fatal("Move did not hold the removal lock")
		}
	}
	defer func() { checkStagedCopy = nil }()
	runTransfer(tr, *r.Src, *r.Dst, "x", "x", true)
	if _, err := os.Stat(src); tr.state != "completed" || !os.IsNotExist(err) {
		t.Fatalf("move did not remove the original: %s/%s", tr.state, tr.code)
	}
	if deleted == nil {
		t.Fatal("Move did not reach the staged-copy barrier")
	}
	if got := decode(t, <-deleted); got.OK || got.Code != "changed" {
		t.Fatalf("stale Delete: %+v", got)
	}
	expectText(t, dst, "first")
	expectClean(t, r.Dst.Root)
}

func TestLocalDeleteRequiresConfirmedIdentity(t *testing.T) {
	for _, dir := range []bool{false, true} {
		location := &spec{Kind: "local", Root: t.TempDir()}
		name := filepath.Join(location.Root, "x")
		file := name
		if dir {
			if err := os.Mkdir(name, 0o700); err != nil {
				t.Fatal(err)
			}
			file = filepath.Join(name, "child")
		}
		writeFile(t, file, "older", 0o600)
		req := confirmedDelete(t, location, dir)
		proof := req.ExpectedLocalDelete
		stale := *proof
		stale.ChangedNanoseconds ^= 1
		incomplete := *proof
		incomplete.Inode = 0
		invalid := []*localDeleteIdentity{nil, &stale, &incomplete}
		if dir {
			missing, foreign := *proof, *proof
			missing.DirectoryStamp, foreign.DirectoryStamp = "", "different-process"
			invalid = append(invalid, &missing, &foreign)
		} else {
			stamped := *proof
			stamped.DirectoryStamp = "folder"
			invalid = append(invalid, &stamped)
		}
		for _, id := range invalid {
			req.ExpectedLocalDelete = id
			if got := decode(t, deletePath(req)); got.OK || got.Code != "changed" {
				t.Fatalf("unverified Delete (dir=%v): %+v", dir, got)
			}
			expectText(t, file, "older")
		}
		req.ExpectedLocalDelete = proof
		if got := decode(t, deletePath(req)); !got.OK {
			t.Fatalf("confirmed Delete (dir=%v): %+v", dir, got)
		}
		if _, err := os.Stat(name); !os.IsNotExist(err) {
			t.Fatal("confirmed item still present")
		}
	}
}

// Exercise the player's upload verifier separately on the local fixture.
// This must never require a Move fallback or access to a real provider.
func checkLocalUpload(t *testing.T, ctx context.Context, files *localTransfer, dst spec, want string) {
	t.Helper()
	local, _, err := openFs(ctx, dst)
	if err != nil {
		t.Fatal(err)
	}
	current, err := local.NewObject(ctx, "x")
	if err != nil {
		t.Fatal(err)
	}
	if code, _ := classify(files.verifyUpload(ctx, sizeOnlyUpload{}, current), nil); code != want {
		t.Fatalf("upload: got %q, want %q", code, want)
	}
}

func TestLocalUploadMoveSameSizeChange(t *testing.T) {
	for _, change := range []string{"edit", "replace"} {
		t.Run(change, func(t *testing.T) {
			r := localRequest(t, "move", false)
			src, dst := filepath.Join(r.Src.Root, "x"), filepath.Join(r.Dst.Root, "x")
			tr := &transfer{
				id: t.Name(), action: r.Action, state: "waiting", ctx: context.Background(),
				admission: admitLocal(*r.Src, *r.Dst, "x", "x"),
			}
			files := tr.admission
			reads := 0
			watchMoveDigests(t, src, dst, func() {
				reads++
				if reads == 2 {
					expectText(t, dst, "first")
					editLocal(t, dst, "other", change == "replace") // preserve size and mtime
				}
			})
			runTransfer(tr, *r.Src, *r.Dst, "x", "x", false)
			if reads != 2 || tr.state != "failed" || tr.code != "destination-changed" || !tr.sourceKnown || !tr.sourceOK {
				t.Fatalf("reads=%d, state=%s/%s, source=%v/%v", reads, tr.state, tr.code, tr.sourceKnown, tr.sourceOK)
			}
			checkLocalUpload(t, tr.ctx, files, *r.Dst, "move-copy-unverified")
			expectText(t, src, "first")
			expectText(t, dst, "other")
			expectClean(t, r.Dst.Root)
		})
	}
}

// Preserve the precise post-publication failure. A missing local target is
// a change to the admitted destination, not a new provider lookup.
func TestLocalUploadMoveBeforeVerification(t *testing.T) {
	for _, code := range []string{"source-changed", "destination-changed"} {
		t.Run(code, func(t *testing.T) {
			r := localRequest(t, "move", false)
			src, dst := filepath.Join(r.Src.Root, "x"), filepath.Join(r.Dst.Root, "x")
			tr := &transfer{
				id: t.Name(), action: r.Action, state: "waiting", ctx: context.Background(),
				admission: admitLocal(*r.Src, *r.Dst, "x", "x"),
			}
			want := "first"
			checkAfterCopy = func() {
				expectText(t, dst, "first")
				if code == "source-changed" {
					want = "later"
					editLocal(t, src, want, true)
				} else if err := os.Remove(dst); err != nil {
					t.Fatal(err)
				}
			}
			defer func() { checkAfterCopy = nil }()
			runTransfer(tr, *r.Src, *r.Dst, "x", "x", false)
			if tr.state != "failed" || tr.code != code {
				t.Fatalf("want failed/%s, got %s/%s", code, tr.state, tr.code)
			}
			expectText(t, src, want)
		})
	}
}

// Only expose metadata already available from Copy and the final lookup.
// An attempt to Open, Hash or otherwise query this provider panics.
type sizeOnlyUpload struct{ fs.Object }

func (sizeOnlyUpload) Remote() string { return "x" }
func (sizeOnlyUpload) Size() int64    { return 5 }

func TestLocalUploadMoveUnverifiedResult(t *testing.T) {
	files := localTransfer{src: localFile{size: 5}, copied: digest([]byte("first"))}
	err := files.verifyUpload(context.Background(), sizeOnlyUpload{}, sizeOnlyUpload{})
	tr := &transfer{state: "copying", action: "move"}
	finishErr(tr, nil, err)
	if tr.state != "failed" || tr.code != "move-copy-unverified" {
		t.Fatalf("size-only upload: %s/%s", tr.state, tr.code)
	}
}
