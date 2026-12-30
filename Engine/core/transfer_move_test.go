package engine

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"github.com/rclone/rclone/fs"
)

func TestTransferMoveUnavailable(t *testing.T) {
	for _, tc := range []struct {
		src, dst string
		replace  bool
	}{
		{"sftp", "smb", false},
		{"sftp", "sftp", false}, // same scope, different name
		{"local", "sftp", false},
		{"smb", "local", true},
		{"webdav", "local", false},
		{"local", "s3", true},
		{"ftp", "local", false},
		{"future", "local", false},
		{"local", "", false},
	} {
		t.Run(tc.src+"-to-"+tc.dst, func(t *testing.T) {
			r := localRequest(t, "move", tc.replace)
			r.Op = "transferStart"
			r.Src.Kind, r.Dst.Kind = tc.src, tc.dst
			if tc.src == tc.dst {
				r.Dst, r.DstPath = r.Src, "y"
			}
			src, dst := filepath.Join(r.Src.Root, r.SrcPath), filepath.Join(r.Dst.Root, r.DstPath)
			if tc.replace {
				writeFile(t, dst, "untouched", 0o600)
			}

			// Even a regression must not open a real provider. The same fake
			// endpoints below must be usable for an explicit Copy.
			open, remove := openTransferFs, removeMoveSource
			defer func() { openTransferFs, removeMoveSource = open, remove }()
			opens, removals := 0, 0
			openTransferFs = func(ctx context.Context, sp spec) (fs.Fs, []string, error) {
				opens++
				return open(ctx, spec{Kind: "local", Root: sp.Root})
			}
			removeMoveSource = func(context.Context, fs.Object) error {
				removals++
				return os.ErrPermission
			}
			payload, err := json.Marshal(r)
			if err != nil {
				t.Fatal(err)
			}
			transfersMu.Lock()
			before := len(transfers)
			transfersMu.Unlock()
			got := decode(t, Call(string(payload)))
			if id, _ := got.Data["id"].(string); id != "" {
				t.Fatalf("dispatched Move: %+v", waitLocal(t, id))
			}
			transfersMu.Lock()
			after := len(transfers)
			transfersMu.Unlock()
			if got.OK || got.Code != "move-unavailable" || before != after {
				t.Fatalf("Move admission: %+v, jobs %d -> %d", got, before, after)
			}
			// A direct worker invocation must also stop before opening a backend.
			tr := &transfer{id: t.Name(), action: r.Action, state: "waiting", ctx: context.Background()}
			runTransfer(tr, *r.Src, *r.Dst, r.SrcPath, r.DstPath, r.Replace)
			if tr.state != "failed" || tr.code != "move-unavailable" || opens != 0 || removals != 0 {
				t.Fatalf("Move: %s/%s, opens=%d removes=%d", tr.state, tr.code, opens, removals)
			}
			expectText(t, src, "first")
			if tc.replace {
				expectText(t, dst, "untouched")
			} else if _, err := os.Lstat(dst); !os.IsNotExist(err) {
				t.Fatalf("Move wrote destination: %v", err)
			}
			expectClean(t, r.Dst.Root)

			if tc.src == "future" || tc.dst == "" {
				return
			}
			r.Action = "copy"
			status := waitLocal(t, startLocal(t, r))
			if status["state"] != "completed" || status["sourcePresent"] != true || opens != 2 || removals != 0 {
				t.Fatalf("Copy: %+v, opens=%d removes=%d", status, opens, removals)
			}
			expectText(t, src, "first")
			expectText(t, dst, "first")
		})
	}
}

func TestTransferMoveMissingEvidence(t *testing.T) {
	// Even if a worker gets local specs, it must not downgrade a missing
	// source identity/size to a comparison of the destination with itself.
	r := localRequest(t, "move", false)
	for _, missing := range []string{"source", "source-inode", "size", "destination", "destination-inode", "parent", "upload"} {
		files := admitLocal(*r.Src, *r.Dst, "x", "x")
		switch missing {
		case "source":
			files.src = localFile{size: -1}
		case "source-inode":
			files.src.ino = 0
		case "size":
			files.src.size = -1
		case "destination":
			files.dst = localFile{}
		case "destination-inode":
			files.dst.size = 0
		case "parent":
			files.parent = nil
		case "upload":
			// The old synthetic upload fixture must not bypass the Move guard.
			files = admitLocal(*r.Src, spec{Kind: "synthetic"}, "x", "x")
		}
		tr := &transfer{id: t.Name(), action: r.Action, state: "waiting", ctx: context.Background(), admission: files}
		runTransfer(tr, *r.Src, *r.Dst, "x", "x", false)
		if tr.state != "failed" || tr.code != "move-unavailable" || tr.bytes != 0 {
			t.Fatalf("missing %s: %s/%s, copied=%d", missing, tr.state, tr.code, tr.bytes)
		}
	}
	expectText(t, filepath.Join(r.Src.Root, "x"), "first")
	if _, err := os.Lstat(filepath.Join(r.Dst.Root, "x")); !os.IsNotExist(err) {
		t.Fatalf("Move wrote destination: %v", err)
	}
	expectClean(t, r.Dst.Root)
}

