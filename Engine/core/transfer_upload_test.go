package engine

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// A verified local Move reads only the private stage, source, destination,
// then source again. Keep the original upload assertions on source reads.
func watchMoveDigests(t *testing.T, src, dst string, onSource func()) {
	t.Helper()
	reads := 0
	checkLocalDigest = func(name string) {
		reads++
		switch reads {
		case 1:
			dir := filepath.Dir(name)
			if filepath.Dir(dir) == filepath.Dir(dst) && strings.HasPrefix(filepath.Base(dir), ".wharf-") && filepath.Base(name) == "payload" {
				return
			}
		case 2, 4:
			if name == src {
				onSource()
				return
			}
		case 3:
			if name == dst {
				return
			}
		}
		t.Fatalf("unexpected digest %d: %s", reads, name)
	}
	t.Cleanup(func() { checkLocalDigest = nil })
}

// Keep the upload race cases on a real local rclone filesystem. A Move now
// requires the destination proof too; a blank endpoint must fail at admission.
func TestLocalUploadMove(t *testing.T) {
	for _, scenario := range []string{"normal", "removed", "resized", "created"} {
		t.Run(scenario, func(t *testing.T) {
			r := localRequest(t, "move", false)
			src, dst := filepath.Join(r.Src.Root, "x"), filepath.Join(r.Dst.Root, "x")
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			tr := &transfer{
				id: t.Name(), action: r.Action, state: "waiting", ctx: ctx, cancel: cancel,
				admission: admitLocal(*r.Src, *r.Dst, "x", "x"),
			}
			files := tr.admission
			reads := 0
			watchMoveDigests(t, src, dst, func() {
				reads++
				if reads == 1 && scenario == "created" {
					writeFile(t, dst, "unrelated", 0o600)
				}
				if reads == 2 {
					expectText(t, dst, "first")
					switch scenario {
					case "removed":
						if err := os.Remove(dst); err != nil {
							t.Fatal(err)
						}
					case "resized":
						writeFile(t, dst, "replaced", 0o600)
					}
				}
			})
			runTransfer(tr, *r.Src, *r.Dst, "x", "x", false)
			t.Logf("state=%s code=%s source reads=%d", tr.state, tr.code, reads)
			if scenario == "normal" {
				if _, err := os.Stat(src); tr.state != "completed" || reads != 2 || !os.IsNotExist(err) {
					t.Fatal("unchanged upload did not move")
				}
				expectText(t, dst, "first")
				checkLocalUpload(t, ctx, files, *r.Dst, "")
				return
			}
			if tr.state != "failed" || tr.code != "destination-changed" {
				t.Error("move must fail when the destination changes")
			}
			if scenario == "created" {
				if reads != 1 {
					t.Error("must refuse the newly occupied name before publication")
				}
				expectText(t, dst, "unrelated")
			} else if reads != 2 {
				t.Error("post-copy digest not reached")
			} else if scenario == "resized" {
				expectText(t, dst, "replaced")
			} else if _, err := os.Stat(dst); !os.IsNotExist(err) {
				t.Error("removed target reappeared")
			}
			expectText(t, src, "first")
		})
	}
}
