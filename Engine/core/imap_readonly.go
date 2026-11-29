package engine

// The mail transport deliberately exposes no raw IMAP client. It uses implicit,
// authenticated TLS and only LOGIN, LIST, EXAMINE and UID FETCH (the library
// may also issue CAPABILITY). Closing this session only closes the socket.

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"errors"
	"io"
	"mime"
	"mime/quotedprintable"
	"net"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/emersion/go-imap/v2"
	"github.com/emersion/go-imap/v2/imapclient"
)

type emailCredentials struct{ host, port, user, pass string }

type emailAttachmentRoute struct {
	Mailbox     string
	UIDValidity uint32
	UID         uint32
	Part        []int
}

type emailAttachment struct {
	Route       emailAttachmentRoute
	Name        string
	Sender      string
	Sent        time.Time
	EncodedSize int64
	MIMEType    string
}

// The code is safe for the bridge to expose; raw IMAP/parser, filesystem, and
// network errors may contain private data and never leave the transport.
type emailError struct{ Code string }

func (e *emailError) Error() string { return "email: " + e.Code }

func emailFail(code string) *emailError { return &emailError{Code: code} }

const (
	emailCommandTime  = 25 * time.Second
	emailCopyTime     = 2 * time.Minute
	emailMetaBytes    = 8 << 20   // decrypted wire bytes per metadata operation
	emailBodyLimit    = 8 << 20   // both encoded and decoded bytes per copy
	emailBodyOverhead = 128 << 10 // response framing and unsolicited updates

	emailUIDWindow   = 128
	emailUIDWindows  = 8
	emailListLimit   = 1024
	emailResultLimit = 512
	emailPartDepth   = 16
	emailPartIndex   = 256
	emailPartNodes   = 4096 // per message
)

var errEmailWireLimit = errors.New("email receive limit")

// imapclient owns read/write deadlines. Use a separate absolute context
// deadline and budget; a trickle of data cannot extend an operation. Read is
// called by the library's one decoder goroutine, including during literals.
type emailConn struct {
	net.Conn
	socket    net.Conn
	mu        sync.Mutex
	remaining int64
	hitLimit  bool
}

func (c *emailConn) Close() error { return c.socket.Close() }

func (c *emailConn) resetBudget(n int64) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.remaining, c.hitLimit = n, false
}

func (c *emailConn) limitHit() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.hitLimit
}

func (c *emailConn) Read(p []byte) (int, error) {
	c.mu.Lock()
	remaining := c.remaining
	if remaining <= 0 {
		c.hitLimit = true
	}
	c.mu.Unlock()
	if remaining <= 0 {
		return 0, errEmailWireLimit
	}
	if int64(len(p)) > remaining {
		p = p[:int(remaining)]
	}
	n, err := c.Conn.Read(p)
	c.mu.Lock()
	c.remaining -= int64(n)
	c.mu.Unlock()
	return n, err
}

type emailSession struct {
	ctx    context.Context
	stop   func() bool
	conn   *emailConn
	client *imapclient.Client
	mu     sync.Mutex // no command pipelining: EXAMINE and UID FETCH stay together
}

