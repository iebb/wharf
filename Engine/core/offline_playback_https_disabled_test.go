//go:build (!ios || !cgo || !wharf_offline_https_qa) && (ios || !wharf_offline_https_test)

package engine

import "testing"

func TestCacheHTTPSFixtureDisabled(t *testing.T) {
	t.Setenv("WHARF_OFFLINE_PLAYBACK_PILOT", "1")
	t.Setenv("WHARF_OFFLINE_PLAYBACK_HTTPS", "1")
	got := cacheTestDecode(t, Call(`{"op":"cacheHTTPSFixtureStart"}`))
	if got.OK || got.Code != "denied" {
		t.Fatalf("unexpected ordinary archive reply: %+v", got)
	}
}
