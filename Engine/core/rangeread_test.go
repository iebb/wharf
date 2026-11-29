package engine

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

type rangeResult struct {
	OK   bool   `json:"ok"`
	Code string `json:"code"`
	Data struct {
		Data    string `json:"data"`
		Size    int64  `json:"size"`
		HasSize bool   `json:"hasSize"`
		Bytes   int64  `json:"bytes"`
	} `json:"data"`
}

func callReadRange(t *testing.T, dir, name string, offset, maxBytes int64) (rangeResult, []byte) {
	t.Helper()
	return callReadRangeWithExpectedSize(t, dir, name, offset, maxBytes, nil)
}

func callReadRangeWithExpectedSize(t *testing.T, dir, name string, offset, maxBytes int64, expectedSize *int64) (rangeResult, []byte) {
	t.Helper()
	body, _ := json.Marshal(map[string]any{
		"op": "readRange", "spec": map[string]any{"kind": "local", "root": dir},
		"path": name, "offset": offset, "maxBytes": maxBytes, "expectedSize": expectedSize,
	})
	var result rangeResult
	if err := json.Unmarshal([]byte(Call(string(body))), &result); err != nil {
		t.Fatalf("bad response: %v", err)
	}
	data, err := base64.StdEncoding.DecodeString(result.Data.Data)
	if err != nil {
		t.Fatalf("bad data: %v", err)
	}
	return result, data
}

func rangeFixture(t *testing.T, size int) (string, []byte) {
	t.Helper()
	dir := t.TempDir()
	payload := make([]byte, size)
	for i := range payload {
		payload[i] = byte(i * 7)
	}
	if err := os.WriteFile(filepath.Join(dir, "photo one.jpg"), payload, 0o600); err != nil {
		t.Fatal(err)
	}
	return dir, payload
}

func TestReadRangeReturnsOnlyTheSpan(t *testing.T) {
	dir, payload := rangeFixture(t, 10_000)
	result, data := callReadRange(t, dir, "photo one.jpg", 100, 50)
	if !result.OK || result.Data.Size != 10_000 || !result.Data.HasSize || result.Data.Bytes != 50 {
		t.Fatalf("unexpected result: %+v", result)
	}
	if !bytes.Equal(data, payload[100:150]) {
		t.Fatal("span content differs")
	}
}

func TestReadRangeStopsAtTheEnd(t *testing.T) {
	dir, payload := rangeFixture(t, 1000)
	result, data := callReadRange(t, dir, "photo one.jpg", 990, 4096)
	if !result.OK || result.Data.Bytes != 10 || !bytes.Equal(data, payload[990:]) {
		t.Fatalf("unexpected tail: %+v", result)
	}
	result, data = callReadRange(t, dir, "photo one.jpg", 1000, 10)
	if !result.OK || len(data) != 0 || result.Data.Size != 1000 {
		t.Fatalf("read past the end must be empty: %+v", result)
	}
}

func TestReadRangeRejectsChangedObjectSize(t *testing.T) {
	dir, payload := rangeFixture(t, 100)
	// With no precondition the old 999-byte prefix would clamp to, and
	// consume, the whole shorter replacement.
	expectedSize := int64(1000)
	result, data := callReadRangeWithExpectedSize(t, dir, "photo one.jpg", 0, 999, &expectedSize)
	if result.OK || result.Code != "changed" || len(data) != 0 {
		t.Fatalf("expected a size mismatch with no data, got %+v", result)
	}
	expectedSize = 100
	result, data = callReadRangeWithExpectedSize(t, dir, "photo one.jpg", 0, 99, &expectedSize)
	if !result.OK || !bytes.Equal(data, payload[:99]) {
		t.Fatalf("matching size should return the requested span, got %+v", result)
	}
}

func TestReadRangeIsCapped(t *testing.T) {
	dir, payload := rangeFixture(t, maxRangeBytes+(1<<20))
	for _, asked := range []int64{0, -1, maxRangeBytes + 1, 64 << 20} {
		result, data := callReadRange(t, dir, "photo one.jpg", 0, asked)
		if !result.OK || int64(len(data)) != maxRangeBytes || result.Data.Bytes != maxRangeBytes {
			t.Fatalf("maxBytes %d: got %d bytes, want the %d cap", asked, len(data), maxRangeBytes)
		}
		if !bytes.Equal(data, payload[:maxRangeBytes]) {
			t.Fatalf("maxBytes %d: content differs", asked)
		}
	}
}

func TestReadRangeRefusesBadRequests(t *testing.T) {
	dir, _ := rangeFixture(t, 100)
	if result, _ := callReadRange(t, dir, "photo one.jpg", -5, 10); result.OK {
		t.Fatal("negative offset must fail")
	}
	if result, _ := callReadRange(t, dir, "../photo one.jpg", 0, 10); result.OK {
		t.Fatal("a path outside the location must fail")
	}
	if result, _ := callReadRange(t, dir, "", 0, 10); result.OK {
		t.Fatal("an empty path must fail")
	}
	if result, _ := callReadRange(t, dir, "missing.jpg", 0, 10); result.OK || result.Code != "notfound" {
		t.Fatalf("missing file: %+v", result)
	}
	var missing rangeResult
	_ = json.Unmarshal([]byte(Call(`{"op":"readRange","path":"a.jpg"}`)), &missing)
	if missing.OK {
		t.Fatal("a request without a location must fail")
	}
}

func TestReadRangeReusesTheOpenedLocation(t *testing.T) {
	dir, _ := rangeFixture(t, 100)
	s := spec{Kind: "local", Root: dir}
	first, _, err := rangeFs(s, rangeFsIdle)
	if err != nil {
		t.Fatal(err)
	}
	second, _, err := rangeFs(s, rangeFsIdle)
	if err != nil || first != second {
		t.Fatal("the same location should be reused")
	}
	other, _, err := rangeFs(spec{Kind: "local", Root: t.TempDir()}, rangeFsIdle)
	if err != nil || other == first {
		t.Fatal("a different spec must open its own location")
	}
	for i := 0; i < rangeFsEntries+2; i++ {
		if _, _, err := rangeFs(spec{Kind: "local", Root: t.TempDir()}, rangeFsIdle); err != nil {
			t.Fatal(err)
		}
	}
	rangeFsMu.Lock()
	count := len(rangeFss)
	rangeFsMu.Unlock()
	if count > rangeFsEntries {
		t.Fatalf("kept %d opened locations, cap is %d", count, rangeFsEntries)
	}
}

func TestOpenFsForBoundedReadsStillOpens(t *testing.T) {
	dir, payload := rangeFixture(t, 1_000)
	f, _, err := openFsFor(context.Background(), spec{Kind: "local", Root: dir}, true)
	if err != nil {
		t.Fatal(err)
	}
	obj, err := f.NewObject(context.Background(), "photo one.jpg")
	if err != nil || obj.Size() != int64(len(payload)) {
		t.Fatalf("unexpected object: %v", err)
	}
}
