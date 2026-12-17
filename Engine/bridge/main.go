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

//export WharfFree
func WharfFree(value *C.char) {
	C.free(unsafe.Pointer(value))
}

func main() {}
