package main

/*
#include <stdlib.h>
#include <stdint.h>
typedef int32_t (*WharfCachePermit)(uint64_t);
static inline int32_t wharf_cache_allowed(WharfCachePermit permit, uint64_t job) {
    return permit(job);
}
*/
import "C"
import (
	"unsafe"

	"github.com/rclone/rclone/wharfbridge/engine"
)

//export WharfCall
func WharfCall(request *C.char) *C.char {
	return C.CString(engine.Call(C.GoString(request)))
}

//export WharfCacheStart
func WharfCacheStart(request *C.char, job C.uint64_t, permit C.WharfCachePermit) *C.char {
	if permit == nil {
		return C.CString(`{"ok":false,"code":"denied"}`)
	}
	return C.CString(engine.CallCacheStart(C.GoString(request), func() bool {
		return C.wharf_cache_allowed(permit, job) != 0
	}))
}

//export WharfMusicCaptureBegin
func WharfMusicCaptureBegin(id *C.char, descriptor C.int32_t, size C.int64_t) C.int32_t {
	if engine.MusicCaptureBegin(C.GoString(id), int(descriptor), int64(size)) {
		return 1
	}
	return 0
}

//export WharfMusicCapturePoll
func WharfMusicCapturePoll(id *C.char) *C.char {
	return C.CString(engine.MusicCapturePoll(C.GoString(id)))
}

//export WharfMusicCaptureCommit
func WharfMusicCaptureCommit(id *C.char) C.int32_t {
	if engine.MusicCaptureCommit(C.GoString(id)) {
		return 1
	}
	return 0
}

//export WharfMusicCaptureEnd
func WharfMusicCaptureEnd(id *C.char) {
	engine.MusicCaptureEnd(C.GoString(id))
}

//export WharfMusicVersion
func WharfMusicVersion(id *C.char) *C.char {
	return C.CString(engine.MusicVersion(C.GoString(id)))
}

//export WharfMusicRefillClaim
func WharfMusicRefillClaim(id *C.char, authorization *C.char) *C.char {
	return C.CString(engine.MusicRefillClaim(C.GoString(id), C.GoString(authorization)))
}

//export WharfMusicRefillValid
func WharfMusicRefillValid(id *C.char) C.int32_t {
	if engine.MusicRefillValid(C.GoString(id)) {
		return 1
	}
	return 0
}

//export WharfMusicRefillHeaders
func WharfMusicRefillHeaders(id *C.char, bytes unsafe.Pointer, count C.int32_t) C.int32_t {
	var head []byte
	if bytes != nil && count > 0 && count <= engine.MusicRefillHeaderLimit {
		head = C.GoBytes(bytes, C.int(count))
	}
	if engine.MusicRefillHeaders(C.GoString(id), head) {
		return 1
	}
	return 0
}

//export WharfMusicRefillChunk
func WharfMusicRefillChunk(id *C.char, bytes unsafe.Pointer, count C.int32_t) C.int32_t {
	var chunk []byte
	if bytes != nil && count > 0 && count <= engine.MusicRefillChunkLimit {
		// Borrow only for the synchronous overlap check; never retain or copy.
		chunk = unsafe.Slice((*byte)(bytes), int(count))
	}
	if engine.MusicRefillChunk(C.GoString(id), chunk) {
		return 1
	}
	return 0
}

//export WharfMusicRefillCommit
func WharfMusicRefillCommit(id *C.char) C.int32_t {
	if engine.MusicRefillCommit(C.GoString(id)) {
		return 1
	}
	return 0
}

//export WharfFree
func WharfFree(value *C.char) {
	C.free(unsafe.Pointer(value))
}

func main() {}
