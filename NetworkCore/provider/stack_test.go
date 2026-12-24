// SPDX-License-Identifier: GPL-3.0-only
// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/metacubex/gvisor/pkg/buffer"
	"github.com/metacubex/gvisor/pkg/tcpip"
	"github.com/metacubex/gvisor/pkg/tcpip/adapters/gonet"
	"github.com/metacubex/gvisor/pkg/tcpip/header"
	"github.com/metacubex/gvisor/pkg/tcpip/link/channel"
	"github.com/metacubex/gvisor/pkg/tcpip/network/ipv4"
	"github.com/metacubex/gvisor/pkg/tcpip/network/ipv6"
	"github.com/metacubex/gvisor/pkg/tcpip/stack"
	"github.com/metacubex/gvisor/pkg/tcpip/transport/tcp"
	"github.com/metacubex/gvisor/pkg/tcpip/transport/udp"
	"skydive.local/network/profiles"
)

type fixture struct{ port string }

func (f fixture) close() {}
func (f fixture) stream(ctx context.Context, addr netip.AddrPort, host string) (net.Conn, error) {
	return (&net.Dialer{}).DialContext(ctx, "tcp", f.port)
}

type localUDP struct {
	net.PacketConn
	to     net.Addr
	target net.Addr
}

func (p localUDP) WriteTo(b []byte, _ net.Addr) (int, error) { return p.PacketConn.WriteTo(b, p.to) }
func (p localUDP) ReadFrom(b []byte) (int, net.Addr, error) {
	n, _, e := p.PacketConn.ReadFrom(b)
	return n, p.target, e
}
func (f fixture) packet(ctx context.Context, addr netip.AddrPort) (net.PacketConn, error) {
	pc, e := net.ListenPacket("udp4", "127.0.0.1:0")
	if e != nil {
		return nil, e
	}
	udpEcho, e := net.ResolveUDPAddr("udp4", f.port)
	if e != nil {
		return nil, e
	}
	return localUDP{pc, udpEcho, net.UDPAddrFromAddrPort(addr)}, nil
}
func localServer(t *testing.T) *router {
	ln, e := net.Listen("tcp4", "127.0.0.1:0")
	if e != nil {
		t.Fatal(e)
	}
	t.Cleanup(func() { ln.Close() })
	pc, e := net.ListenPacket("udp4", ln.Addr().String())
	if e != nil {
		t.Fatal(e)
	}
	t.Cleanup(func() { pc.Close() })
	go func() {
		for {
			conn, e := ln.Accept()
			if e != nil {
				return
			}
			go func() { defer conn.Close(); io.Copy(conn, conn) }()
		}
	}()
	go func() {
		b := make([]byte, 2048)
		for {
			n, a, e := pc.ReadFrom(b)
			if e != nil {
				return
			}
			pc.WriteTo(b[:n], a)
		}
	}()
	r := newRouter(fixture{ln.Addr().String()})
	t.Cleanup(r.close)
	return r
}

