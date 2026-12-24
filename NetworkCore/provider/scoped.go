// SPDX-License-Identifier: GPL-3.0-only
// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
package main

import (
	"bufio"
	"context"
	"crypto/subtle"
	"encoding/base64"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"time"
)

func permitted(host string) bool {
	host = strings.ToLower(host)
	for _, base := range []string{"openai.com", "chatgpt.com"} {
		if host == base || strings.HasSuffix(host, "."+base) {
			return true
		}
	}
	return false
}

// There is no HTTP listener in global or local mode. In scoped mode URLSession
// authenticates to a per-launch loopback endpoint. TLS stays end-to-end.
func (r *router) listen(port int, secret string) error {
	if port < 49152 || port > 65535 || len(secret) != 36 {
		return invalid
	}
	listener, e := net.Listen("tcp4", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)))
	if e != nil {
		return e
	}
	r.listener = listener
	go func() {
		for {
			c, e := listener.Accept()
			if e != nil {
				return
			}
			ctx, ok := r.reserve()
			if !ok {
				c.Close()
				continue
			}
			go func() { defer r.release(); defer c.Close(); r.connect(ctx, c, secret) }()
		}
	}()
	return nil
}
func (r *router) connect(ctx context.Context, c net.Conn, secret string) {
	stop := context.AfterFunc(ctx, func() { c.Close() })
	defer stop()
	_ = c.SetDeadline(time.Now().Add(10 * time.Second))
	expected := "Basic " + base64.StdEncoding.EncodeToString([]byte("skydive:"+secret))
	reader := bufio.NewReader(io.LimitReader(c, 16<<10))
	for i := 0; i < 2; i++ {
		req, e := http.ReadRequest(reader)
		if e != nil {
			return
		}
		req.Body.Close()
		host, port, e := net.SplitHostPort(req.RequestURI)
		if req.Method != "CONNECT" || e != nil || !permitted(host) || port != "443" || req.ContentLength != 0 || len(req.TransferEncoding) > 0 {
			io.WriteString(c, "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
			return
		}
		if subtle.ConstantTimeCompare([]byte(req.Header.Get("Proxy-Authorization")), []byte(expected)) != 1 {
			fmt.Fprint(c, "HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"Skydive\"\r\nContent-Length: 0\r\n\r\n")
			continue
		}
		if reader.Buffered() > 0 {
			return
		}
		r.relay(ctx, c, netip.AddrPortFrom(netip.Addr{}, 443), host, func() error {
			_, err := io.WriteString(c, "HTTP/1.1 200 Connection Established\r\n\r\n")
			return err
		})
		return
	}
}
