package engine

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/emersion/go-imap/v2"
)

// Scripted, loopback-only TLS server; the fixtures assert command families and
// exact UID/section guards without adding a second IMAP implementation.
type emailTestServer struct {
	client *bufio.Scanner
	server io.Writer
}

func (s *emailTestServer) reply(text string) error {
	_, err := io.WriteString(s.server, text)
	return err
}

func (s *emailTestServer) command(want string, response func(string) string) error {
	for s.client.Scan() {
		tag, command, ok := strings.Cut(s.client.Text(), " ")
		if ok && command == "CAPABILITY" {
			if err := s.reply("* CAPABILITY IMAP4rev1\r\n" + tag + " OK capabilities\r\n"); err != nil {
				return err
			}
			continue
		}
		if strings.HasSuffix(want, " (metadata)") {
			prefix := strings.TrimSuffix(want, "(metadata)")
			items := strings.Fields(strings.TrimSuffix(strings.TrimPrefix(command, prefix+"("), ")"))
			slices.Sort(items)
			if ok && strings.HasPrefix(command, prefix+"(") && strings.HasSuffix(command, ")") &&
				slices.Equal(items, []string{"BODYSTRUCTURE", "ENVELOPE", "INTERNALDATE", "UID"}) {
				return s.reply(response(tag))
			}
		} else if ok && command == want {
			return s.reply(response(tag))
		}
		return fmt.Errorf("expected %q; received unexpected command %q", want, command)
	}
	return fmt.Errorf("missing expected command %q: %v", want, s.client.Err())
}

func (s *emailTestServer) login() error {
	if err := s.reply("* OK [CAPABILITY IMAP4rev1] ready\r\n"); err != nil {
		return err
	}
	return s.command(`LOGIN "fixture-user" "fixture-pass"`, func(tag string) string {
		return tag + " OK [CAPABILITY IMAP4rev1] authenticated\r\n"
	})
}

func (s *emailTestServer) examine(validity int) error {
	return s.command("EXAMINE INBOX", func(tag string) string {
		return fmt.Sprintf("* 1 EXISTS\r\n* OK [UIDVALIDITY %d] stable\r\n* OK [UIDNEXT 9] predicted\r\n%s OK [READ-ONLY] examined\r\n", validity, tag)
	})
}

func (s *emailTestServer) metadata(set string, size int) error {
	return s.command("UID FETCH "+set+" (metadata)", func(tag string) string {
		return emailTestMetadataRow(size) + tag + " OK metadata\r\n"
	})
}

func emailTestMetadataRow(size int) string {
	return fmt.Sprintf(`* 1 FETCH (UID 8 ENVELOPE ("Mon, 1 Dec 2025 08:00:00 +0000" NIL (("Alice" NIL "alice" "example.invalid")) NIL NIL NIL NIL NIL NIL NIL) INTERNALDATE "02-Dec-2025 08:00:00 +0000" BODYSTRUCTURE (("TEXT" "PLAIN" NIL NIL NIL "7BIT" 3 1 NIL NIL NIL NIL) ("APPLICATION" "PDF" NIL NIL NIL "BASE64" %d NIL ("ATTACHMENT" ("FILENAME*0*" "UTF-8''caf%%C3" "FILENAME*1*" "%%A9.pdf")) NIL NIL) "MIXED"))`, size) + "\r\n"
}

func startEmailTestServer(t *testing.T, script func(*emailTestServer) error) (emailCredentials, *x509.CertPool) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	template := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "Wharf loopback fixture"},
		NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour),
		BasicConstraintsValid: true, IsCA: true,
		KeyUsage: x509.KeyUsageCertSign | x509.KeyUsageDigitalSignature,
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		IPAddresses: []net.IP{net.IPv4(127, 0, 0, 1)},
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	roots := x509.NewCertPool()
	roots.AddCert(cert)
	l, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{
		MinVersion: tls.VersionTLS12,
		Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key}},
	})
	if err != nil {
		t.Fatal(err)
	}
	serverDone := make(chan error, 1)
	go func() {
		conn, err := l.Accept()
		if err != nil {
			serverDone <- err
			return
		}
		defer conn.Close()
		_ = conn.SetDeadline(time.Now().Add(8 * time.Second))
		s := &emailTestServer{client: bufio.NewScanner(conn), server: conn}
		if err := script(s); err != nil {
			serverDone <- err
			return
		}
		// Closing is by socket, not by an IMAP command. (Some servers may
		// provoke an extra CAPABILITY when not using a tagged capability.)
		for s.client.Scan() {
			command := s.client.Text()
			if !strings.HasSuffix(command, " CAPABILITY") {
				serverDone <- fmt.Errorf("unexpected command after script: %s", command)
				return
			}
		}
		serverDone <- nil
	}()
	t.Cleanup(func() {
		_ = l.Close()
		select {
		case err := <-serverDone:
			if err != nil {
				t.Error(err)
			}
		case <-time.After(10 * time.Second):
			t.Error("fixture did not exit")
		}
	})
	host, port, err := net.SplitHostPort(l.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	return emailCredentials{host, port, "fixture-user", "fixture-pass"}, roots
}

