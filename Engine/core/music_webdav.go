package engine

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"encoding/base64"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"path"
	"strconv"
	"strings"

	"github.com/rclone/rclone/backend/webdav"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/lib/rest"
)

// A per-object expectation, never a transport hook or another HTTP client.
// Swift supplies the saved-account and play eligibility gates before Begin.
type musicSource struct {
	open func(context.Context, func(*http.Response), ...fs.OpenOption) (io.ReadCloser, error)
	url  string
	auth [sha256.Size]byte
	ext  string
}

func musicSourceFor(s spec, remote string, obj fs.Object) *musicSource {
	o, ok := obj.(*webdav.Object)
	if !ok || s.Kind != "webdav" || s.Guest || strings.TrimSpace(s.User) == "" || strings.ContainsAny(s.User, ":\r\n") {
		return nil
	}
	ext := strings.ToLower(path.Ext(remote))
	if ext != ".mp3" && ext != ".m4a" && ext != ".flac" {
		return nil
	}
	u, err := url.Parse(s.URL)
	if err != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil || strings.ContainsAny(s.URL, "?#") {
		return nil
	}
	root := strings.Trim(s.Root, "/")
	clean, err := cleanRemote(root)
	if err != nil || clean != root {
		return nil
	}
	// Pinned WebDAV vendor "other" appends the escaped root/object to
	// its slash-terminated endpoint. Decline any rewriting or redirection.
	endpoint := u.String()
	if !strings.HasSuffix(endpoint, "/") {
		endpoint += "/"
	}
	return &musicSource{
		open: o.WharfMusicOpen,
		url:  endpoint + rest.URLPathEscapeAll(path.Join(root, remote)),
		auth: sha256.Sum256([]byte("Basic " + base64.StdEncoding.EncodeToString([]byte(s.User+":"+s.Pass)))),
		ext:  ext,
	}
}

func musicHeader(h http.Header, name, want string) bool {
	values := h.Values(name)
	if want == "" {
		return len(values) == 0
	}
	return len(values) == 1 && values[0] == want
}

// A successful ordinary GET/partial GET can be stored privately by default.
// Never guess at restrictions, unknown directives, varying credentials, or
// content types (Swift also verifies the actual media and rejects protection).
func (s *musicSource) cacheable(h http.Header) bool {
	for _, key := range []string{"Pragma", "Expires", "Age", "Warning", "Set-Cookie", "Authentication-Info", "WWW-Authenticate",
		"Content-Location", "Location", "Transfer-Encoding", "Trailer", "Content-Protection", "X-DRM"} {
		if !musicHeader(h, key, "") {
			return false
		}
	}
	if varies := h.Values("Vary"); len(varies) != 0 && (len(varies) != 1 || !strings.EqualFold(varies[0], "Accept-Encoding")) {
		return false
	}
	if enc := h.Values("Content-Encoding"); len(enc) != 0 && (len(enc) != 1 || !strings.EqualFold(enc[0], "identity")) {
		return false
	}
	seen := make(map[string]bool)
	for _, line := range h.Values("Cache-Control") {
		if len(line) > 512 {
			return false
		}
		for _, part := range strings.Split(line, ",") {
			// There is no TTL or revalidation at replay. Even a currently
			// fresh max-age response could expire before the next play.
			key := strings.ToLower(strings.TrimSpace(part))
			if seen[key] {
				return false
			}
			seen[key] = true
			switch key {
			case "public", "immutable", "no-transform":
			default:
				return false
			}
		}
	}
	if len(h.Values("Content-Type")) != 1 {
		return false
	}
	switch strings.ToLower(h.Get("Content-Type")) {
	case "application/octet-stream":
		return true
	case "audio/mpeg", "audio/mp3":
		return s.ext == ".mp3"
	case "audio/mp4", "audio/m4a", "audio/x-m4a":
		return s.ext == ".m4a"
	case "audio/flac", "audio/x-flac":
		return s.ext == ".flac"
	}
	return false
}

// Validate both sides of the actual rclone exchange. No metadata is taken
// from the player's Range header alone. Keep only a bounded strong validator.
func (s *musicSource) validator(resp *http.Response, span byteRange, ranged bool, size int64) string {
	if size <= 0 || span.start < 0 || span.end < span.start || span.end >= size || (!ranged && span.length() != size) ||
		resp == nil || resp.Body == nil || resp.TLS == nil || !resp.TLS.HandshakeComplete ||
		resp.TLS.Version < tls.VersionTLS12 || len(resp.TLS.VerifiedChains) == 0 ||
		!(resp.ProtoMajor == 1 && resp.ProtoMinor == 1 || resp.ProtoMajor == 2 && resp.ProtoMinor == 0) ||
		resp.Uncompressed || len(resp.TransferEncoding) != 0 || len(resp.Trailer) != 0 {
		return ""
	}
	req := resp.Request
	if req == nil || req.Response != nil || req.Method != http.MethodGet || req.URL == nil ||
		req.URL.Scheme != "https" || req.URL.String() != s.url || req.Host != req.URL.Host ||
		len(req.Header.Values("Authorization")) != 1 || !musicHeader(req.Header, "Cookie", "") ||
		!musicHeader(req.Header, "Cache-Control", "") || !musicHeader(req.Header, "Pragma", "") {
		return ""
	}
	auth := sha256.Sum256([]byte(req.Header.Get("Authorization")))
	if subtle.ConstantTimeCompare(auth[:], s.auth[:]) != 1 {
		return ""
	}
	status, requestRange, contentRange := http.StatusOK, "", ""
	if ranged {
		status = http.StatusPartialContent
		requestRange = fmt.Sprintf("bytes=%d-%d", span.start, span.end)
		contentRange = fmt.Sprintf("bytes %d-%d/%d", span.start, span.end, size)
	}
	h := resp.Header
	if resp.StatusCode != status || !musicHeader(req.Header, "Range", requestRange) ||
		!musicHeader(h, "Content-Range", contentRange) || resp.ContentLength != span.length() ||
		!musicHeader(h, "Content-Length", strconv.FormatInt(span.length(), 10)) || !s.cacheable(h) {
		return ""
	}
	tags := h.Values("ETag")
	if len(tags) != 1 || len(tags[0]) < 3 || len(tags[0]) > 512 {
		return ""
	}
	tag := tags[0]
	if tag == `"*"` || tag[0] != '"' || tag[len(tag)-1] != '"' {
		return ""
	}
	for _, ch := range tag[1 : len(tag)-1] {
		if ch < '!' || ch == '"' || ch > '~' {
			return ""
		}
	}
	return tag
}