func dialReadOnlyEmail(ctx context.Context, creds emailCredentials, fixtureRoots *x509.CertPool) (*emailSession, error) {
	if ctx.Err() != nil {
		return nil, emailContextError(ctx.Err())
	}
	port, err := strconv.ParseUint(creds.port, 10, 16)
	if err != nil || port == 0 || creds.host == "" || len(creds.host) > 253 || strings.ContainsAny(creds.host, "/\\[]@") || strings.ContainsFunc(creds.host, func(r rune) bool {
		return unicode.IsControl(r) || unicode.IsSpace(r)
	}) || strings.Contains(creds.host, ":") && net.ParseIP(creds.host) == nil {
		return nil, emailFail("unsupported")
	}
	if !emailLoginField(creds.user) || !emailLoginField(creds.pass) {
		return nil, emailFail("auth")
	}
	connectCtx, cancel := context.WithTimeout(ctx, emailCommandTime)
	defer cancel()
	raw, err := (&net.Dialer{}).DialContext(connectCtx, "tcp", net.JoinHostPort(creds.host, strconv.FormatUint(port, 10)))
	if err != nil {
		return nil, classifyEmailError(connectCtx, nil, err, "offline")
	}
	secure := tls.Client(raw, &tls.Config{
		MinVersion: tls.VersionTLS12,
		ServerName: creds.host,
		RootCAs:    fixtureRoots, // nil means normal system trust, never skip verification
	})
	if err := secure.HandshakeContext(connectCtx); err != nil {
		_ = raw.Close()
		return nil, classifyEmailError(connectCtx, nil, err, "offline")
	}
	conn := &emailConn{Conn: secure, socket: raw, remaining: emailMetaBytes}
	stopConnect := context.AfterFunc(connectCtx, func() { _ = conn.Close() })
	defer stopConnect()
	client := imapclient.New(conn, nil)
	session := &emailSession{ctx: ctx, conn: conn, client: client}
	if err := client.WaitGreeting(); err != nil {
		_ = conn.Close()
		return nil, classifyEmailError(connectCtx, conn, err, "offline")
	}
	// Require authentication for the configured account, not any identity the
	// server might have already selected via PREAUTH.
	if client.State() != imap.ConnStateNotAuthenticated {
		_ = conn.Close()
		return nil, emailFail("auth")
	}
	if err := client.Login(creds.user, creds.pass).Wait(); err != nil {
		_ = conn.Close()
		return nil, classifyEmailError(connectCtx, conn, err, "auth")
	}
	if connectCtx.Err() != nil {
		_ = conn.Close()
		return nil, emailContextError(connectCtx.Err())
	}
	session.stop = context.AfterFunc(ctx, func() { _ = conn.Close() })
	return session, nil
}

func emailLoginField(s string) bool {
	return s != "" && len(s) <= 4096 && utf8.ValidString(s) && !strings.ContainsFunc(s, unicode.IsControl)
}

func (s *emailSession) Close() error {
	s.stop()
	_ = s.conn.Close() // idempotent; never send IMAP CLOSE
	return nil
}

func (s *emailSession) operation(d time.Duration) (context.Context, func()) {
	ctx, cancel := context.WithTimeout(s.ctx, d)
	stop := context.AfterFunc(ctx, func() { _ = s.conn.Close() })
	s.conn.resetBudget(emailMetaBytes)
	return ctx, func() {
		stop()
		cancel()
	}
}

func emailContextError(err error) *emailError {
	if errors.Is(err, context.DeadlineExceeded) {
		return emailFail("timeout")
	}
	return emailFail("canceled")
}

func classifyEmailError(ctx context.Context, conn *emailConn, err error, fallback string) error {
	if ctx.Err() != nil {
		return emailContextError(ctx.Err())
	}
	if conn != nil && conn.limitHit() {
		return emailFail("limit")
	}
	if err == nil {
		return nil
	}
	var cert *tls.CertificateVerificationError
	var netErr net.Error
	var status *imap.Error
	switch {
	case errors.As(err, &cert):
		return emailFail("trust")
	case errors.As(err, &netErr) && netErr.Timeout():
		return emailFail("timeout")
	case errors.As(err, &netErr), errors.Is(err, io.EOF), errors.Is(err, io.ErrUnexpectedEOF), errors.Is(err, net.ErrClosed):
		return emailFail("offline")
	case errors.As(err, &status):
		switch status.Code {
		case imap.ResponseCodeAuthenticationFailed, imap.ResponseCodeAuthorizationFailed:
			return emailFail("auth")
		case imap.ResponseCodeNonExistent:
			return emailFail("gone")
		case imap.ResponseCodeNoPerm:
			return emailFail("denied")
		case imap.ResponseCodeLimit, imap.ResponseCodeTooBig:
			return emailFail("limit")
		case imap.ResponseCodeUnavailable, imap.ResponseCodeInUse:
			return emailFail("offline")
		}
	}
	return emailFail(fallback)
}