func TestTransferMoveMissingEndpoint(t *testing.T) {
	r := localRequest(t, "move", false)
	for _, tc := range []struct{ src, dst, code string }{
		{"missing", "x", "move-unavailable"},
		{"x", "missing/x", "notfound"},
	} {
		r.SrcPath, r.DstPath = tc.src, tc.dst
		got := decode(t, transferStart(r))
		if got.OK || got.Code != tc.code || got.Data["id"] != nil {
			t.Fatalf("expected %s without a job: %+v", tc.code, got)
		}
	}
	expectText(t, filepath.Join(r.Src.Root, "x"), "first")
	if entries, err := os.ReadDir(r.Dst.Root); err != nil || len(entries) != 0 {
		t.Fatalf("unexpected destination contents: %v, %v", entries, err)
	}
}

// Simulate the source backend observing a changed size between the worker's
// local identity check and NewObject, without actually touching either file.
type changedSizeFs struct{ fs.Fs }

type changedSizeObject struct{ fs.Object }

func (o changedSizeObject) Size() int64 { return o.Object.Size() + 1 }

func (f changedSizeFs) NewObject(ctx context.Context, remote string) (fs.Object, error) {
	obj, err := f.Fs.NewObject(ctx, remote)
	if err != nil {
		return nil, err
	}
	return changedSizeObject{obj}, nil
}

func TestLocalMoveSourceSizeMismatch(t *testing.T) {
	r := localRequest(t, "move", true)
	src, dst := filepath.Join(r.Src.Root, "x"), filepath.Join(r.Dst.Root, "x")
	writeFile(t, dst, "older", 0o600)
	open := openTransferFs
	defer func() { openTransferFs = open }()
	openTransferFs = func(ctx context.Context, sp spec) (fs.Fs, []string, error) {
		f, secrets, err := open(ctx, sp)
		if err == nil && sp.Root == r.Src.Root {
			f = changedSizeFs{f}
		}
		return f, secrets, err
	}
	tr := &transfer{id: t.Name(), action: r.Action, state: "waiting", ctx: context.Background()}
	runTransfer(tr, *r.Src, *r.Dst, "x", "x", true)
	if tr.state != "failed" || tr.code != "verification-failed" || tr.bytes != 0 || tr.hasTotal {
		t.Fatalf("size mismatch: %s/%s, copied=%d", tr.state, tr.code, tr.bytes)
	}
	expectText(t, src, "first")
	expectText(t, dst, "older")
	expectClean(t, r.Dst.Root)
}

func TestLocalMoveApprovedVersions(t *testing.T) {
	for _, change := range []string{"stable", "source", "destination", "copy-target", "ctime", "mtime", "size", "source-stamp", "destination-stamp",
		"copy-stable", "copy-swap", "copy-unverified", "copy-nonlocal", "copy-as-move"} {
		t.Run(change, func(t *testing.T) {
			r := localRequest(t, "move", true)
			src, dst := filepath.Join(r.Src.Root, "x"), filepath.Join(r.Dst.Root, "x")
			writeFile(t, dst, "older", 0o600)
			approved := func(file string) map[string]any {
				f, err := inspectLocal(file)
				if err != nil {
					t.Fatal(err)
				}
				return map[string]any{
					"identity": map[string]any{"device": int64(f.device), "inode": f.ino,
						"changedSeconds": f.ctime.Sec, "changedNanoseconds": f.ctime.Nsec},
					"size": f.size, "modifiedSeconds": f.mtime.Sec, "modifiedNanoseconds": f.mtime.Nsec,
				}
			}
			selected, replaced := approved(src), approved(dst)
			payload := map[string]any{"op": "transferStart", "action": "move", "replace": true,
				"src": r.Src, "dst": r.Dst, "srcPath": "x", "dstPath": "x",
				"expectedMoveFile": selected, "expectedReplacementFile": replaced}
			wantSrc := "first"
			switch change {
			case "copy-stable", "copy-swap", "copy-unverified", "copy-nonlocal", "copy-as-move":
				delete(payload, "expectedMoveFile")
				payload["expectedCopyFile"] = selected
				payload["action"] = "copy"
				switch change {
				case "copy-swap":
					wantSrc = "other"
					editLocal(t, src, wantSrc, true) // same size and mtime, new inode
				case "copy-unverified":
					delete(selected, "identity")
				case "copy-nonlocal":
					r.Src.Kind = "synthetic"
				case "copy-as-move":
					payload["action"] = "move"
				}
			case "source":
				editLocal(t, src, "first", true)
			case "destination", "copy-target":
				if change == "copy-target" {
					payload["action"] = "copy"
					delete(payload, "expectedMoveFile")
				}
				editLocal(t, dst, "older", true)
			case "ctime":
				selected["identity"].(map[string]any)["changedNanoseconds"] = -1
			case "mtime":
				replaced["modifiedNanoseconds"] = -1
			case "size":
				selected["size"] = 4
			case "source-stamp":
				selected["identity"].(map[string]any)["directoryStamp"] = "folder"
			case "destination-stamp":
				replaced["identity"].(map[string]any)["directoryStamp"] = "folder"
			}
			body, err := json.Marshal(payload)
			if err != nil {
				t.Fatal(err)
			}
			got := decode(t, Call(string(body)))
			id, _ := got.Data["id"].(string)
			if change == "stable" || change == "copy-stable" {
				if !got.OK || id == "" || waitLocal(t, id)["state"] != "completed" {
					t.Fatalf("approved %s failed: %+v", payload["action"], got)
				}
				if change == "copy-stable" {
					expectText(t, src, wantSrc)
				} else if _, err := os.Lstat(src); !os.IsNotExist(err) {
					t.Fatal("original not removed")
				}
				expectText(t, dst, "first")
			} else {
				if got.OK || got.Code != "changed" || id != "" {
					t.Fatalf("stale approval admitted: %+v", got)
				}
				expectText(t, src, wantSrc)
				expectText(t, dst, "older")
			}
			expectClean(t, r.Dst.Root)
		})
	}
}

