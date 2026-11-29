package engine

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"golang.org/x/sys/unix"
)

const (
	emailCommandTimeout = 30 * time.Second
	emailCopyTimeout    = 5 * time.Minute
	emailMaxID          = 16 << 10
	emailPayloadName    = "payload"
	emailEarlyCancelTTL = 30 * time.Second
	emailEarlyCancelMax = 64
)

var (
	errEmailMailboxUnavailable = errors.New("no accessible mailbox")
	errEmailStage              = errors.New("cannot stage attachment")
	errEmailInvalidRoute       = errors.New("invalid attachment route")

	emailOperations = struct {
		sync.Mutex
		active map[string]context.CancelFunc
		early  map[string]time.Time
	}{active: make(map[string]context.CancelFunc), early: make(map[string]time.Time)}
)

func callEmail(req request) string {
	if req.Spec == nil || (req.Spec.Kind != "email" && req.Spec.Kind != "imap") {
		return fail("other", "Missing email account.", nil)
	}
	if !emailUUID(req.ID) {
		return fail("other", "Invalid email operation ID.", nil)
	}
	// The first slice accepts only a local, controlled sample mailbox.
	if req.Spec.Host != "127.0.0.1" {
		return fail("denied", "Only the sample mailbox is available.", nil)
	}
	timeout := emailCommandTimeout
	var route emailAttachmentRoute
	switch req.Op {
	case "emailAttachments":
		if !emailMailboxName(req.Path) {
			return fail("other", "Invalid mailbox.", nil)
		}
	case "emailMaterialize":
		var err error
		route, err = decodeEmailRoute(req.Path)
		if err != nil {
			return fail("other", "Invalid attachment ID.", nil)
		}
		if req.Dst == nil || req.Dst.Kind != "local" || !validEmailStagePath(req.Dst.Root) {
			return fail("other", "Invalid attachment staging directory.", nil)
		}
		timeout = emailCopyTimeout
	}

	ctx, finish := beginEmailOperation(req.ID, timeout)
	if finish == nil {
		return fail("other", "An email operation is already running with this ID.", nil)
	}
	defer finish()
	if err := ctx.Err(); err != nil {
		return emailFailure(ctx, err)
	}

	var dirFD int
	if req.Op == "emailMaterialize" {
		var err error
		dirFD, err = openEmailStage(req.Dst.Root)
		if err != nil {
			return emailFailure(ctx, err)
		}
		defer unix.Close(dirFD)
	}

	creds := emailCredentials{host: req.Spec.Host, port: req.Spec.Port, user: req.Spec.User, pass: req.Spec.Pass}
	// This bridge accepts no certificate roots or trust settings from a request.
	session, err := dialReadOnlyEmail(ctx, creds, nil)
	if err != nil {
		return emailFailure(ctx, err)
	}
	defer session.Close()
	if err := ctx.Err(); err != nil {
		return emailFailure(ctx, err)
	}

	var data any
	switch req.Op {
	case "emailTest":
		err = testEmailMailboxes(ctx, session)
		data = struct{}{}
	case "emailMailboxes":
		var mailboxes []string
		mailboxes, err = session.Mailboxes()
		if mailboxes == nil {
			mailboxes = []string{}
		}
		data = map[string]any{"mailboxes": mailboxes}
	case "emailAttachments":
		var attachments []emailAttachment
		attachments, err = session.Attachments(req.Path)
		if err == nil {
			data, err = emailAttachmentsData(attachments)
		}
	case "emailMaterialize":
		var size int64
		size, err = stageEmailPayload(ctx, dirFD, func(dst io.Writer) (int64, error) {
			return session.CopyAttachment(route, dst)
		})
		if err == nil {
			// Once staging completes, the caller owns cleanup, including when a
			// cancellation comes in after staging but before it sees the reply.
			return okData(map[string]any{"bytes": size})
		}
	}
	if err != nil || ctx.Err() != nil {
		return emailFailure(ctx, err)
	}
	return okData(data)
}

func testEmailMailboxes(ctx context.Context, session interface {
	Mailboxes() ([]string, error)
	ProbeMailbox(string) error
}) error {
	mailboxes, err := session.Mailboxes()
	if err != nil {
		return err
	}
	for _, mailbox := range mailboxes {
		if err := ctx.Err(); err != nil {
			return err
		}
		if !emailMailboxName(mailbox) {
			continue
		}
		err = session.ProbeMailbox(mailbox)
		if err == nil {
			return nil
		}
		var transportErr *emailError
		if !errors.As(err, &transportErr) || (transportErr.Code != "gone" && transportErr.Code != "denied") {
			return err
		}
	}
	return errEmailMailboxUnavailable
}

