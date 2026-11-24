package main

/*
#include <stdlib.h>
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

//export WharfFree
func WharfFree(value *C.char) {
	C.free(unsafe.Pointer(value))
}

func main() {}