func (s *emailSession) Mailboxes() ([]string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	ctx, end := s.operation(emailCommandTime)
	defer end()
	if ctx.Err() != nil {
		return nil, emailContextError(ctx.Err())
	}
	cmd := s.client.List("", "*", nil)
	out := make([]string, 0)
	seen := make(map[string]bool)
	for data := cmd.Next(); data != nil; data = cmd.Next() {
		if !emailMailboxName(data.Mailbox) || seen[data.Mailbox] {
			continue
		}
		if slices.ContainsFunc(data.Attrs, func(attr imap.MailboxAttr) bool {
			return strings.EqualFold(string(attr), string(imap.MailboxAttrNoSelect)) ||
				strings.EqualFold(string(attr), string(imap.MailboxAttrNonExistent)) ||
				strings.EqualFold(string(attr), string(imap.MailboxAttrRemote))
		}) {
			continue
		}
		if len(out) == emailListLimit {
			_ = s.conn.Close()
			_ = cmd.Close()
			return nil, emailFail("limit")
		}
		seen[data.Mailbox] = true
		out = append(out, data.Mailbox)
	}
	if err := classifyEmailError(ctx, s.conn, cmd.Close(), "unsupported"); err != nil {
		return nil, err
	}
	sort.Strings(out)
	return out, nil
}

func emailMailboxName(name string) bool {
	return name != "" && len(name) <= 4096 && utf8.ValidString(name) && !strings.ContainsFunc(name, unicode.IsControl)
}

func (s *emailSession) examine(ctx context.Context, mailbox string) (*imap.SelectData, error) {
	if !emailMailboxName(mailbox) {
		return nil, emailFail("unsupported")
	}
	if ctx.Err() != nil {
		return nil, emailContextError(ctx.Err())
	}
	// Pinned client translates Select(ReadOnly:true) to EXAMINE, not SELECT.
	data, err := s.client.Select(mailbox, &imap.SelectOptions{ReadOnly: true}).Wait()
	fallback := "unsupported"
	var status *imap.Error
	if errors.As(err, &status) && status.Type == imap.StatusResponseTypeNo {
		fallback = "gone"
	}
	if err := classifyEmailError(ctx, s.conn, err, fallback); err != nil {
		return nil, err
	}
	if data.UIDValidity == 0 {
		return nil, emailFail("unsupported")
	}
	return data, nil
}

// ProbeMailbox verifies read-only access without fetching any message metadata.
func (s *emailSession) ProbeMailbox(mailbox string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	ctx, end := s.operation(emailCommandTime)
	defer end()
	_, err := s.examine(ctx, mailbox)
	return err
}

type emailMetadata struct {
	uid      imap.UID
	body     imap.BodyStructure
	envelope *imap.Envelope
	date     time.Time
}

func (s *emailSession) fetchMetadata(ctx context.Context, lo, hi imap.UID) ([]emailMetadata, error) {
	if ctx.Err() != nil {
		return nil, emailContextError(ctx.Err())
	}
	if lo == 0 || hi < lo || hi-lo >= emailUIDWindow {
		return nil, emailFail("limit")
	}
	rowCap := int(hi-lo) + 1
	var set imap.UIDSet
	set.AddRange(lo, hi)
	cmd := s.client.Fetch(set, &imap.FetchOptions{
		UID: true, Envelope: true, InternalDate: true,
		BodyStructure: &imap.FetchItemBodyStructure{Extended: true},
	})
	abort := func(code string) ([]emailMetadata, error) {
		_ = s.conn.Close()
		_ = cmd.Close()
		return nil, emailFail(code)
	}
	rows := make([]emailMetadata, 0, rowCap)
	seen := make(map[imap.UID]struct{}, rowCap)
	for msg := cmd.Next(); msg != nil; msg = cmd.Next() {
		var row emailMetadata
		valid := true
		for item := msg.Next(); item != nil; item = msg.Next() {
			switch item := item.(type) {
			case imapclient.FetchItemDataUID:
				valid = valid && row.uid == 0 && item.UID != 0 && set.Contains(item.UID)
				row.uid = item.UID
			case imapclient.FetchItemDataBodyStructure:
				valid = valid && row.body == nil && item.IsExtended
				row.body = item.BodyStructure
			case imapclient.FetchItemDataEnvelope:
				valid = valid && row.envelope == nil
				row.envelope = item.Envelope
			case imapclient.FetchItemDataInternalDate:
				valid = valid && row.date.IsZero()
				row.date = item.Time
			case imapclient.FetchItemDataBodySection, imapclient.FetchItemDataBinarySection:
				// Never consume an unexpected payload as metadata. Closing before
				// draining releases the client's pending literal and decoder.
				return abort("unsupported")
			}
		}
		if !valid || row.uid == 0 || row.body == nil {
			continue
		}
		// Keep only the first complete, matching row per UID even if the
		// client library delivers a duplicate or unsolicited update.
		if _, exists := seen[row.uid]; exists {
			continue
		}
		if len(rows) >= rowCap {
			return abort("limit")
		}
		seen[row.uid] = struct{}{}
		rows = append(rows, row)
	}
	if err := classifyEmailError(ctx, s.conn, cmd.Close(), "unsupported"); err != nil {
		return nil, err
	}
	return rows, nil
}

