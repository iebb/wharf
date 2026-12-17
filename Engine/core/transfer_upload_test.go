package engine

import (
	"context"
	"os"
	"path/filepath"
	"testing"
)

// Exercise the upload branch with a real local rclone filesystem standing
// in for the remote. Only the source has a local admission/version check.
func TestLocalUploadMove(t *testing.T) {
	for _, scenario := range []string{"normal", "removed", "resized", "created"} {
		t.Run(scenario, func(t *testing.T) {
			r := localRequest(t, "move", false)
			src, dst := filepath.Join(r.Src.Root, "x"), filepath.Join(r.Dst.Root, "x")
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			tr := &transfer{
				id: t.Name(), action: r.Action, state: "waiting", ctx: ctx, cancel: cancel,
				admission: admitLocal(*r.Src, spec{Kind: "synthetic"}, "x", "x"),
			}
			reads := 0
			checkLocalDigest = func(name string) {
				if name != src {
					t.Fatalf("unexpected local read: %s", name)
				}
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
			}
			defer func() { checkLocalDigest = nil }()
			runTransfer(tr, *r.Src, *r.Dst, "x", "x", false)
			t.Logf("state=%s code=%s source reads=%d", tr.state, tr.code, reads)
			if scenario == "normal" {
				if _, err := os.Stat(src); tr.state != "completed" || reads != 2 || !os.IsNotExist(err) {
					t.Fatal("unchanged upload did not move")
				}
				expectText(t, dst, "first")
				return
			}
			if tr.state != "failed" {
				t.Error("move must fail when the remote changes")
			}
			if scenario == "created" {
				if tr.code != "exists" || reads != 1 {
					t.Error("must refuse the newly occupied name before upload")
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
