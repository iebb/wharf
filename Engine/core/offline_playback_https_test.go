//go:build !ios && wharf_offline_https_test

package engine

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func cacheHTTPSUnitCatalog(origin string, req cacheRequest) string {
	return fmt.Sprintf(`{"origin":%q,"files":[{"path":%q,"bytes":%d,"sha256":%q},{"path":"QA Playback/Frame Clock.mp4","bytes":42,"sha256":%q}]}`,
		origin, req.Path, req.Expected.Size, req.Expected.SHA256, strings.Repeat("b", 64))
}

func TestCacheHTTPSCatalogAndCommandAreBound(t *testing.T) {
	const origin = "https://127.0.0.1:20443"
	c, stage, legacy := cacheTestPrepare(t, origin)
	raw := cacheHTTPSUnitCatalog(origin, legacy)
	catalog := cacheParseHTTPSCatalog(raw)
	if catalog == nil || cacheParseHTTPSCatalog(raw+` {}`) != nil {
		t.Fatal("exact catalog parsing failed")
	}
	for _, bad := range []string{
		strings.Replace(raw, "https:", "http:", 1),
		strings.Replace(raw, "127.0.0.1", "localhost", 1),
		strings.Replace(raw, ":20443", ":020443", 1),
		strings.Replace(raw, ":20443", ":20443/", 1),
		strings.Replace(raw, "Frame Clock.mp4", "Frame Clock.m4a", 1),
		strings.Replace(raw, "Frame Clock.mp4", "../Frame Clock.mp4", 1),
		strings.Replace(raw, strings.Repeat("b", 64), legacy.Expected.SHA256, 1),
	} {
		if cacheParseHTTPSCatalog(bad) != nil {
			t.Fatal("accepted out-of-scope catalog")
		}
	}
	req := cacheHTTPSRequest{Op: cacheHTTPSOp, ID: legacy.ID, Origin: origin, Path: legacy.Path, Stage: stage,
		Expected: &cacheHTTPSPin{Size: legacy.Expected.Size, SHA256: legacy.Expected.SHA256}, MaxBytes: legacy.MaxBytes, Password: rand.Text()}
	u, ok := catalog.admit(req)
	if !ok || u.EscapedPath() != "/QA%20Playback/Tone%20Clock.m4a" {
		t.Fatal("exact catalog entry was not admitted")
	}
	for _, alter := range []func(*cacheHTTPSRequest){
		func(r *cacheHTTPSRequest) { r.Password = "" },
		func(r *cacheHTTPSRequest) { r.Password += "\n" },
		func(r *cacheHTTPSRequest) { r.Path = "Other.m4a" },
		func(r *cacheHTTPSRequest) { r.Origin = "https://127.0.0.1:20444" },
		func(r *cacheHTTPSRequest) { r.Expected.Size++ },
		func(r *cacheHTTPSRequest) { r.Expected.SHA256 = strings.Repeat("b", 64) },
		func(r *cacheHTTPSRequest) { r.MaxBytes-- },
	} {
		bad := req
		pin := *req.Expected
		bad.Expected = &pin
		alter(&bad)
		if _, ok := catalog.admit(bad); ok {
			t.Fatal("accepted command not bound to catalog")
		}
	}
	if got := cacheTestCall(t, c, legacy); got.OK || got.Code != "invalid" {
		t.Fatal("anonymous command admitted HTTPS")
	}
	for _, op := range []string{"cacheStatus", "cacheCancel", "cacheStart"} {
		if got := cacheTestDecode(t, c.call(`{"op":"`+op+`","id":"`+legacy.ID+`","password":"not-a-credential"}`)); got.OK || got.Code != "invalid" {
			t.Fatal("ordinary cache command admitted password field")
		}
	}
	cacheTestNoPayload(t, stage)
}

// Synthetic PKI for a host-only loopback unit test. Native QA uses the
// Simulator trust store instead, via the nil-root application path.
func cacheHTTPSUnitCertificate(t *testing.T, san net.IP) (tls.Certificate, *x509.CertPool) {
	t.Helper()
	newKey := func() *ecdsa.PrivateKey {
		key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			t.Fatal(err)
		}
		return key
	}
	caKey, leafKey := newKey(), newKey()
	now := time.Now()
	ca := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "Wharf ephemeral unit CA"},
		NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour), BasicConstraintsValid: true, IsCA: true, KeyUsage: x509.KeyUsageCertSign}
	caDER, err := x509.CreateCertificate(rand.Reader, ca, ca, &caKey.PublicKey, caKey)
	if err != nil {
		t.Fatal(err)
	}
	parsed, err := x509.ParseCertificate(caDER)
	if err != nil {
		t.Fatal(err)
	}
	leaf := &x509.Certificate{SerialNumber: big.NewInt(2), Subject: pkix.Name{CommonName: cacheHTTPSHost},
		NotBefore: ca.NotBefore, NotAfter: ca.NotAfter, IPAddresses: []net.IP{san},
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	leafDER, err := x509.CreateCertificate(rand.Reader, leaf, parsed, &leafKey.PublicKey, caKey)
	if err != nil {
		t.Fatal(err)
	}
	roots := x509.NewCertPool()
	roots.AddCert(parsed)
	return tls.Certificate{Certificate: [][]byte{leafDER}, PrivateKey: leafKey}, roots
}

