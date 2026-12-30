package engine

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/rclone/rclone/fs/accounting"
)

func localRequest(t *testing.T, action string, replace bool) request {
	t.Helper()
	src, dst := &spec{Kind: "local", Root: t.TempDir()}, &spec{Kind: "local", Root: t.TempDir()}
	writeFile(t, filepath.Join(src.Root, "x"), "first", 0o600)
	return request{Action: action, Src: src, Dst: dst, SrcPath: "x", DstPath: "x", Replace: replace}
}

func startLocal(t *testing.T, req request) string {
	t.Helper()
	result := decode(t, transferStart(req))
	id, _ := result.Data["id"].(string)
	if !result.OK || id == "" {
		t.Fatalf("start: %+v", result)
	}
	return id
}

func waitLocal(t *testing.T, id string) map[string]any {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); {
		data := decode(t, transferStatus(id)).Data
		switch data["state"] {
		case "failed", "canceled", "completed":
			return data
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatalf("transfer did not finish: %s", transferStatus(id))
	return nil
}

func TestTransferProgressDuringAccountSetup(t *testing.T) {
	ctx := context.Background()
	stats := accounting.NewStats(ctx)
	tr := &transfer{id: t.Name(), state: "copying", stats: stats, total: 100, hasTotal: true}
	transfersMu.Lock()
	transfers[tr.id] = tr
	transfersMu.Unlock()
	defer func() {
		transfersMu.Lock()
		delete(transfers, tr.id)
		transfersMu.Unlock()
	}()
	check := func(raw string, want float64) {
		t.Helper()
		got := decode(t, raw).Data
		if got["state"] != "copying" || got["bytes"] != want || got["total"] != 100.0 {
			t.Fatalf("want %v bytes: %+v", want, got)
		}
	}

	// Copy registers a transfer before it attaches an account. Race the
	// first status read against that attachment, then control each increment.
	active := stats.NewTransferRemoteSize("x", tr.total, nil, nil)
	defer active.Done(ctx, nil)
	ready := make(chan *accounting.Account)
	go func() { ready <- active.Account(ctx, nil) }()
	opening := transferStatus(tr.id)
	account := <-ready
	check(opening, 0)
	check(transferStatus(tr.id), 0)
	account.AccountReadN(20)
	check(transferStatus(tr.id), 20)
	account.AccountReadN(30)
	check(transferStatus(tr.id), 50)
	account.AccountReadN(60) // a retry must not take progress over the total
	check(transferStatus(tr.id), 100)
}

func TestLocalQueuedReplacements(t *testing.T) {
	a := localRequest(t, "move", true)
	b := a
	b.Src = &spec{Kind: "local", Root: t.TempDir()}
	writeFile(t, filepath.Join(b.Src.Root, "x"), "other", 0o600)
	target := filepath.Join(a.Dst.Root, "x")
	writeFile(t, target, "older", 0o600)
	var first, second string
	func() {
		mutationMu.Lock()
		defer mutationMu.Unlock()
		first = startLocal(t, a)
		second = startLocal(t, b)
	}()
	one, two := waitLocal(t, first), waitLocal(t, second)
	if one["state"] == "failed" {
		a, b, one, two = b, a, two, one
	}
	if one["state"] != "completed" || two["state"] != "failed" || two["code"] != "destination-changed" || two["sourcePresent"] != true {
		t.Fatalf("expected only one committed move: %+v / %+v", one, two)
	}
	if one["bytes"] != 5.0 || two["bytes"] != 0.0 {
		t.Fatalf("expected separate final byte counts: %+v / %+v", one, two)
	}
	winner, loser := "first", "other"
	if one["id"] == second {
		winner, loser = loser, winner
	}
	expectText(t, target, winner)
	expectText(t, filepath.Join(b.Src.Root, "x"), loser)
	if _, err := os.Stat(filepath.Join(a.Src.Root, "x")); !os.IsNotExist(err) {
		t.Fatal("winning move left its original")
	}
	expectClean(t, a.Dst.Root)
}

// Keep the old size and mtime. An inode swap and an edit through the same
// inode must both be detected, even if the replacement has identical bytes.
func editLocal(t *testing.T, file, text string, atomic bool) {
	t.Helper()
	info, err := os.Stat(file)
	if err != nil {
		t.Fatal(err)
	}
	if atomic {
		writeFile(t, file+".new", text, 0o600)
		if err = os.Rename(file+".new", file); err != nil {
			t.Fatal(err)
		}
	} else if err = os.WriteFile(file, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	if err = os.Chtimes(file, info.ModTime(), info.ModTime()); err != nil {
		t.Fatal(err)
	}
}

func TestLocalAdmissionChanges(t *testing.T) {
	for _, scenario := range []string{"new", "editSource", "editTarget", "swapTarget", "copyTarget", "cancel"} {
		t.Run(scenario, func(t *testing.T) {
			r := localRequest(t, "move", true)
			if scenario == "copyTarget" {
				r.Action = "copy"
			}
			src, dst := filepath.Join(r.Src.Root, "x"), filepath.Join(r.Dst.Root, "x")
			if scenario != "new" {
				writeFile(t, dst, "older", 0o600)
			}
			wantSrc, wantDst, state := "first", "older", "failed"
			var id string
			func() {
				mutationMu.Lock()
				defer mutationMu.Unlock()
				id = startLocal(t, r)
				switch scenario {
				case "new":
					writeFile(t, dst, wantDst, 0o600)
				case "editSource":
					wantSrc = "later"
					editLocal(t, src, wantSrc, false)
				case "editTarget", "copyTarget":
					wantDst = "other"
					editLocal(t, dst, wantDst, false)
				case "swapTarget":
					editLocal(t, dst, wantDst, true)
				case "cancel":
					state = "canceled"
					if !decode(t, transferCancel(id)).OK {
						t.Fatal("cancel failed")
					}
				}
			}()
			code := "destination-changed"
			if scenario == "editSource" {
				code = "source-changed"
			} else if scenario == "cancel" {
				code = "canceled"
			}
			if got := waitLocal(t, id); got["state"] != state || got["code"] != code {
				t.Errorf("want %s/%s: %+v", state, code, got)
			}
			expectText(t, dst, wantDst)
			expectText(t, src, wantSrc)
			expectClean(t, r.Dst.Root)
		})
	}
}

func TestLocalQueuedCopyIntoReplacedParent(t *testing.T) {
	r := localRequest(t, "copy", false)
	r.Dst.Root = filepath.Join(r.Dst.Root, "Drafts")
	parked := filepath.Join(filepath.Dir(r.Dst.Root), "Archive")
	if err := os.Mkdir(r.Dst.Root, 0o700); err != nil {
		t.Fatal(err)
	}
	var id string
	func() {
		mutationMu.Lock()
		defer mutationMu.Unlock()
		id = startLocal(t, r)
		if err := os.Rename(r.Dst.Root, parked); err != nil {
			t.Fatal(err)
		}
		if err := os.Mkdir(r.Dst.Root, 0o700); err != nil {
			t.Fatal(err)
		}
	}()
	if got := waitLocal(t, id); got["state"] != "failed" || got["code"] != "destination-changed" || got["bytes"] != 0.0 {
		t.Fatalf("stale copy: %+v", got)
	}
	for _, dir := range []string{parked, r.Dst.Root} {
		if items, err := os.ReadDir(dir); err != nil || len(items) != 0 {
			t.Fatalf("unexpected write to %s: %v, %v", dir, items, err)
		}
	}
	if got := waitLocal(t, startLocal(t, r)); got["state"] != "completed" {
		t.Fatalf("fresh copy: %+v", got)
	}
	expectText(t, filepath.Join(r.Src.Root, "x"), "first")
	expectText(t, filepath.Join(r.Dst.Root, "x"), "first")
	expectClean(t, r.Dst.Root)
}

func TestLocalAfterCopy(t *testing.T) {
	for _, scenario := range []string{"normal", "editSource", "swapSource", "sameSource", "editTarget", "swapTarget", "sameTarget", "copy", "cancel"} {
		t.Run(scenario, func(t *testing.T) {
			r := localRequest(t, "move", false)
			src, dst := filepath.Join(r.Src.Root, "x"), filepath.Join(r.Dst.Root, "x")
			if scenario == "copy" {
				r.Action = "copy"
			}
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			tr := &transfer{id: t.Name(), action: r.Action, state: "waiting", ctx: ctx, cancel: cancel}
			called := false
			wantSrc, wantDst, state := "first", "first", "failed"
			checkAfterCopy = func() {
				called = true
				expectText(t, src, "first")
				expectText(t, dst, "first")
				switch scenario {
				case "normal":
					state = "completed"
				case "cancel":
					cancel()
					state = "canceled"
				case "editSource", "swapSource", "sameSource", "copy":
					if scenario == "copy" {
						state = "completed"
					}
					if scenario != "sameSource" {
						wantSrc = "later"
					}
					editLocal(t, src, wantSrc, scenario != "editSource")
				default:
					if scenario != "sameTarget" {
						wantDst = "other"
					}
					editLocal(t, dst, wantDst, scenario != "editTarget")
				}
			}
			defer func() { checkAfterCopy = nil }()
			runTransfer(tr, *r.Src, *r.Dst, "x", "x", false)
			code := ""
			switch {
			case strings.HasSuffix(scenario, "Source"):
				code = "source-changed"
			case strings.HasSuffix(scenario, "Target"):
				code = "destination-changed"
			case scenario == "cancel":
				code = "canceled"
			}
			if !called || tr.state != state || tr.code != code {
				t.Errorf("after copy=%v, got %s/%s %q, want %s/%s", called, tr.state, tr.code, tr.errText, state, code)
			}
			expectText(t, dst, wantDst)
			if scenario == "normal" {
				if _, err := os.Stat(src); !os.IsNotExist(err) {
					t.Error("original still present after move")
				}
			} else {
				expectText(t, src, wantSrc)
			}
			expectClean(t, r.Dst.Root)
		})
	}
}

func TestLocalStagedCopy(t *testing.T) {
	for _, scenario := range []string{"editSource", "editTarget", "created", "corrupt", "cancel"} {
		t.Run(scenario, func(t *testing.T) {
			r := localRequest(t, "move", true)
			src, dst := filepath.Join(r.Src.Root, "x"), filepath.Join(r.Dst.Root, "x")
			if scenario != "created" {
				writeFile(t, dst, "older", 0o600)
			}
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			tr := &transfer{id: t.Name(), action: r.Action, state: "waiting", ctx: ctx, cancel: cancel}
			called := false
			wantSrc, wantDst, state := "first", "older", "failed"
			checkStagedCopy = func(stage string) {
				called = true
				expectText(t, stage, "first")
				switch scenario {
				case "editSource":
					wantSrc = "later"
					editLocal(t, src, wantSrc, false)
				case "editTarget":
					wantDst = "other"
					editLocal(t, dst, wantDst, false)
				case "created":
					writeFile(t, dst, wantDst, 0o600)
				case "corrupt":
					editLocal(t, stage, "other", false)
				case "cancel":
					state = "canceled"
					cancel()
				}
			}
			defer func() { checkStagedCopy = nil }()
			runTransfer(tr, *r.Src, *r.Dst, "x", "x", true)
			code := map[string]string{"editSource": "source-changed", "editTarget": "destination-changed", "created": "destination-changed", "corrupt": "verification-failed", "cancel": "canceled"}[scenario]
			if !called || tr.state != state || tr.code != code {
				t.Errorf("staged=%v, got %s/%s %q, want %s/%s", called, tr.state, tr.code, tr.errText, state, code)
			}
			// Nobody polled. Failure or cancellation before publication must
			// still preserve the bytes copied to the private stage.
			if tr.bytes != 5 || tr.stats != nil {
				t.Errorf("expected frozen stage count: bytes=%d, live stats=%v", tr.bytes, tr.stats != nil)
			}
			expectText(t, dst, wantDst)
			expectText(t, src, wantSrc)
			expectClean(t, r.Dst.Root)
		})
	}
}

func TestLocalHardLinkAlias(t *testing.T) {
	r := localRequest(t, "move", true)
	src, dst := filepath.Join(r.Src.Root, "x"), filepath.Join(r.Dst.Root, "x")
	if err := os.Link(src, dst); err != nil {
		t.Fatal(err)
	}
	if got := waitLocal(t, startLocal(t, r)); got["state"] != "failed" {
		t.Errorf("accepted self move: %+v", got)
	}
	expectText(t, src, "first")
	expectText(t, dst, "first")
}

func TestLocalRefusesReadOnlyReplace(t *testing.T) {
	r := localRequest(t, "move", true)
	dst := filepath.Join(r.Dst.Root, "x")
	writeFile(t, dst, "older", 0o444)
	if got := waitLocal(t, startLocal(t, r)); got["state"] != "failed" || got["code"] != "denied" {
		t.Errorf("expected denied replacement: %+v", got)
	}
	expectText(t, dst, "older")
	expectText(t, filepath.Join(r.Src.Root, "x"), "first")
	expectClean(t, r.Dst.Root)
}

func TestLocalVerifyFreshBytes(t *testing.T) {
	// Simulate a volume whose metadata did not distinguish equal-size edits:
	// both recorded file versions match, but the final chunk differs.
	for _, side := range []string{"source", "destination"} {
		t.Run(side, func(t *testing.T) {
			r := localRequest(t, "move", false)
			src, dst := filepath.Join(r.Src.Root, "x"), filepath.Join(r.Dst.Root, "x")
			body := strings.Repeat("a", 256<<10)
			writeFile(t, src, body+"1", 0o600)
			writeFile(t, dst, body+"1", 0o600)
			bad, code := src, "source-changed"
			if side == "destination" {
				bad, code = dst, "destination-changed"
			}
			writeFile(t, bad, body+"2", 0o600)
			files := admitLocal(*r.Src, *r.Dst, "x", "x")
			files.copied = digest([]byte(body + "1"))
			if got, _ := classify(files.verifyMove(context.Background()), nil); got != code {
				t.Fatalf("got %q, want %q", got, code)
			}
		})
	}
}

func TestLocalPublishNewCannotClobber(t *testing.T) {
	dir := t.TempDir()
	stage, target := filepath.Join(dir, "stage"), filepath.Join(dir, "target")
	writeFile(t, stage, "first", 0o600)
	writeFile(t, target, "other", 0o600)
	if err := renameLocalNew(stage, target); !os.IsExist(err) {
		t.Fatalf("expected exclusive publication to fail: %v", err)
	}
	expectText(t, stage, "first")
	expectText(t, target, "other")
}

func TestLocalLongCopy(t *testing.T) {
	r := localRequest(t, "copy", false)
	r.DstPath = strings.Repeat("y", 252)
	if got := waitLocal(t, startLocal(t, r)); got["state"] != "completed" || got["sourcePresent"] != true {
		t.Fatalf("copy: %+v", got)
	}
	expectText(t, filepath.Join(r.Src.Root, "x"), "first")
	expectText(t, filepath.Join(r.Dst.Root, r.DstPath), "first")
	expectClean(t, r.Dst.Root)
}

func TestTransferLongComponentDoesNotExposePath(t *testing.T) {
	name := filepath.Join(t.TempDir(), "hidden")
	if err := os.Mkdir(name, 0o700); err != nil {
		t.Fatal(err)
	}
	_, err := localEndpoint(spec{Kind: "local", Root: name}, strings.Repeat("x", 1100)+".txt")
	code, detail := classify(err, nil)
	if code != "name-too-long" || strings.Contains(detail, name) {
		t.Fatalf("unexpected failure for a long leaf: %q", code)
	}
}