func beginEmailOperation(id string, timeout time.Duration) (context.Context, func()) {
	id = strings.ToLower(id)
	emailOperations.Lock()
	defer emailOperations.Unlock()
	if _, exists := emailOperations.active[id]; exists {
		return nil, nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	if expires, seen := emailOperations.early[id]; seen {
		delete(emailOperations.early, id)
		if time.Now().Before(expires) {
			cancel()
		}
	}
	emailOperations.active[id] = cancel
	return ctx, func() {
		emailOperations.Lock()
		defer emailOperations.Unlock()
		cancel()
		delete(emailOperations.active, id)
	}
}

func cancelEmail(id string) string {
	if !emailUUID(id) {
		return fail("other", "Invalid email operation ID.", nil)
	}
	id = strings.ToLower(id)
	emailOperations.Lock()
	defer emailOperations.Unlock()
	if cancel := emailOperations.active[id]; cancel != nil {
		cancel()
		return okData(struct{}{})
	}
	// Covers a cancellation arriving between the app's queue check and
	// registration here. Canceled work still in the queue never calls Go.
	now := time.Now()
	var oldest string
	var oldestTime time.Time
	for key, expires := range emailOperations.early {
		if !now.Before(expires) {
			delete(emailOperations.early, key)
		} else if oldest == "" || expires.Before(oldestTime) {
			oldest, oldestTime = key, expires
		}
	}
	if len(emailOperations.early) >= emailEarlyCancelMax {
		delete(emailOperations.early, oldest)
	}
	emailOperations.early[id] = now.Add(emailEarlyCancelTTL)
	return okData(struct{}{})
}

func emailUUID(s string) bool {
	if len(s) != 36 {
		return false
	}
	for i := range len(s) {
		c := s[i]
		if i == 8 || i == 13 || i == 18 || i == 23 {
			if c != '-' {
				return false
			}
		} else if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f' || c >= 'A' && c <= 'F') {
			return false
		}
	}
	return true
}

type emailRouteID struct {
	Version     int    `json:"v"`
	Mailbox     string `json:"mailbox"`
	UIDValidity uint32 `json:"uidValidity"`
	UID         uint32 `json:"uid"`
	Part        []int  `json:"part"`
}

func encodeEmailRoute(route emailAttachmentRoute) (string, error) {
	if !emailMailboxName(route.Mailbox) || route.UIDValidity == 0 || route.UID == 0 || len(route.Part) == 0 || len(route.Part) > emailPartDepth {
		return "", errEmailInvalidRoute
	}
	for _, part := range route.Part {
		if part <= 0 || part > emailPartIndex {
			return "", errEmailInvalidRoute
		}
	}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(emailRouteID{Version: 1, Mailbox: route.Mailbox, UIDValidity: route.UIDValidity, UID: route.UID, Part: route.Part}); err != nil {
		return "", errEmailInvalidRoute
	}
	body := bytes.TrimSuffix(buf.Bytes(), []byte{'\n'})
	if base64.RawURLEncoding.EncodedLen(len(body)) > emailMaxID {
		return "", errEmailInvalidRoute
	}
	return base64.RawURLEncoding.EncodeToString(body), nil
}

func decodeEmailRoute(id string) (emailAttachmentRoute, error) {
	var zero emailAttachmentRoute
	if len(id) == 0 || len(id) > emailMaxID {
		return zero, errEmailInvalidRoute
	}
	body, err := base64.RawURLEncoding.Strict().DecodeString(id)
	if err != nil {
		return zero, errEmailInvalidRoute
	}
	var wire emailRouteID
	if err := json.Unmarshal(body, &wire); err != nil || wire.Version != 1 {
		return zero, errEmailInvalidRoute
	}
	route := emailAttachmentRoute{Mailbox: wire.Mailbox, UIDValidity: wire.UIDValidity, UID: wire.UID, Part: wire.Part}
	// Round-trip equality rejects unknown/duplicate keys, alternate spellings,
	// alternate encodings, ignored bytes and any noncanonical form.
	canonical, err := encodeEmailRoute(route)
	if err != nil || canonical != id {
		return zero, errEmailInvalidRoute
	}
	return route, nil
}

