//go:build (!ios || !cgo || !wharf_offline_https_qa) && (ios || !wharf_offline_https_test)

package engine

func (*cacheJobs) callHTTPSFixture(string, func() bool) string {
	return fail("denied", "", nil)
}
