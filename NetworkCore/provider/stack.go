// SPDX-License-Identifier: GPL-3.0-only
// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
package main

import (
	"context"
	"encoding/binary"
	"io"
	"net"
	"net/netip"
	"sync"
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
	"github.com/metacubex/gvisor/pkg/waiter"
	"github.com/metacubex/mihomo/component/sniffer"
	"skydive.local/network/profiles"
)

type router struct {
	policy   *policy
	flags    int
	own      map[netip.Addr]bool
	ctx      context.Context
	cancel   context.CancelFunc
	lock     sync.Mutex
	flows    context.Context
	reset    context.CancelFunc
	slots    chan struct{}
	server   upstream
	ip       *stack.Stack
	device   *channel.Endpoint
	listener net.Listener
}

func newRouter(u upstream) *router {
	ctx, cancel := context.WithCancel(context.Background())
	r := &router{ctx: ctx, cancel: cancel, server: u, slots: make(chan struct{}, 128)}
	r.flags = 6
	r.updateOwn()
	r.flows, r.reset = context.WithCancel(ctx)
	return r
}
func (r *router) updateOwn() {
	own := map[netip.Addr]bool{v4: true, v6: true, netip.MustParseAddr("10.7.0.1"): true}
	if addrs, err := net.InterfaceAddrs(); err == nil {
		for _, a := range addrs {
			if p, e := netip.ParsePrefix(a.String()); e == nil {
				own[p.Addr().Unmap()] = true
			}
		}
	}
	r.own = own
}
func (r *router) changePath() {
	r.lock.Lock()
	defer r.lock.Unlock()
	r.reset()
	r.updateOwn()
	if r.policy != nil {
		r.policy.lock.Lock()
		clear(r.policy.observed)
		r.policy.lock.Unlock()
	}
	r.flows, r.reset = context.WithCancel(r.ctx)
}
func (r *router) close() {
	r.cancel()
	if r.listener != nil {
		r.listener.Close()
	}
	if r.ip != nil {
		r.ip.Close()
		r.ip.Wait()
		r.device.Close()
	}
	r.server.close()
}
func (r *router) reserve() (context.Context, bool) {
	r.lock.Lock()
	defer r.lock.Unlock()
	if r.ctx.Err() != nil {
		return nil, false
	}
	select {
	case r.slots <- struct{}{}:
		return r.flows, true
	default:
		return nil, false
	}
}
func (r *router) release() { <-r.slots }
func (r *router) allowed(a netip.Addr) bool {
	r.lock.Lock()
	defer r.lock.Unlock()
	if !a.IsValid() || a.Is4In6() || (a.Is6() && r.flags&4 == 0) || r.own[a.Unmap()] {
		return false
	}
	return profiles.Public(a) || (a.IsPrivate() && r.flags&1 != 0)
}
func (r *router) destination(id stack.TransportEndpointID) (netip.AddrPort, bool) {
	a, ok := netip.AddrFromSlice(id.LocalAddress.AsSlice())
	if !ok || !r.allowed(a) || id.LocalPort == 0 {
		return netip.AddrPort{}, false
	}
	return netip.AddrPortFrom(a.Unmap(), id.LocalPort), true
}

