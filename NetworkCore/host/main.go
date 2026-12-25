// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
package main

// #include <stdlib.h>
import "C"
import (
	"skydive.local/network/nodecheck"
	"skydive.local/network/profiles"
	"unsafe"
)

//export SkyProfiles
func SkyProfiles(bytes unsafe.Pointer, count C.int) *C.char {
	if bytes == nil || count <= 0 || int(count) > profiles.MaxBody {
		return nil
	}
	return C.CString(string(profiles.ImportJSON(C.GoBytes(bytes, count))))
}

//export SkyCheckBegin
func SkyCheckBegin(id C.ulonglong) C.int {
	if nodecheck.Begin(uint64(id)) {
		return 1
	}
	return 0
}

//export SkyCheckCancel
func SkyCheckCancel(id C.ulonglong) { nodecheck.Cancel(uint64(id)) }

//export SkyCheckRun
func SkyCheckRun(id C.ulonglong, bytes unsafe.Pointer, count C.int) *C.char {
	if bytes == nil || count <= 0 || int(count) > 1<<20 {
		nodecheck.Cancel(uint64(id))
		return nil
	}
	data := nodecheck.Run(uint64(id), C.GoBytes(bytes, count))
	if len(data) == 0 {
		return nil
	}
	return C.CString(string(data))
}
func main() {}
