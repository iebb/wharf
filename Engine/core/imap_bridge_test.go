package engine

import (
	"context"
	"encoding/base64"
	"errors"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

const bridgeTestUUID = "3EAE5E38-7D50-463F-8953-E4DF66CDAB68"

func TestEmailBridgeRouteID(t *testing.T) {
	original := emailAttachmentRoute{Mailbox: `巣/Projects & "Research"`, UIDValidity: 12, UID: 23, Part: []int{1, 2}}
	id, err := encodeEmailRoute(original)
	if err != nil {
		t.Fatal(err)
	}
	got, err := decodeEmailRoute(id)
	if err != nil || !reflect.DeepEqual(original, got) {
		t.Fatalf("route round trip = %#v, %v", got, err)
	}
	for _, body := range []string{
		`{"v":1,"mailbox":"INBOX","uidValidity":4,"uid":2,"part":[1],"name":"file"}`,
		`{"v":1,"mailbox":"INBOX","uidValidity":4,"uid":2,"uid":2,"part":[1]}`,
		`{"v":1,"mailbox":"INBOX","uidValidity":0,"uid":2,"part":[1]}`,
		`{"v":1,"mailbox":"INBOX","uidValidity":4,"uid":0,"part":[1]}`,
		`{"v":1,"mailbox":"INBOX","uidValidity":4,"uid":2,"part":[0]}`,
		`{"v":1,"mailbox":"INBOX","uidValidity":4,"uid":2,"part":[]}`,
		`{"v":1,"mailbox":"INBOX\nNOOP","uidValidity":4,"uid":2,"part":[1]}`,
		`{"v":2,"mailbox":"INBOX","uidValidity":4,"uid":2,"part":[1]}`,
	} {
		if _, err := decodeEmailRoute(base64.RawURLEncoding.EncodeToString([]byte(body))); err == nil {
			t.Errorf("accepted invalid route %s", body)
		}
	}
	for _, malformed := range []string{"../payload", id + "=", id + "\n", strings.Repeat("A", emailMaxID+1)} {
		if _, err := decodeEmailRoute(malformed); err == nil {
			t.Error("accepted invalid attachment ID")
		}
	}
}

func TestEmailBridgeStage(t *testing.T) {
	parent := t.TempDir()
	root := filepath.Join(parent, bridgeTestUUID)
	realDir := filepath.Join(parent, "real")
	if err := os.Mkdir(realDir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(realDir, root); err != nil {
		t.Fatal(err)
	}
	if fd, err := openEmailStage(root); err == nil {
		_ = unix.Close(fd)
		t.Fatal("accepted a symlink staging directory")
	}
	if err := os.Remove(root); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(root, 0700); err != nil {
		t.Fatal(err)
	}
	dirFD, err := openEmailStage(root)
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(dirFD)
	payload := filepath.Join(root, emailPayloadName)
	assertGone := func() {
		t.Helper()
		if _, err := os.Lstat(payload); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("payload was not removed: %v", err)
		}
	}
	ctx := context.Background()
	copyFailure := errors.New("sensitive server text")
	if _, err := stageEmailPayload(ctx, dirFD, func(w io.Writer) (int64, error) {
		if _, err := io.WriteString(w, "partial"); err != nil {
			t.Fatal(err)
		}
		return 7, copyFailure
	}); !errors.Is(err, copyFailure) {
		t.Fatalf("copy error = %v", err)
	}
	assertGone()
	cancelCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	if _, err := stageEmailPayload(cancelCtx, dirFD, func(w io.Writer) (int64, error) {
		n, err := io.WriteString(w, "partial")
		cancel()
		return int64(n), err
	}); !errors.Is(err, context.Canceled) {
		t.Fatalf("cancellation error = %v", err)
	}
	assertGone()
	write := func(w io.Writer) (int64, error) {
		n, err := io.WriteString(w, "done")
		return int64(n), err
	}
	n, err := stageEmailPayload(ctx, dirFD, write)
	if err != nil || n != 4 {
		t.Fatalf("staged %d bytes, %v", n, err)
	}
	if _, err := stageEmailPayload(ctx, dirFD, write); !errors.Is(err, errEmailStage) {
		t.Fatalf("overwriting existing payload did not fail: %v", err)
	}
	if body, err := os.ReadFile(payload); err != nil || string(body) != "done" {
		t.Fatalf("staged payload changed: %q, %v", body, err)
	}
}

func TestEmailBridgeRejectsNonSampleAndHonorsEarlyCancel(t *testing.T) {
	request := request{Op: "emailTest", ID: "1294dbb8-3bdd-47e7-a43e-c6028e992e57", Spec: &spec{Kind: "email", Host: "example.invalid"}}
	if got := callEmail(request); !strings.Contains(got, `"code":"denied"`) {
		t.Fatalf("non-sample request was not denied: %s", got)
	}
	cancelEmail(request.ID)
	request.Spec.Host = "127.0.0.1"
	if got := callEmail(request); !strings.Contains(got, `"code":"canceled"`) {
		t.Fatalf("early cancellation was not honored: %s", got)
	}
}

func TestEmailBridgeCancelAndSafeError(t *testing.T) {
	ctx, finish := beginEmailOperation(bridgeTestUUID, time.Minute)
	if finish == nil {
		t.Fatal("could not register operation")
	}
	defer finish()
	if _, duplicate := beginEmailOperation(strings.ToLower(bridgeTestUUID), time.Minute); duplicate != nil {
		duplicate()
		t.Fatal("duplicate operation was registered")
	}
	cancelEmail(strings.ToLower(bridgeTestUUID))
	if ctx.Err() != context.Canceled {
		t.Fatalf("operation not canceled: %v", ctx.Err())
	}
	if got := emailFailure(ctx, errors.New("password!")); strings.Contains(got, "password!") || !strings.Contains(got, `"code":"canceled"`) {
		t.Fatalf("unexpected cancellation response: %s", got)
	}
	if got := emailFailure(context.Background(), emailFail("password!")); strings.Contains(got, "password!") || !strings.Contains(got, `"code":"other"`) {
		t.Fatalf("unexpected unknown-error response: %s", got)
	}
}