func (r *router) startStack() error {
	d := channel.New(192, 1400, "")
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, ipv6.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	})
	r.ip = s
	r.device = d
	if s.CreateNIC(1, d) != nil || s.SetPromiscuousMode(1, true) != nil || s.SetSpoofing(1, true) != nil {
		return invalid
	}
	s.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, NIC: 1}, {Destination: header.IPv6EmptySubnet, NIC: 1}})
	rx := tcpip.TCPReceiveBufferSizeRangeOption{Min: 4096, Default: 32768, Max: 128 << 10}
	tx := tcpip.TCPSendBufferSizeRangeOption{Min: 4096, Default: 32768, Max: 128 << 10}
	if s.SetTransportProtocolOption(tcp.ProtocolNumber, &rx) != nil || s.SetTransportProtocolOption(tcp.ProtocolNumber, &tx) != nil {
		return invalid
	}
	tf := tcp.NewForwarder(s, 32768, 128, func(req *tcp.ForwarderRequest) {
		dst, ok := r.destination(req.ID())
		if !ok {
			req.Complete(true)
			return
		}
		ctx, ok := r.reserve()
		if !ok {
			req.Complete(true)
			return
		}
		go func() {
			defer r.release()
			var w waiter.Queue
			ep, err := req.CreateEndpoint(&w)
			req.Complete(err != nil)
			if err != nil {
				return
			}
			client := gonet.NewTCPConn(&w, ep)
			defer client.Close()
			r.relay(ctx, client, dst, "", nil)
		}()
	})
	s.SetTransportProtocolHandler(tcp.ProtocolNumber, tf.HandlePacket)
	uf := udp.NewForwarder(s, func(req *udp.ForwarderRequest) bool {
		dst, ok := r.destination(req.ID())
		if !ok {
			return false
		}
		ctx, ok := r.reserve()
		if !ok {
			return false
		}
		var w waiter.Queue
		ep, err := req.CreateEndpoint(&w)
		if err != nil {
			r.release()
			return false
		}
		client := gonet.NewUDPConn(&w, ep)
		go func() {
			defer r.release()
			defer client.Close()
			stop := context.AfterFunc(ctx, func() { client.Close() })
			defer stop()
			if dst.Port() == 53 {
				r.dns(ctx, client, dst)
				return
			}
			if r.flags&2 != 0 {
				r.datagrams(ctx, client, dst)
			}
		}()
		return true
	})
	s.SetTransportProtocolHandler(udp.ProtocolNumber, uf.HandlePacket)
	return nil
}

var v4 = netip.MustParseAddr("10.7.1.1")
var v6 = netip.MustParseAddr("fd77:7::1")

// NEPacketTunnelFlow owns the interface. This engine never opens a TUN device.
// Reject the local peer again before entering the Internet stack.
func (r *router) inject(data []byte) bool {
	if r.device == nil || r.ctx.Err() != nil || len(data) < 20 || len(data) > 65535 {
		return false
	}
	var proto tcpip.NetworkProtocolNumber
	var src, dst netip.Addr
	switch data[0] >> 4 {
	case 4:
		if int(binary.BigEndian.Uint16(data[2:4])) != len(data) {
			return false
		}
		src, _ = netip.AddrFromSlice(data[12:16])
		dst, _ = netip.AddrFromSlice(data[16:20])
		if src != v4 {
			return false
		}
		proto = ipv4.ProtocolNumber
	case 6:
		if len(data) < 40 || int(binary.BigEndian.Uint16(data[4:6]))+40 != len(data) {
			return false
		}
		src, _ = netip.AddrFromSlice(data[8:24])
		dst, _ = netip.AddrFromSlice(data[24:40])
		if src != v6 {
			return false
		}
		proto = ipv6.ProtocolNumber
	default:
		return false
	}
	if !r.allowed(dst) {
		return false
	}
	packet := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(data)})
	defer packet.DecRef()
	r.device.InjectInbound(proto, packet)
	return true
}

func (r *router) relay(ctx context.Context, local net.Conn, dst netip.AddrPort, host string, connected func() error) {
	var initial []byte
	mode := proxy
	if r.policy != nil && connected == nil && !dst.Addr().IsPrivate() && dst.Port() != 53 {
		name := r.policy.host(dst.Addr())
		if dst.Port() == 443 {
			_ = local.SetReadDeadline(time.Now().Add(550 * time.Millisecond))
			first := make([]byte, 16389)
			n, e := io.ReadFull(local, first[:5])
			if e == nil && first[0] == 22 {
				size := int(binary.BigEndian.Uint16(first[3:5]))
				if size <= 16384 {
					m, _ := io.ReadFull(local, first[5:5+size])
					n += m
				}
			}
			initial = first[:n]
			_ = local.SetReadDeadline(time.Time{})
			if s, e := sniffer.SniffTLS(initial); e == nil && s != nil && *s != "" && !chatDomain(name) {
				name = *s
			}
		}
		mode = r.policy.choose(name, dst, "tcp")
	}
	if mode == reject {
		return
	}
	timeout, cancel := context.WithTimeout(ctx, 12*time.Second)
	var remote net.Conn
	var err error
	if mode == direct {
		remote, err = (&net.Dialer{}).DialContext(timeout, "tcp", dst.String())
	} else {
		remote, err = r.server.stream(timeout, dst, host)
	}
	cancel()
	if err != nil {
		return
	}
	defer remote.Close()
	if len(initial) > 0 {
		_ = remote.SetWriteDeadline(time.Now().Add(10 * time.Second))
		if n, e := remote.Write(initial); e != nil || n != len(initial) {
			return
		}
	}
	if connected != nil && connected() != nil {
		return
	}
	done := make(chan struct{}, 2)
	pipe := func(to, from net.Conn) {
		defer func() { done <- struct{}{} }()
		buf := make([]byte, 16<<10)
		for {
			_ = from.SetReadDeadline(time.Now().Add(5 * time.Minute))
			n, err := from.Read(buf)
			if n > 0 {
				_ = to.SetWriteDeadline(time.Now().Add(30 * time.Second))
				if written, e := to.Write(buf[:n]); e != nil || written != n {
					return
				}
			}
			if err != nil {
				return
			}
		}
	}
	go pipe(remote, local)
	go pipe(local, remote)
	select {
	case <-ctx.Done():
	case <-done:
	}
	local.Close()
	remote.Close()
}