func TestLocalMoveSourceRemoval(t *testing.T) {
	for _, scenario := range []string{"stable", "changed-source", "changed-destination", "error", "error-replaced", "panic-replaced"} {
		t.Run(scenario, func(t *testing.T) {
			r := localRequest(t, "move", false)
			src, dst := filepath.Join(r.Src.Root, "x"), filepath.Join(r.Dst.Root, "x")
			tr := &transfer{id: t.Name(), action: r.Action, state: "waiting", ctx: context.Background()}
			transfersMu.Lock()
			transfers[tr.id] = tr
			transfersMu.Unlock()
			defer func() {
				transfersMu.Lock()
				delete(transfers, tr.id)
				transfersMu.Unlock()
			}()
			remove := removeMoveSource
			defer func() { removeMoveSource, checkAfterCopy = remove, nil }()
			checkAfterCopy = func() {
				switch scenario {
				case "changed-source":
					editLocal(t, src, "other", true)
				case "changed-destination":
					editLocal(t, dst, "other", true)
				}
			}
			calls := 0
			removeMoveSource = func(ctx context.Context, obj fs.Object) error {
				calls++
				moving := decode(t, transferStatus(tr.id)).Data
				if moving["state"] != "moving" || moving["sourcePresent"] != nil {
					t.Fatalf("stale source at dispatch: %+v", moving)
				}
				expectText(t, dst, "first")
				if scenario == "error" {
					return os.ErrPermission
				}
				if scenario == "stable" {
					return remove(ctx, obj)
				}
				// The unlink succeeds, a different file takes the name, and
				// confirmation fails. Do not infer identity or retry removal.
				writeFile(t, src+".new", "other", 0o600)
				if err := remove(ctx, obj); err != nil {
					t.Fatal(err)
				}
				if err := os.Rename(src+".new", src); err != nil {
					t.Fatal(err)
				}
				if scenario == "panic-replaced" {
					panic("lost confirmation")
				}
				return os.ErrPermission
			}
			runTransfer(tr, *r.Src, *r.Dst, "x", "x", false)
			got := decode(t, transferStatus(tr.id)).Data
			if got["destinationExists"] != true {
				t.Fatalf("destination missing: %+v", got)
			}
			switch scenario {
			case "stable":
				if _, err := os.Lstat(src); !os.IsNotExist(err) || calls != 1 || got["state"] != "completed" || got["sourcePresent"] != false {
					t.Fatalf("stable Move: %+v, removes=%d", got, calls)
				}
			case "changed-source", "changed-destination":
				code := "source-changed"
				if scenario == "changed-destination" {
					code = "destination-changed"
				}
				if calls != 0 || got["state"] != "failed" || got["code"] != code {
					t.Fatalf("unverified Move: %+v, removes=%d", got, calls)
				}
			default:
				present, reported := got["sourcePresent"]
				if calls != 1 || got["state"] != "failed" || got["code"] != "source-delete" || !reported || present != nil {
					t.Fatalf("uncertain Move: %+v, removes=%d", got, calls)
				}
			}
			wantSrc, wantDst := "first", "first"
			switch scenario {
			case "changed-source", "error-replaced", "panic-replaced":
				wantSrc = "other"
			case "changed-destination":
				wantDst = "other"
			}
			if scenario != "stable" {
				expectText(t, src, wantSrc)
			}
			expectText(t, dst, wantDst)
			expectClean(t, r.Dst.Root)
		})
	}
}
