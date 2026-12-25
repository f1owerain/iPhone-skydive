// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
// A bounded certificate check for a user-selected subscription. No application
// bytes, passwords, or service requests are written to these connections.
package nodecheck

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"net"
	"net/netip"
	"strconv"
	"sync"
	"time"

	"skydive.local/network/profiles"
)

const MaxChecks = 48

type endpoint struct {
	host, name, port string
}

type Report struct {
	Winner  int      `json:"winner"` // index into the input, or -1
	Results []string `json:"results"`
}

func target(payload []byte) (endpoint, bool) {
	var raw profiles.Map
	if len(payload) > profiles.MaxNode || json.Unmarshal(payload, &raw) != nil {
		return endpoint{}, false
	}
	m := profiles.Clean(raw)
	if m == nil || m["type"] != "trojan" {
		return endpoint{}, false
	}
	host := m["server"].(string)
	name, _ := m["sni"].(string)
	if name == "" {
		name = host
	}
	return endpoint{host, name, strconv.Itoa(m["port"].(int))}, true
}

// Match the tunnel's public-only lookup and first-address selection. Pin the
// result of this lookup for this one connection, with the original TLS name.
func address(ips []netip.Addr, port string) string {
	for _, ip := range ips {
		if ip.Zone() != "" || !profiles.Public(ip) {
			return ""
		}
	}
	if len(ips) == 0 {
		return ""
	}
	return net.JoinHostPort(ips[0].Unmap().String(), port)
}

func Classify(err error) string {
	var wrong x509.HostnameError
	var authority x509.UnknownAuthorityError
	var invalid x509.CertificateInvalidError
	var verification *tls.CertificateVerificationError
	var timeout net.Error
	switch {
	case err == nil:
		return "ok"
	case errors.Is(err, context.Canceled):
		return "cancelled"
	case errors.As(err, &wrong):
		return "name"
	case errors.As(err, &authority):
		return "trust"
	case errors.As(err, &invalid) && invalid.Reason == x509.Expired:
		return "date"
	case errors.As(err, &verification), errors.As(err, &invalid):
		return "certificate"
	case errors.As(err, &timeout) && timeout.Timeout():
		return "timeout"
	}
	return "handshake"
}

func verify(ctx context.Context, conn net.Conn, name string, roots *x509.CertPool) string {
	defer conn.Close()
	client := tls.Client(conn, &tls.Config{ServerName: name, RootCAs: roots, MinVersion: tls.VersionTLS12})
	return Classify(client.HandshakeContext(ctx))
}

func probe(ctx context.Context, ep endpoint) string {
	ctx, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()
	ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip", ep.host)
	if err != nil || len(ips) == 0 {
		if ctx.Err() != nil {
			return Classify(ctx.Err())
		}
		return "dns"
	}
	addr := address(ips, ep.port)
	if addr == "" {
		return "address"
	}
	conn, err := new(net.Dialer).DialContext(ctx, "tcp", addr)
	if err != nil {
		if s := Classify(err); s == "timeout" || s == "cancelled" {
			return s
		}
		return "connection"
	}
	return verify(ctx, conn, ep.name, nil)
}

func check(parent context.Context, payloads [][]byte, test func(context.Context, endpoint) string) Report {
	r := Report{Winner: -1, Results: []string{}}
	if len(payloads) == 0 || len(payloads) > MaxChecks {
		return r
	}
	ctx, stop := context.WithTimeout(parent, 16*time.Second)
	defer stop()
	r.Results = make([]string, len(payloads))
	unique := map[endpoint][]int{}
	var pending []endpoint
	for i, raw := range payloads {
		ep, ok := target(raw)
		if !ok {
			r.Results[i] = "invalid"
			continue
		}
		if len(unique[ep]) == 0 {
			pending = append(pending, ep)
		}
		unique[ep] = append(unique[ep], i)
	}
	var mu sync.Mutex
	var group sync.WaitGroup
	workers := min(4, len(pending))
	for i := 0; i < workers; i++ {
		group.Add(1)
		go func() {
			defer group.Done()
			for {
				mu.Lock()
				if len(pending) == 0 || ctx.Err() != nil {
					mu.Unlock()
					return
				}
				ep := pending[0]
				pending = pending[1:]
				mu.Unlock()
				code := test(ctx, ep)
				mu.Lock()
				for _, j := range unique[ep] {
					r.Results[j] = code
				}
				if code == "ok" && r.Winner < 0 && ctx.Err() == nil {
					r.Winner = unique[ep][0]
					stop()
				}
				mu.Unlock()
			}
		}()
	}
	group.Wait()
	if parent.Err() != nil {
		r.Winner = -1
	}
	return r
}

// One opaque job per explicit tap. Register before dispatch so a cancellation
// that occurs before the worker starts cannot be lost.
type job struct {
	ctx    context.Context
	cancel context.CancelFunc
}

var jobs sync.Map

func Begin(id uint64) bool {
	ctx, cancel := context.WithCancel(context.Background())
	if _, exists := jobs.LoadOrStore(id, job{ctx, cancel}); exists {
		cancel()
		return false
	}
	return true
}
func Cancel(id uint64) {
	if j, ok := jobs.LoadAndDelete(id); ok {
		j.(job).cancel()
	}
}
func Run(id uint64, data []byte) (out []byte) {
	defer func() {
		if recover() != nil {
			out = nil
		}
	}()
	j, ok := jobs.Load(id)
	if !ok {
		return nil
	}
	defer Cancel(id)
	var payloads [][]byte
	if len(data) > 1<<20 || json.Unmarshal(data, &payloads) != nil {
		return nil
	}
	r := check(j.(job).ctx, payloads, probe)
	out, _ = json.Marshal(r)
	return
}
