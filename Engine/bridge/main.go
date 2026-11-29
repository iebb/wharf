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

//export WharfFree
func WharfFree(value *C.char) {
	C.free(unsafe.Pointer(value))
}

func main() {}