func (s *emailSession) Attachments(mailbox string) ([]emailAttachment, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	ctx, end := s.operation(emailCommandTime)
	defer end()
	selection, err := s.examine(ctx, mailbox)
	if err != nil {
		return nil, err
	}
	out := make([]emailAttachment, 0)
	if selection.NumMessages == 0 {
		return out, nil
	}
	if selection.UIDNext <= 1 {
		return nil, emailFail("unsupported")
	}
	// Fixed absolute UID windows below the EXAMINE snapshot. Do not search
	// the entire mailbox, issue ranges ending at *, or fall back to sequence
	// numbers. Very sparse folders may have older mail outside this snapshot.
	var messages uint32
	for hi, windows := selection.UIDNext-1, 0; hi > 0 && windows < emailUIDWindows; windows++ {
		lo := imap.UID(1)
		if hi >= emailUIDWindow {
			lo = hi - emailUIDWindow + 1
		}
		rows, err := s.fetchMetadata(ctx, lo, hi)
		if err != nil {
			return nil, err
		}
		sort.Slice(rows, func(i, j int) bool { return rows[i].uid > rows[j].uid })
		for _, row := range rows {
			route := emailAttachmentRoute{Mailbox: mailbox, UIDValidity: selection.UIDValidity, UID: uint32(row.uid)}
			sender, date := emailSenderDate(row)
			walkEmailParts(row.body, func(path []int, body *imap.BodyStructureSinglePart) bool {
				if name := emailPartName(body); name != "" {
					partRoute := route
					partRoute.Part = slices.Clone(path)
					out = append(out, emailAttachment{Route: partRoute, Name: name, Sender: sender, Sent: date,
						EncodedSize: int64(body.Size), MIMEType: emailMediaType(body)})
				}
				return len(out) < emailResultLimit
			})
			if len(out) >= emailResultLimit {
				return out, nil
			}
		}
		messages += uint32(len(rows))
		if messages >= selection.NumMessages {
			break
		}
		hi = lo - 1
	}
	return out, nil
}

func emailSenderDate(row emailMetadata) (string, time.Time) {
	date := row.date
	if row.envelope == nil {
		return "", date
	}
	if !row.envelope.Date.IsZero() {
		date = row.envelope.Date
	}
	// Prefer From (the author), then fall back to Sender. Skip group markers.
	for _, addresses := range [][]imap.Address{row.envelope.From, row.envelope.Sender} {
		for _, a := range addresses {
			if addr := a.Addr(); addr != "" && len(addr) <= 320 && utf8.ValidString(addr) && !strings.ContainsFunc(addr, unicode.IsControl) {
				return addr, date
			}
		}
	}
	return "", date
}

func walkEmailParts(body imap.BodyStructure, visit func([]int, *imap.BodyStructureSinglePart) bool) {
	// The library parses BODYSTRUCTURE; this traversal bounds the nodes and
	// depth used for paths. Embedded messages are opaque attachments, and
	// multipart containers themselves are not offered as downloadable parts.
	remaining := emailPartNodes
	var walk func(imap.BodyStructure, []int) bool
	walk = func(part imap.BodyStructure, path []int) bool {
		if remaining == 0 {
			return false
		}
		remaining--
		switch part := part.(type) {
		case *imap.BodyStructureSinglePart:
			if len(path) == 0 {
				path = []int{1}
			}
			return visit(path, part)
		case *imap.BodyStructureMultiPart:
			if len(path) == emailPartDepth {
				return true
			}
			for i := 0; i < len(part.Children) && i < emailPartIndex; i++ {
				if !walk(part.Children[i], append(path, i+1)) {
					return false
				}
			}
		}
		return true
	}
	walk(body, nil)
}

func emailMediaType(body *imap.BodyStructureSinglePart) string {
	if len(body.Type)+len(body.Subtype) <= 127 {
		name := body.MediaType()
		if parsed, _, err := mime.ParseMediaType(name); err == nil && parsed == name && strings.Count(name, "/") == 1 {
			return name
		}
	}
	return "application/octet-stream"
}

