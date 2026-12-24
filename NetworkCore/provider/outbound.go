// SPDX-License-Identifier: GPL-3.0-only
// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
package main

import (
	"context"
	"encoding/json"
	"errors"
	O "github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/common/structure"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/log"
	"net"
	"net/netip"
	"skydive.local/network/profiles"
	"time"
)

var invalid = errors.New("node unavailable")

// No executor, configuration loader, external controller, rules or mixed listener.
// Resolve the one server before installing the tunnel's DNS settings. Retain its
// original name for TLS and reject private and local peer addresses after lookup.
func makeProxy(raw []byte) (result C.ProxyAdapter, err error) {
	defer func() {
		if recover() != nil {
			result = nil
			err = invalid
		}
	}()
	if len(raw) > profiles.MaxNode {
		return nil, invalid
	}
	var input profiles.Map
	if json.Unmarshal(raw, &input) != nil {
		return nil, invalid
	}
	m := profiles.Clean(input)
	if m == nil {
		return nil, invalid
	}
	server := m["server"].(string)
	kind := m["type"].(string)
	ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
	defer cancel()
	ips, e := net.DefaultResolver.LookupNetIP(ctx, "ip", server)
	if e != nil || len(ips) == 0 {
		return nil, invalid
	}
	for _, ip := range ips {
		if !profiles.Public(ip) {
			return nil, invalid
		}
	}
	addr := ips[0].Unmap().String()
	m["server"] = addr
	if kind == "vmess" || kind == "vless" {
		if m["servername"] == nil {
			m["servername"] = server
		}
	} else if m["sni"] == nil {
		m["sni"] = server
	}
	if ws, ok := m["ws-opts"].(profiles.Map); ok && ws["headers"] == nil {
		ws["headers"] = profiles.Map{"Host": server}
	}
	// SOCKS-over-TLS uses the server name itself for certificate verification.
	if kind == "socks5" {
		m["server"] = server
	}
	return adapter(m)
}

func adapter(m profiles.Map) (C.ProxyAdapter, error) {
	decoder := structure.NewDecoder(structure.Option{TagName: "proxy", WeaklyTypedInput: true, KeyReplacer: structure.DefaultKeyReplacer})
	decode := func(v any) bool { return decoder.Decode(m, v) == nil }
	switch m["type"] {
	case "ss":
		var o O.ShadowSocksOption
		if decode(&o) {
			return O.NewShadowSocks(o)
		}
	case "vmess":
		var o O.VmessOption
		if decode(&o) {
			return O.NewVmess(o)
		}
	case "vless":
		var o O.VlessOption
		if decode(&o) {
			return O.NewVless(o)
		}
	case "trojan":
		var o O.TrojanOption
		if decode(&o) {
			return O.NewTrojan(o)
		}
	case "hysteria2":
		var o O.Hysteria2Option
		if decode(&o) {
			return O.NewHysteria2(o)
		}
	case "tuic":
		var o O.TuicOption
		if decode(&o) {
			return O.NewTuic(o)
		}
	case "http":
		var o O.HttpOption
		if decode(&o) {
			return O.NewHttp(o)
		}
	case "socks5":
		var o O.Socks5Option
		if decode(&o) {
			return O.NewSocks5(o)
		}
	}
	return nil, invalid
}

type upstream interface {
	stream(context.Context, netip.AddrPort, string) (net.Conn, error)
	packet(context.Context, netip.AddrPort) (net.PacketConn, error)
	close()
}
type via struct{ proxy C.ProxyAdapter }

func (u via) close() { _ = u.proxy.Close() }
func (u via) stream(ctx context.Context, dst netip.AddrPort, host string) (net.Conn, error) {
	return u.proxy.DialContext(ctx, &C.Metadata{NetWork: C.TCP, DstIP: dst.Addr(), DstPort: dst.Port(), Host: host})
}
func (u via) packet(ctx context.Context, dst netip.AddrPort) (net.PacketConn, error) {
	if !u.proxy.SupportUDP() {
		return nil, invalid
	}
	return u.proxy.ListenPacketContext(ctx, &C.Metadata{NetWork: C.UDP, DstIP: dst.Addr(), DstPort: dst.Port()})
}

func init() { log.SetLevel(log.SILENT) }
