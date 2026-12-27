package engine

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

// Use the wire format so this entire regression also runs against the old
// bridge. Only its explicit "unknown operation" gets the old ctime-only proof.
func folderDeleteJSON(t *testing.T, location spec, folder string) string {
	t.Helper()
	var st unix.Stat_t
	if err := unix.Lstat(filepath.Join(location.Root, folder), &st); err != nil {
		t.Fatal(err)
	}
	id := map[string]any{"device": st.Dev, "inode": st.Ino, "changedSeconds": st.Ctim.Sec, "changedNanoseconds": st.Ctim.Nsec}
	encode := func(op string) string {
		body, err := json.Marshal(map[string]any{"op": op, "spec": location, "path": folder, "isDir": true, "expectedLocalDelete": id})
		if err != nil {
			t.Fatal(err)
		}
		return string(body)
	}
	raw := Call(encode("localDirectoryStamp"))
	if result := decode(t, raw); result.OK {
		stamp, _ := result.Data["id"].(string)
		if stamp == "" {
			t.Fatal("missing folder stamp")
		}
		id["directoryStamp"] = stamp
	} else if !strings.Contains(raw, `"error":"unknown operation"`) {
		t.Fatal("could not snapshot local folder")
	}
	return encode("delete")
}

func TestLocalAncestorDelete(t *testing.T) {
	for _, timing := range []string{"after-move", "queued-behind-move", "alias-before-removal"} {
		t.Run(timing, func(t *testing.T) {
			root := spec{Kind: "local", Root: t.TempDir()}
			queued := timing == "queued-behind-move"
			alias := timing == "alias-before-removal"
			output := filepath.Join(root.Root, "Archive", "Output")
			// Swift passes the destination folder as the local root, not as
			// part of DstPath. An alias must protect the same physical parent.
			target := spec{Kind: "local", Root: output}
			if alias {
				link := filepath.Join(root.Root, "OutputAlias")
				if err := os.Symlink(output, link); err != nil {
					t.Fatal(err)
				}
				output = filepath.Join(output, "Nested")
				target.Root = filepath.Join(link, "Nested")
			}
			for _, dir := range []string{output, filepath.Join(root.Root, "Archive 2")} {
				if err := os.MkdirAll(dir, 0o700); err != nil {
					t.Fatal(err)
				}
			}
			const name = "Receipt.txt"
			src, dst := filepath.Join(root.Root, name), filepath.Join(output, name)
			writeFile(t, src, "moved", 0o600)
			var pending, sibling string
			result := make(chan string, 1)
			approve := func() {
				pending = folderDeleteJSON(t, root, "Archive")
				sibling = folderDeleteJSON(t, root, "Archive 2")
				if !queued {
					return
				}
				// The exact request has already contended for mutationMu
				// before Move is allowed to publish. No timing sleeps.
				waiting := make(chan bool)
				go func(payload string) {
					if mutationMu.TryLock() {
						mutationMu.Unlock()
						waiting <- false
						return
					}
					waiting <- true
					result <- Call(payload)
				}(pending)
				if !<-waiting {
					t.Fatal("Move did not hold the removal lock")
				}
			}
			if alias {
				checkAfterCopy = func() {
					expectText(t, src, "moved")
					expectText(t, dst, "moved")
					approve()
				}
				defer func() { checkAfterCopy = nil }()
			} else {
				checkStagedCopy = func(stage string) {
					expectText(t, stage, "moved")
					approve()
				}
				defer func() { checkStagedCopy = nil }()
			}
			tr := &transfer{id: t.Name(), action: "move", state: "waiting", ctx: context.Background()}
			runTransfer(tr, root, target, name, name, false)
			if _, err := os.Stat(src); pending == "" || tr.state != "completed" || !os.IsNotExist(err) {
				t.Fatalf("expected a completed move with original removed: %s/%s", tr.state, tr.code)
			}
			if !queued {
				expectText(t, dst, "moved")
				result <- Call(pending)
			}
			if got := decode(t, <-result); got.OK || got.Code != "changed" {
				_, err := os.Stat(dst)
				t.Fatalf("stale Archive Delete: %+v; original removed, nested receipt missing=%v", got, os.IsNotExist(err))
			}
			expectText(t, dst, "moved")
			if got := decode(t, Call(sibling)); !got.OK {
				t.Fatalf("unrelated sibling was invalidated: %+v", got)
			}
			if got := decode(t, Call(folderDeleteJSON(t, root, "Archive"))); !got.OK {
				t.Fatalf("freshly confirmed folder: %+v", got)
			}
			for _, folder := range []string{"Archive", "Archive 2"} {
				if _, err := os.Stat(filepath.Join(root.Root, folder)); !os.IsNotExist(err) {
					t.Fatalf("confirmed %s still present", folder)
				}
			}
		})
	}
}