func emailPartName(body *imap.BodyStructureSinglePart) string {
	name, present := "", false
	if disp := body.Disposition(); disp != nil {
		name, present = emailMIMEParam(disp.Params, "filename")
	}
	if !present {
		name, _ = emailMIMEParam(body.Params, "name")
	}
	if decoded, err := (new(mime.WordDecoder)).DecodeHeader(name); err == nil {
		name = decoded
	}
	if len(name) > 255 || !utf8.ValidString(name) || strings.TrimSpace(name) == "" || strings.TrimSpace(name) == "." || strings.TrimSpace(name) == ".." ||
		strings.ContainsAny(name, "/\\:") || strings.ContainsFunc(name, func(r rune) bool {
			return unicode.IsControl(r) || unicode.Is(unicode.Bidi_Control, r)
		}) {
		return ""
	}
	return name
}

func emailMIMEParam(params map[string]string, key string) (string, bool) {
	if len(params) == 0 {
		return "", false
	}
	// go-imap decodes encoded words in parameter values but gives RFC 2231
	// keys as a map. Reassemble only the target parameter for Go's MIME
	// parser, not for the wire. Preserve literal percent signs and spaces.
	const maxContinuations = 32
	var header strings.Builder
	header.WriteString("application/octet-stream")
	found := false
	quote := strings.NewReplacer("\\", "\\\\", "\"", "\\\"")
	add := func(k string) bool {
		if v, ok := params[k]; ok {
			found = true
			if len(v) > 4096 || strings.ContainsFunc(v, unicode.IsControl) {
				return false
			}
			header.WriteString("; " + k + "=\"" + quote.Replace(v) + "\"")
		}
		return true
	}
	if !add(key) || !add(key+"*") {
		return "", true
	}
	for i := 0; i < maxContinuations; i++ {
		idx := key + "*" + strconv.Itoa(i)
		if !add(idx) || !add(idx+"*") {
			return "", true
		}
	}
	if !found {
		return "", false
	}
	_, parsed, err := mime.ParseMediaType(header.String())
	if err != nil {
		return "", true
	}
	return parsed[key], true
}

func (s *emailSession) CopyAttachment(route emailAttachmentRoute, dst io.Writer) (int64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if route.UID == 0 || route.UIDValidity == 0 || len(route.Part) == 0 || len(route.Part) > emailPartDepth || dst == nil ||
		slices.ContainsFunc(route.Part, func(i int) bool { return i < 1 || i > emailPartIndex }) {
		return 0, emailFail("unsupported")
	}
	ctx, end := s.operation(emailCopyTime)
	defer end()
	selection, err := s.examine(ctx, route.Mailbox)
	if err != nil {
		return 0, err
	}
	if selection.UIDValidity != route.UIDValidity || selection.UIDNext != 0 && imap.UID(route.UID) >= selection.UIDNext {
		return 0, emailFail("gone")
	}
	uid := imap.UID(route.UID)
	rows, err := s.fetchMetadata(ctx, uid, uid)
	if err != nil {
		return 0, err
	}
	if len(rows) != 1 || uint32(rows[0].uid) != route.UID {
		return 0, emailFail("gone")
	}
	var chosen *imap.BodyStructureSinglePart
	walkEmailParts(rows[0].body, func(path []int, body *imap.BodyStructureSinglePart) bool {
		if !slices.Equal(route.Part, path) {
			return true
		}
		if emailPartName(body) != "" {
			chosen = body
		}
		return false
	})
	if chosen == nil {
		return 0, emailFail("gone")
	}
	size := int64(chosen.Size)
	if size > emailBodyLimit {
		return 0, emailFail("limit")
	}
	encoding := strings.ToLower(chosen.Encoding)
	switch encoding {
	case "base64", "quoted-printable", "7bit", "8bit", "binary":
	default:
		return 0, emailFail("unsupported")
	}
	if ctx.Err() != nil {
		return 0, emailContextError(ctx.Err())
	}
	// Decode into one fixed-size buffer, never an OS temporary file. The
	// supported encodings cannot expand the payload, so the encoded size
	// also bounds the buffer. Neither the caller nor its staging writer sees
	// any bytes until the exact UID, section, and tagged OK are verified.
	spool := emailPartBuffer{buf: make([]byte, int(size))}
	defer func() { clear(spool.buf) }()
	s.conn.resetBudget(emailBodyOverhead + size)
	if err := s.fetchAttachment(ctx, imap.UIDSetNum(uid), route, &spool, encoding, size); err != nil {
		return 0, err
	}
	// A caller's Writer must not block indefinitely; arbitrary io.Writer
	// implementations cannot be interrupted while inside their Write method.
	n, err := io.Copy(dst, emailContextReader{ctx: ctx, r: bytes.NewReader(spool.buf[:spool.used])})
	if ctx.Err() != nil {
		return n, emailContextError(ctx.Err())
	}
	if err != nil {
		return n, emailFail("io")
	}
	return n, nil
}

