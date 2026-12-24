// SPDX-License-Identifier: GPL-3.0-only
//go:build linux

// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
// Offline fixture. A loopback server substitutes for the public node after
// subscription validation. It echoes bytes and never dials a destination.
package main

import (
	"context"
	"encoding/json"
	"encoding/pem"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"skydive.local/network/profiles"
	"testing"
	"time"
)

func TestRealHTTPAdapter(t *testing.T) {
	hit := make(chan string, 1)
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "CONNECT" {
			http.Error(w, "denied", 403)
			return
		}
		hit <- r.Host
		c, _, err := w.(http.Hijacker).Hijack()
		if err != nil {
			return
		}
		defer c.Close()
		io.WriteString(c, "HTTP/1.1 200 Connection Established\r\n\r\n")
		io.Copy(c, c)
	}))
	defer srv.Close()
	roots := filepath.Join(t.TempDir(), "fixture.pem")
	if err := os.WriteFile(roots, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srv.Certificate().Raw}), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("SSL_CERT_FILE", roots)
	source := profiles.Parse([]byte("proxies:\n - {name: LocalTest, type: http, server: example.org, port: 443, tls: true}\nrules:\n - MATCH,REJECT\n"))
	if len(source.Nodes) != 1 {
		t.Fatal("parse")
	}
	var node profiles.Map
	if err := json.Unmarshal(source.Nodes[0].Payload, &node); err != nil {
		t.Fatal(err)
	}
	node = profiles.Clean(node)
	node["server"] = "127.0.0.1"
	node["port"] = srv.Listener.Addr().(*net.TCPAddr).Port
	u, err := adapter(node)
	if err != nil {
		t.Fatal(err)
	}
	r := newRouter(via{u})
	defer r.close()
	r.policy, err = compile(source.Rules)
	if err != nil {
		t.Fatal(err)
	}
	dest := netip.MustParseAddrPort("203.0.113.8:443")
	r.policy.observed[dest.Addr()] = observation{"chatgpt.com", time.Now().Add(time.Minute)}
	a, b := net.Pipe()
	defer a.Close()
	go func() { defer b.Close(); r.relay(context.Background(), b, dest, "", nil) }()
	a.SetDeadline(time.Now().Add(6 * time.Second))
	io.WriteString(a, "hello")
	v := make([]byte, 5)
	if _, err = io.ReadFull(a, v); err != nil || string(v) != "hello" {
		t.Fatalf("echo failed %v", err)
	}
	select {
	case s := <-hit:
		if s != dest.String() {
			t.Fatal("wrong CONNECT")
		}
	default:
		t.Fatal("node did not receive stream")
	}
	t.Log("ChatGPT rule overrides MATCH REJECT and preserves the first bytes via a TLS-verifying HTTP CONNECT adapter")
	node["sni"] = "not-the-server.invalid"
	bad, err := adapter(node)
	if err != nil {
		t.Fatal(err)
	}
	defer bad.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	if conn, err := (via{bad}).stream(ctx, dest, ""); err == nil {
		conn.Close()
		t.Fatal("bad TLS accepted")
	}
	t.Log("TLS certificate name mismatch refused")
}
