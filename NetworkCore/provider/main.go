// SPDX-License-Identifier: GPL-3.0-only
// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
package main

// #include <stdint.h>
import "C"
import (
	"runtime/debug"
	"skydive.local/network/profiles"
	"sync"
	"sync/atomic"
	"unsafe"
)

type installed struct {
	r  *router
	id uint64
}

var active atomic.Pointer[installed]
var lifecycle sync.Mutex
var sequence uint64

func init() { debug.SetMemoryLimit(23 << 20); debug.SetGCPercent(45) }

//export SkyProxyStart
func SkyProxyStart(node unsafe.Pointer, size C.int, port C.int, secret *C.char, flags C.int, rules unsafe.Pointer, count C.int) C.uint64_t {
	lifecycle.Lock()
	defer lifecycle.Unlock()
	if active.Load() != nil || node == nil || size <= 0 || int(size) > profiles.MaxNode {
		return 0
	}
	proxy, e := makeProxy(C.GoBytes(node, size))
	if e != nil || proxy == nil {
		return 0
	}
	r := newRouter(via{proxy})
	r.flags = int(flags)
	if count != 0 {
		if port != 0 || rules == nil || count < 2 || int(count) > profiles.MaxRules {
			r.close()
			return 0
		}
		r.policy, e = compile(C.GoBytes(rules, count))
		if e != nil {
			r.close()
			return 0
		}
	}
	if port == 0 {
		e = r.startStack()
	} else {
		e = r.listen(int(port), C.GoString(secret))
	}
	if e != nil {
		r.close()
		return 0
	}
	sequence++
	active.Store(&installed{r, sequence})
	return C.uint64_t(sequence)
}

//export SkyProxyStop
func SkyProxyStop(id C.uint64_t) {
	lifecycle.Lock()
	defer lifecycle.Unlock()
	if cur := active.Load(); cur != nil && cur.id == uint64(id) {
		active.Store(nil)
		cur.r.close()
	}
}

//export SkyProxyInput
func SkyProxyInput(id C.uint64_t, data unsafe.Pointer, size C.int) {
	if cur := active.Load(); cur != nil && cur.id == uint64(id) && data != nil && size > 0 && size <= 65535 {
		cur.r.inject(C.GoBytes(data, size))
	}
}

//export SkyProxyRead
func SkyProxyRead(id C.uint64_t, data unsafe.Pointer, size C.int) C.int {
	cur := active.Load()
	if cur == nil || cur.id != uint64(id) || cur.r.device == nil || data == nil || size < 65535 {
		return -1
	}
	p := cur.r.device.ReadContext(cur.r.ctx)
	if p == nil {
		return -1
	}
	defer p.DecRef()
	view := p.ToView()
	defer view.Release()
	b := view.AsSlice()
	if len(b) > int(size) || len(b) < 20 {
		return 0
	}
	return C.int(copy(unsafe.Slice((*byte)(data), int(size)), b))
}

//export SkyProxyPathChanged
func SkyProxyPathChanged(id C.uint64_t) {
	if cur := active.Load(); cur != nil && cur.id == uint64(id) {
		cur.r.changePath()
	}
}
func main() {}