func (s *emailSession) fetchAttachment(ctx context.Context, set imap.UIDSet, route emailAttachmentRoute, spool io.Writer, encoding string, size int64) error {
	section := &imap.FetchItemBodySection{Part: slices.Clone(route.Part), Peek: true}
	cmd := s.client.Fetch(set, &imap.FetchOptions{UID: true, BodySection: []*imap.FetchItemBodySection{section}})
	abort := func(code string) error {
		_ = s.conn.Close()
		_ = cmd.Close()
		return classifyEmailError(ctx, s.conn, emailFail(code), code)
	}
	verified := false
	for msg := cmd.Next(); msg != nil; msg = cmd.Next() {
		var uid imap.UID
		body := false
		for item := msg.Next(); item != nil; item = msg.Next() {
			switch item := item.(type) {
			case imapclient.FetchItemDataUID:
				if uid != 0 || uint32(item.UID) != route.UID {
					return abort("gone")
				}
				uid = item.UID
			case imapclient.FetchItemDataBodySection:
				if body || verified || item.Section == nil || !item.MatchCommand(section) || item.Literal == nil {
					return abort("gone")
				}
				if item.Literal.Size() > emailBodyLimit {
					return abort("limit")
				}
				if item.Literal.Size() != size {
					return abort("gone")
				}
				body = true
				if err := decodeEmailPart(ctx, spool, item.Literal, encoding, size); err != nil {
					return abort(err.Code)
				}
			case imapclient.FetchItemDataBinarySection:
				return abort("gone")
			}
		}
		if uid == imap.UID(route.UID) && body && !verified {
			verified = true
		}
	}
	// beta.8 discards UID-late literals rather than attaching them to the UID
	// command. Do not bypass that routing or guess the UID from sequence IDs.
	if err := classifyEmailError(ctx, s.conn, cmd.Close(), "unsupported"); err != nil {
		return err
	}
	if !verified {
		return emailFail("gone")
	}
	return nil
}

type emailPartBuffer struct {
	buf  []byte
	used int
}

func (b *emailPartBuffer) Write(p []byte) (int, error) {
	if len(p) > len(b.buf)-b.used {
		return 0, io.ErrShortBuffer
	}
	n := copy(b.buf[b.used:], p)
	b.used += n
	return n, nil
}

type emailContextReader struct {
	ctx context.Context
	r   io.Reader
}

func (r emailContextReader) Read(p []byte) (int, error) {
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	return r.r.Read(p)
}

func decodeEmailPart(ctx context.Context, dst io.Writer, literal io.Reader, encoding string, size int64) *emailError {
	// Let the pinned client's literal reader receive EOF to release its
	// decoder (the caller drains it when moving to the next FETCH item).
	encoded := &io.LimitedReader{R: emailContextReader{ctx: ctx, r: literal}, N: size + 1}
	var r io.Reader = encoded
	switch encoding {
	case "base64":
		r = base64.NewDecoder(base64.StdEncoding.Strict(), r)
	case "quoted-printable":
		r = quotedprintable.NewReader(r)
	}
	n, err := io.Copy(dst, io.LimitReader(r, emailBodyLimit+1))
	if ctx.Err() != nil {
		return emailContextError(ctx.Err())
	}
	if n > emailBodyLimit || encoded.N == 0 || errors.Is(err, io.ErrShortBuffer) {
		return emailFail("limit")
	}
	if err != nil {
		return emailFail("unsupported")
	}
	if encoded.N != 1 {
		return emailFail("gone")
	}
	return nil
}
