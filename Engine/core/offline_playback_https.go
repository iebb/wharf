//go:build (ios && cgo && wharf_offline_https_qa) || (!ios && wharf_offline_https_test)

package engine

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path"
	"strings"
	"sync"
	"time"
)

const (
	cacheHTTPSOp      = "cacheHTTPSFixtureStart"
	cacheHTTPSHost    = "127.0.0.1"
	cacheHTTPSUser    = "wharf-fixture"
	cacheHTTPSMaxJSON = 8 << 10
)

// The request selects a catalog entry; it cannot install a catalog or supply
// a provider spec, username, trust configuration or redirect destination.
type cacheHTTPSRequest struct {
	Op       string         `json:"op"`
	ID       string         `json:"id"`
	Origin   string         `json:"origin"`
	Path     string         `json:"path"`
	Stage    string         `json:"stage"`
	MaxBytes int64          `json:"maxBytes"`
	Expected *cacheHTTPSPin `json:"expected"`
	Password string         `json:"password"`
}

type cacheHTTPSPin struct {
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
}

type cacheHTTPSCatalog struct {
	Origin string `json:"origin"`
	Files  []struct {
		Path   string `json:"path"`
		Bytes  int64  `json:"bytes"`
		SHA256 string `json:"sha256"`
	} `json:"files"`
}

var cacheHTTPSLaunchCatalog = sync.OnceValue(func() *cacheHTTPSCatalog {
	if os.Getenv("WHARF_OFFLINE_PLAYBACK_PILOT") != "1" || os.Getenv("WHARF_OFFLINE_PLAYBACK_HTTPS") != "1" {
		return nil
	}
	return cacheParseHTTPSCatalog(os.Getenv("WHARF_OFFLINE_PLAYBACK_HTTPS_CATALOG"))
})

func cacheHTTPSDecode(raw string, dst any) bool {
	if len(raw) > cacheHTTPSMaxJSON {
		return false
	}
	dec := json.NewDecoder(strings.NewReader(raw))
	dec.DisallowUnknownFields()
	return dec.Decode(dst) == nil && dec.Decode(new(any)) == io.EOF
}

func cacheParseHTTPSCatalog(raw string) *cacheHTTPSCatalog {
	var catalog cacheHTTPSCatalog
	if !cacheHTTPSDecode(raw, &catalog) || len(catalog.Files) != 2 {
		return nil
	}
	for _, f := range catalog.Files {
		if _, ok := cacheFixtureURL(catalog.Origin, f.Path, "https"); !ok ||
			f.Bytes <= 0 || f.Bytes > cacheByteLimit || !cacheValidDigest(f.SHA256) {
			return nil
		}
	}
	first, second := catalog.Files[0], catalog.Files[1]
	if first.SHA256 == second.SHA256 || strings.EqualFold(path.Ext(first.Path), path.Ext(second.Path)) {
		return nil
	}
	return &catalog
}

func cacheHTTPSPasswordValid(password string) bool {
	if len(password) == 0 || len(password) > 128 {
		return false
	}
	for _, b := range []byte(password) {
		if b < 33 || b > 126 {
			return false
		}
	}
	return true
}

func (catalog *cacheHTTPSCatalog) admit(req cacheHTTPSRequest) (*url.URL, bool) {
	if req.Op != cacheHTTPSOp || !cacheUUID(req.ID) || req.Origin != catalog.Origin || req.Expected == nil ||
		req.MaxBytes < req.Expected.Size || req.MaxBytes > cacheByteLimit || !cacheHTTPSPasswordValid(req.Password) {
		return nil, false
	}
	for _, f := range catalog.Files {
		if req.Path == f.Path && req.Expected.Size == f.Bytes && req.Expected.SHA256 == f.SHA256 {
			return cacheFixtureURL(req.Origin, req.Path, "https")
		}
	}
	return nil, false
}

func (c *cacheJobs) callHTTPSFixture(raw string, permit func() bool) string {
	catalog := cacheHTTPSLaunchCatalog()
	if catalog == nil {
		return fail("denied", "", nil)
	}
	var req cacheHTTPSRequest
	if !cacheHTTPSDecode(raw, &req) {
		return fail("invalid", "", nil)
	}
	u, ok := catalog.admit(req)
	if !ok {
		return fail("invalid", "", nil)
	}
	return c.start(cacheRequest{
		Dst: &spec{Kind: "local", Root: req.Stage},
		Expected: &fileVersion{Size: req.Expected.Size, SHA256: req.Expected.SHA256},
	}, strings.ToLower(req.ID), u, cacheHTTPSExchange(req.Password, nil), permit)
}

// Production passes nil RootCAs, delegating to the platform trust store.
// Scoped Go unit tests can use generated roots without modifying host trust.
func cacheHTTPSExchange(password string, roots *x509.CertPool) cacheExchange {
	return func(ctx context.Context, raw net.Conn, req *http.Request) (net.Conn, string) {
		defer func() { password = "" }()
		conn := tls.Client(raw, &tls.Config{
			ServerName: cacheHTTPSHost,
			MinVersion: tls.VersionTLS12,
			RootCAs:    roots,
			NextProtos: []string{"http/1.1"},
			// Normal chain verification remains enabled. Also require the literal
			// IP SAN explicitly, independent of platform hostname policy.
			VerifyConnection: func(state tls.ConnectionState) error {
				return state.PeerCertificates[0].VerifyHostname(cacheHTTPSHost)
			},
		})
		handshake, cancel := context.WithTimeout(ctx, 10*time.Second)
		err := conn.HandshakeContext(handshake)
		cancel()
		if err != nil || ctx.Err() != nil {
			return nil, "tls"
		}
		req.SetBasicAuth(cacheHTTPSUser, password)
		defer req.Header.Del("Authorization")
		return cacheWriteGET(ctx, conn, req)
	}
}