func openEmailTestSession(t *testing.T, script func(*emailTestServer) error) *emailSession {
	t.Helper()
	creds, roots := startEmailTestServer(t, script)
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	t.Cleanup(cancel)
	session, err := dialReadOnlyEmail(ctx, creds, roots)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = session.Close() })
	return session
}

func TestReadOnlyEmailListAndCopy(t *testing.T) {
	// Copy must not need an OS scratch directory outside caller-owned staging.
	t.Setenv("TMPDIR", filepath.Join(t.TempDir(), "absent"))
	session := openEmailTestSession(t, func(s *emailTestServer) error {
		if err := s.login(); err != nil {
			return err
		}
		if err := s.command(`LIST "" "*"`, func(tag string) string {
			return "* LIST (\\Noselect) \"/\" \"Parent\"\r\n* LIST () \"/\" \"Parent/Archive\"\r\n* LIST () \"/\" INBOX\r\n" + tag + " OK listed\r\n"
		}); err != nil {
			return err
		}
		if err := s.examine(41); err != nil {
			return err
		}
		if err := s.metadata("1:8", 8); err != nil {
			return err
		}
		if err := s.examine(41); err != nil {
			return err
		}
		if err := s.metadata("8", 8); err != nil {
			return err
		}
		return s.command("UID FETCH 8 (UID BODY.PEEK[2])", func(tag string) string {
			return "* 1 FETCH (UID 7 BODY[2] {8}\r\nZXh0cmE=)\r\n* 2 FETCH (UID 8 BODY[2] {8}\r\naGVsbG8=)\r\n" + tag + " OK fetched\r\n"
		})
	})
	boxes, err := session.Mailboxes()
	if err != nil || !slices.Equal(boxes, []string{"INBOX", "Parent/Archive"}) {
		t.Fatalf("mailboxes = %q, %v", boxes, err)
	}
	attachments, err := session.Attachments("INBOX")
	if err != nil || len(attachments) != 1 {
		t.Fatalf("attachments = %+v, %v", attachments, err)
	}
	part := attachments[0]
	if part.Name != "café.pdf" || part.Sender != "alice@example.invalid" || part.Sent.Day() != 1 || part.EncodedSize != 8 || part.MIMEType != "application/pdf" ||
		part.Route.Mailbox != "INBOX" || part.Route.UIDValidity != 41 || part.Route.UID != 8 || !slices.Equal(part.Route.Part, []int{2}) {
		t.Fatalf("unexpected attachment: %+v", part)
	}
	var got bytes.Buffer
	n, err := session.CopyAttachment(part.Route, &got)
	if err != nil || n != 5 || got.String() != "hello" {
		t.Fatalf("copy = %d, %q, %v", n, got.String(), err)
	}
}

func TestReadOnlyEmailMetadataWindow(t *testing.T) {
	t.Run("duplicate UID is listed once", func(t *testing.T) {
		session := openEmailTestSession(t, func(s *emailTestServer) error {
			if err := s.login(); err != nil {
				return err
			}
			if err := s.examine(41); err != nil {
				return err
			}
			return s.command("UID FETCH 1:8 (metadata)", func(tag string) string {
				row := emailTestMetadataRow(8)
				return row + row + tag + " OK metadata\r\n"
			})
		})
		attachments, err := session.Attachments("INBOX")
		if err != nil || len(attachments) != 1 || attachments[0].Route.UID != 8 {
			t.Fatalf("attachments = %+v, %v; expected a single attachment for UID 8", attachments, err)
		}
	})
	t.Run("oversized window is rejected before touching the client", func(t *testing.T) {
		rows, err := (&emailSession{}).fetchMetadata(context.Background(), 1, emailUIDWindow+1)
		var typed *emailError
		if len(rows) != 0 || !errors.As(err, &typed) || typed.Code != "limit" {
			t.Fatalf("rows = %+v, %v; expected limit", rows, err)
		}
	})
}

