// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
package main

// #include <stdlib.h>
import "C"
import (
	"encoding/json"
	"skydive.local/network/profiles"
	"unsafe"
)

//export SkyProfiles
func SkyProfiles(bytes unsafe.Pointer, count C.int) *C.char {
	if bytes == nil || count <= 0 || int(count) > profiles.MaxBody {
		return nil
	}
	result := profiles.Parse(C.GoBytes(bytes, count))
	if len(result.Nodes) == 0 {
		return nil
	}
	b, e := json.Marshal(result)
	if e != nil || len(b) > 10<<20 {
		return nil
	}
	return C.CString(string(b))
}
func main() {}
