// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
package main

// #include <stdlib.h>
import "C"
import (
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
func main() {}