func TestIPv4AndIPv6(t *testing.T) {
	r := localServer(t)
	if e := r.startStack(); e != nil {
		t.Fatal(e)
	}
	client := stack.New(stack.Options{NetworkProtocols: []stack.NetworkProtocolFactory{ipv4.NewProtocol, ipv6.NewProtocol}, TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol}})
	d := channel.New(64, 1400, "")
	if e := client.CreateNIC(1, d); e != nil {
		t.Fatal(e)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer func() { cancel(); client.Close(); client.Wait(); d.Close() }()
	client.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, NIC: 1}, {Destination: header.IPv6EmptySubnet, NIC: 1}})
	for _, a := range []netip.Addr{v4, v6} {
		proto := ipv4.ProtocolNumber
		if a.Is6() {
			proto = ipv6.ProtocolNumber
		}
		if e := client.AddProtocolAddress(1, tcpip.ProtocolAddress{Protocol: proto, AddressWithPrefix: tcpip.AddrFromSlice(a.AsSlice()).WithPrefix()}, stack.AddressProperties{}); e != nil {
			t.Fatal(e)
		}
	}
	go func() {
		for {
			p := d.ReadContext(ctx)
			if p == nil {
				return
			}
			v := p.ToView()
			r.inject(bytes.Clone(v.AsSlice()))
			v.Release()
			p.DecRef()
		}
	}()
	go func() {
		for {
			p := r.device.ReadContext(ctx)
			if p == nil {
				return
			}
			// The device receives raw wire bytes, not the previous stack's parsed headers.
			v := p.ToView()
			fresh := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(bytes.Clone(v.AsSlice()))})
			v.Release()
			d.InjectInbound(p.NetworkProtocolNumber, fresh)
			fresh.DecRef()
			p.DecRef()
		}
	}()
	for _, a := range []netip.Addr{netip.MustParseAddr("203.0.113.4"), netip.MustParseAddr("2001:db8::4")} {
		proto := ipv4.ProtocolNumber
		if a.Is6() {
			proto = ipv6.ProtocolNumber
		}
		for _, port := range []uint16{443, 3478, 53} {
			remote := tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFromSlice(a.AsSlice()), Port: port}
			var c net.Conn
			var e error
			if port == 443 {
				c, e = gonet.DialTCPWithBind(ctx, client, tcpip.FullAddress{}, remote, proto)
			} else {
				c, e = gonet.DialUDP(client, nil, &remote, proto)
			}
			if e != nil {
				t.Fatal(e)
			}
			data := []byte("skydive test payload")
			c.SetDeadline(time.Now().Add(3 * time.Second))
			if _, e = c.Write(data); e != nil {
				t.Fatal(e)
			}
			b := make([]byte, len(data))
			_, e = io.ReadFull(c, b)
			c.Close()
			if e != nil || !bytes.Equal(data, b) {
				t.Fatalf("%s:%d %v", a, port, e)
			}
			t.Log("virtual IP packet to real loopback echo and back", a, port)
		}
		r.changePath()
	}
	for _, target := range []string{"10.7.0.1", "10.7.1.1", "192.168.1.2", "224.0.0.251"} {
		pkt := make([]byte, 28)
		pkt[0] = 0x45
		pkt[9] = 17
		binary.BigEndian.PutUint16(pkt[2:4], 28)
		copy(pkt[12:16], v4.AsSlice())
		copy(pkt[16:], netip.MustParseAddr(target).AsSlice())
		if r.inject(pkt) {
			t.Fail()
		}
	}
}
func TestScopedCONNECT(t *testing.T) {
	const secret = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
	r := localServer(t)
	for _, item := range []struct{ host, auth, want string }{{"chatgpt.com", "wrong", "407"}, {"chatgpt.com.evil.test", secret, "403"}, {"other.example", secret, "403"}, {"auth.openai.com", secret, "200"}, {"chatgpt.com", secret, "200"}} {
		a, b := net.Pipe()
		go func() { defer b.Close(); r.connect(r.ctx, b, secret) }()
		a.SetDeadline(time.Now().Add(time.Second * 3))
		fmt.Fprintf(a, "CONNECT %s:443 HTTP/1.1\r\nHost: %s\r\nProxy-Authorization: Basic %s\r\n\r\n", item.host, item.host, base64.StdEncoding.EncodeToString([]byte("skydive:"+item.auth)))
		read := bufio.NewReader(a)
		line, err := read.ReadString('\n')
		if err != nil || !strings.Contains(line, item.want) {
			t.Fatalf("%v %q", err, line)
		}
		if item.want == "200" {
			read.ReadString('\n')
			a.Write([]byte("ok"))
			v := make([]byte, 2)
			if _, e := io.ReadFull(read, v); e != nil || string(v) != "ok" {
				t.Fatal("opaque tunnel")
			}
			r.changePath()
			if _, e := read.ReadByte(); e == nil {
				t.Fatal("stale tunnel survived path switch")
			}
		}
		a.Close()
	}
}

func TestNodeAdapters(t *testing.T) {
	id := "aa84d50f-309b-4d3a-bec0-9ad3f7dc18d2"
	for _, kind := range []string{"ss", "trojan", "vmess", "vless", "hysteria2", "tuic", "http", "socks5"} {
		cipher := "auto"
		if kind == "ss" {
			cipher = "aes-256-gcm"
		}
		m := profiles.Map{"type": kind, "server": "203.0.113.6", "port": 443, "password": "test", "uuid": id, "tls": true, "cipher": cipher, "udp": true}
		proxy, e := adapter(profiles.Clean(m))
		if e != nil || proxy == nil {
			t.Errorf("%s failed: %v", kind, e)
			continue
		}
		proxy.Close()
		t.Log("created", kind)
	}
}

func TestNoScopeLeak(t *testing.T) {
	r := localServer(t)
	if r.inject(make([]byte, 256)) {
		t.Fatal("scoped mode accepted packet")
	}
	if !permitted("api.openai.com") || permitted("notopenai.com") || permitted("chatgpt.com.invalid") {
		t.Fatal("hostname allowlist")
	}
}
func TestPolicyMatrix(t *testing.T) {
	r := localServer(t)
	for flags := 0; flags < 8; flags++ {
		r.flags = flags
		for _, s := range []string{"10.7.0.1", "10.7.1.1", "fd77:7::1", "127.0.0.1", "::1", "::ffff:10.7.0.1", "169.254.169.254", "224.0.0.251"} {
			if r.allowed(netip.MustParseAddr(s)) {
				t.Fatalf("reserved peer %v", flags)
			}
		}
		if r.allowed(netip.MustParseAddr("192.168.71.201")) != (flags&1 != 0) {
			t.Error("wrong LAN policy")
		}
		if r.allowed(netip.MustParseAddr("2001:db8::4")) != (flags&4 != 0) {
			t.Error("wrong IPv6 policy")
		}
		if !r.allowed(netip.MustParseAddr("203.0.113.4")) {
			t.Error("public IPv4")
		}
	}
}