func TestReadOnlyEmailCopyGuards(t *testing.T) {
	for _, tc := range []struct {
		name     string
		validity int
		size     int
		part     int
		response string
		code     string
	}{
		{"stale validity", 42, 0, 2, "", "gone"},
		{"unnamed part", 41, 8, 1, "", "gone"},
		{"oversized metadata", 41, emailBodyLimit + 1, 2, "", "limit"},
		{"oversized literal", 41, 8, 2, fmt.Sprintf("* 1 FETCH (UID 8 BODY[2] {%d}\r\n", emailBodyLimit+1), "limit"},
		{"wrong UID", 41, 8, 2, "* 1 FETCH (UID 9 BODY[2] {8}\r\naGVsbG8=)\r\n%s OK fetched\r\n", "gone"},
		{"UID-late", 41, 8, 2, "* 1 FETCH (BODY[2] {8}\r\naGVsbG8= UID 8)\r\n%s OK fetched\r\n", "gone"},
		{"wrong section", 41, 8, 2, "* 1 FETCH (UID 8 BODY[1] {8}\r\naGVsbG8=)\r\n%s OK fetched\r\n", "gone"},
		{"tagged failure", 41, 8, 2, "* 1 FETCH (UID 8 BODY[2] {8}\r\naGVsbG8=)\r\n%s NO [NONEXISTENT] private-server-text\r\n", "gone"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			session := openEmailTestSession(t, func(s *emailTestServer) error {
				if err := s.login(); err != nil {
					return err
				}
				if err := s.examine(tc.validity); err != nil || tc.validity != 41 {
					return err
				}
				if err := s.metadata("8", tc.size); err != nil || tc.response == "" {
					return err
				}
				return s.command("UID FETCH 8 (UID BODY.PEEK[2])", func(tag string) string {
					return strings.Replace(tc.response, "%s", tag, 1)
				})
			})
			var got bytes.Buffer
			n, err := session.CopyAttachment(emailAttachmentRoute{"INBOX", 41, 8, []int{tc.part}}, &got)
			var typed *emailError
			if !errors.As(err, &typed) || typed.Code != tc.code || n != 0 || got.Len() != 0 || strings.Contains(err.Error(), "private-server-text") {
				t.Fatalf("copy = %d, %d bytes, %v; expected %q", n, got.Len(), err, tc.code)
			}
		})
	}
}

func TestReadOnlyEmailTrustAndCancel(t *testing.T) {
	t.Run("normal roots reject fixture", func(t *testing.T) {
		creds, _ := startEmailTestServer(t, func(s *emailTestServer) error {
			// Drive the TLS handshake; nothing can be sent until it succeeds.
			if s.client.Scan() {
				return errors.New("client sent a command to an untrusted endpoint")
			}
			return nil
		})
		ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
		defer cancel()
		session, err := dialReadOnlyEmail(ctx, creds, nil)
		if session != nil {
			_ = session.Close()
		}
		var typed *emailError
		if !errors.As(err, &typed) || typed.Code != "trust" {
			t.Fatalf("untrusted dial: %v", err)
		}
	})
	t.Run("cancel pending EXAMINE", func(t *testing.T) {
		waiting := make(chan struct{})
		creds, roots := startEmailTestServer(t, func(s *emailTestServer) error {
			if err := s.login(); err != nil {
				return err
			}
			return s.command("EXAMINE INBOX", func(string) string {
				close(waiting)
				return "" // the script keeps the socket open without a reply
			})
		})
		ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
		defer cancel()
		session, err := dialReadOnlyEmail(ctx, creds, roots)
		if err != nil {
			t.Fatal(err)
		}
		defer session.Close()
		done := make(chan error, 1)
		go func() {
			_, err := session.Attachments("INBOX")
			done <- err
		}()
		select {
		case <-waiting:
		case <-time.After(3 * time.Second):
			t.Fatal("fixture did not see EXAMINE")
		}
		cancel()
		select {
		case err := <-done:
			var typed *emailError
			if !errors.As(err, &typed) || typed.Code != "canceled" {
				t.Fatalf("canceled command: %v", err)
			}
		case <-time.After(3 * time.Second):
			t.Fatal("command did not unblock after cancel")
		}
	})
}

func TestEmailPartNameAndDecoding(t *testing.T) {
	for _, tc := range []struct {
		params map[string]string
		name   string
	}{
		{map[string]string{"filename": " =?UTF-8?B?Y2Fmw6kucGRm?= "}, " café.pdf "},
		{map[string]string{"filename": ` two "quotes"; 20%.pdf `}, ` two "quotes"; 20%.pdf `},
		{map[string]string{"filename*": "UTF-8''..%2Fbad.pdf"}, ""},
		{map[string]string{"filename": `F:\bad.pdf`}, ""},
		{map[string]string{"filename": "bad\x00.pdf"}, ""},
	} {
		bs := &imap.BodyStructureSinglePart{Extended: &imap.BodyStructureSinglePartExt{Disposition: &imap.BodyStructureDisposition{Params: tc.params}}}
		if name := emailPartName(bs); name != tc.name {
			t.Errorf("name from %v: %q, want %q", tc.params, name, tc.name)
		}
	}
	for _, tc := range []struct{ encoding, wire, decoded string }{
		{"base64", "YQ==\r\n", "a"},
		{"quoted-printable", "a=3D=\r\nb", "a=b"},
		{"binary", "a\x00b", "a\x00b"},
		{"7bit", "", ""},
	} {
		var got bytes.Buffer
		if err := decodeEmailPart(context.Background(), &got, strings.NewReader(tc.wire), tc.encoding, int64(len(tc.wire))); err != nil || got.String() != tc.decoded {
			t.Errorf("decode %s = %q, %v", tc.encoding, got.String(), err)
		}
	}
}