func TestCacheHTTPSWorkerFencesBeforeDialAndGET(t *testing.T) {
	cacheTestWorkerFence(t, func(s *httptest.Server) cacheExchange {
		cert, roots := cacheHTTPSUnitCertificate(t, net.ParseIP(cacheHTTPSHost))
		s.TLS = &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS12}
		s.StartTLS()
		return cacheHTTPSExchange(rand.Text(), roots)
	})
}

func TestCacheHTTPSVerifiedSingleGETAndFailures(t *testing.T) {
	for _, tc := range []struct {
		name, code   string
		status, gets int
	}{
		{name: "exact", status: 200, gets: 1},
		{name: "wrong password", code: "auth", status: 401, gets: 1},
		{name: "redirect", code: "response", status: 302, gets: 1},
		{name: "unknown CA", code: "tls"},
		{name: "wrong SAN", code: "tls"},
		{name: "digest mismatch", code: "digest", status: 200, gets: 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			san := net.ParseIP(cacheHTTPSHost)
			if tc.name == "wrong SAN" {
				san = net.ParseIP("127.0.0.2")
			}
			cert, roots := cacheHTTPSUnitCertificate(t, san)
			if tc.name == "unknown CA" {
				roots = x509.NewCertPool()
			}
			secret := rand.Text()
			supplied := secret
			if tc.name == "wrong password" {
				supplied = rand.Text()
			}
			var gotRequests atomic.Int32
			s := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				gotRequests.Add(1)
				user, pass, ok := r.BasicAuth()
				if r.TLS == nil || r.Method != http.MethodGet || r.RequestURI != "/QA%20Playback/Tone%20Clock.m4a" ||
					!ok || user != cacheHTTPSUser || r.Header.Get("Accept-Encoding") != "identity" || !r.Close ||
					r.Header.Get("Range") != "" || r.Header.Get("Cookie") != "" {
					t.Error("unexpected authenticated request shape")
				}
				if pass != secret {
					w.Header().Set("WWW-Authenticate", `Basic realm="fixture"`)
					w.WriteHeader(http.StatusUnauthorized)
					return
				}
				if tc.status == http.StatusFound {
					w.Header().Set("Location", "/should-not-follow")
					w.WriteHeader(http.StatusFound)
					return
				}
				body := cacheTestBody
				if tc.name == "digest mismatch" {
					body = strings.Repeat("X", len(body))
				}
				w.Header().Set("Content-Length", strconv.Itoa(len(body)))
				_, _ = io.WriteString(w, body)
			}))
			s.TLS = &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS12}
			s.StartTLS()
			defer s.Close()
			c, stage, legacy := cacheTestPrepare(t, s.URL)
			catalog := cacheParseHTTPSCatalog(cacheHTTPSUnitCatalog(s.URL, legacy))
			if catalog == nil {
				t.Fatal("invalid generated catalog")
			}
			u, ok := catalog.admit(cacheHTTPSRequest{Op: cacheHTTPSOp, ID: legacy.ID, Origin: s.URL, Path: legacy.Path,
				Stage: stage, MaxBytes: legacy.MaxBytes, Expected: &cacheHTTPSPin{Size: legacy.Expected.Size, SHA256: legacy.Expected.SHA256}, Password: supplied})
			if !ok {
				t.Fatal("fixture did not admit")
			}
			if got := cacheTestDecode(t, c.start(legacy, strings.ToLower(legacy.ID), u, cacheHTTPSExchange(supplied, roots), nil)); !got.OK {
				t.Fatalf("staging job did not start: %+v", got)
			}
			got := cacheTestStatus(t, c, true)
			if got.Code != tc.code || int(gotRequests.Load()) != tc.gets {
				t.Fatalf("terminal=%+v requests=%d", got, gotRequests.Load())
			}
			if tc.code != "" {
				if got.State != "failed" || got.SHA256 != "" {
					t.Fatalf("failure published: %+v", got)
				}
				cacheTestNoPayload(t, stage)
				return
			}
			body, err := os.ReadFile(filepath.Join(stage, cachePayload))
			if err != nil || got.State != "staged" || string(body) != cacheTestBody || got.SHA256 != legacy.Expected.SHA256 {
				t.Fatal("exact authenticated payload was not staged")
			}
		})
	}
}