func (r *router) datagrams(ctx context.Context, local net.Conn, dst netip.AddrPort) {
	timeout, cancel := context.WithTimeout(ctx, 12*time.Second)
	var remote net.PacketConn
	var err error
	mode := proxy
	if r.policy != nil && !dst.Addr().IsPrivate() {
		mode = r.policy.choose(r.policy.host(dst.Addr()), dst, "udp")
	}
	switch mode {
	case direct:
		network, addr := "udp4", "0.0.0.0:0"
		if dst.Addr().Is6() {
			network, addr = "udp6", "[::]:0"
		}
		remote, err = (&net.ListenConfig{}).ListenPacket(timeout, network, addr)
	case reject:
		cancel()
		return
	default:
		remote, err = r.server.packet(timeout, dst)
	}
	cancel()
	if err != nil {
		return
	}
	defer remote.Close()
	addr := net.UDPAddrFromAddrPort(dst)
	go func() {
		defer local.Close()
		b := make([]byte, 65535)
		for {
			_ = remote.SetReadDeadline(time.Now().Add(100 * time.Second))
			n, from, e := remote.ReadFrom(b)
			if e != nil {
				return
			}
			if from == nil || from.String() != addr.String() {
				continue
			}
			if _, e = local.Write(b[:n]); e != nil {
				return
			}
		}
	}()
	b := make([]byte, 65535)
	for {
		_ = local.SetReadDeadline(time.Now().Add(100 * time.Second))
		n, e := local.Read(b)
		if e != nil {
			return
		}
		if _, e = remote.WriteTo(b[:n], addr); e != nil {
			return
		}
	}
}

// DNS inside the tunnel uses the selected outbound even for TCP-only nodes.
// The resolver never gets the user's subscription or local pairing data.
func (r *router) dns(ctx context.Context, local net.Conn, dst netip.AddrPort) {
	b := make([]byte, 4098)
	for {
		_ = local.SetDeadline(time.Now().Add(12 * time.Second))
		n, e := local.Read(b[2:])
		if e != nil || n < 12 || n >= 4096 {
			return
		}
		if !r.resolve(ctx, local, dst, b[:n+2]) {
			return
		}
	}
}
func (r *router) resolve(ctx context.Context, local net.Conn, dst netip.AddrPort, query []byte) bool {
	timeout, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	c, err := r.server.stream(timeout, dst, "")
	if err != nil {
		return false
	}
	defer c.Close()
	stop := context.AfterFunc(timeout, func() { c.Close() })
	defer stop()
	binary.BigEndian.PutUint16(query[:2], uint16(len(query)-2))
	if _, err = c.Write(query); err != nil {
		return false
	}
	var prefix [2]byte
	if _, err = io.ReadFull(c, prefix[:]); err != nil {
		return false
	}
	size := int(binary.BigEndian.Uint16(prefix[:]))
	if size < 12 || size > 4096 {
		return false
	}
	reply := make([]byte, size)
	if _, err = io.ReadFull(c, reply); err != nil || reply[0] != query[2] || reply[1] != query[3] {
		return false
	}
	r.policy.observe(query[2:], reply)
	_, err = local.Write(reply)
	return err == nil
}