type emailAttachmentEntry struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Sender   string `json:"sender"`
	Sent     string `json:"sent,omitempty"`
	MIMEType string `json:"mimeType"`
}

func emailAttachmentsData(attachments []emailAttachment) (any, error) {
	entries := make([]emailAttachmentEntry, 0, len(attachments))
	for _, attachment := range attachments {
		id, err := encodeEmailRoute(attachment.Route)
		if err != nil {
			return nil, err
		}
		entry := emailAttachmentEntry{ID: id, Name: attachment.Name, Sender: attachment.Sender, MIMEType: attachment.MIMEType}
		if !attachment.Sent.IsZero() && attachment.Sent.Year() >= 1 && attachment.Sent.Year() <= 9999 {
			entry.Sent = attachment.Sent.UTC().Format(time.RFC3339)
		}
		entries = append(entries, entry)
	}
	return map[string]any{"emailAttachments": entries}, nil
}

func validEmailStagePath(root string) bool {
	return filepath.IsAbs(root) && filepath.Clean(root) == root && emailUUID(filepath.Base(root))
}

func openEmailStage(root string) (int, error) {
	if !validEmailStagePath(root) {
		return -1, errEmailStage
	}
	// The app supplies a trusted sandbox parent (on Darwin its platform path
	// may include /var). Never follow a symlink for the UUID directory itself.
	// All payload operations are relative to the opened directory descriptor.
	fd, err := unix.Open(root, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return -1, errEmailStage
	}
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil || int(st.Uid) != os.Geteuid() || st.Mode&0022 != 0 {
		_ = unix.Close(fd)
		return -1, errEmailStage
	}
	return fd, nil
}

func stageEmailPayload(ctx context.Context, dirFD int, copyAttachment func(io.Writer) (int64, error)) (int64, error) {
	if err := ctx.Err(); err != nil {
		return 0, err
	}
	fd, err := unix.Openat(dirFD, emailPayloadName, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return 0, errEmailStage
	}
	file := os.NewFile(uintptr(fd), emailPayloadName)
	keep := false
	defer func() {
		if !keep {
			_ = file.Close()
			_ = unix.Unlinkat(dirFD, emailPayloadName, 0)
		}
	}()
	size, err := copyAttachment(file)
	if err != nil {
		return 0, err
	}
	info, statErr := file.Stat()
	closeErr := file.Close()
	if statErr != nil || closeErr != nil || size < 0 || size != info.Size() {
		return 0, errEmailStage
	}
	if err := ctx.Err(); err != nil {
		return 0, err
	}
	keep = true
	return size, nil
}

// Map only typed or locally generated errors. IMAP reply text, hostnames,
// credentials, paths and other underlying error details never cross the bridge.
func emailFailure(ctx context.Context, err error) string {
	switch {
	case errors.Is(ctx.Err(), context.Canceled), errors.Is(err, context.Canceled):
		return fail("canceled", "", nil)
	case errors.Is(ctx.Err(), context.DeadlineExceeded), errors.Is(err, context.DeadlineExceeded):
		return fail("timeout", "The mail server didn't respond in time.", nil)
	case errors.Is(err, errEmailMailboxUnavailable):
		return fail("denied", "No mailbox could be opened.", nil)
	case errors.Is(err, errEmailStage):
		return fail("other", "The attachment could not be staged.", nil)
	}
	var transportErr *emailError
	if errors.As(err, &transportErr) {
		switch transportErr.Code {
		case "auth":
			return fail("auth", "Check the email sign-in details.", nil)
		case "canceled":
			return fail("canceled", "", nil)
		case "denied":
			return fail("denied", "The mail server did not allow this operation.", nil)
		case "gone":
			return fail("notfound", "The email item is no longer available.", nil)
		case "io":
			return fail("other", "The attachment could not be staged.", nil)
		case "limit":
			return fail("other", "The mailbox response or attachment exceeds the supported limit.", nil)
		case "offline":
			return fail("offline", "The mail server could not be reached.", nil)
		case "timeout":
			return fail("timeout", "The mail server didn't respond in time.", nil)
		case "trust":
			return fail("tls", "The mail server's certificate could not be verified.", nil)
		}
	}
	return fail("other", "The mail server could not complete the request.", nil)
}
