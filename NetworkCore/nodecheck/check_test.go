// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
package nodecheck

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"skydive.local/network/profiles"
	"sync/atomic"
	"testing"
	"time"
)

func TestLocalVerifiedHandshake(t *testing.T) {
	var requests atomic.Int32
	s := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { requests.Add(1) }))
	defer s.Close()
	pool := x509.NewCertPool()
	pool.AddCert(s.Certificate())
	for _, tc := range []struct {
		name, want string
		pool       *x509.CertPool
	}{
		{"127.0.0.1", "ok", pool}, {"wrong.example", "name", pool}, {"127.0.0.1", "trust", x509.NewCertPool()},
	} {
		c, err := net.DialTimeout("tcp", s.Listener.Addr().String(), time.Second)
		if err != nil {
			t.Fatal(err)
		}
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		got := verify(ctx, c, tc.name, tc.pool)
		cancel()
		if got != tc.want {
			t.Errorf("want %s got %s", tc.want, got)
		}
	}
	if requests.Load() != 0 {
		t.Fatal("sent an application request")
	}
	if Classify(&tls.CertificateVerificationError{Err: x509.CertificateInvalidError{Reason: x509.Expired}}) != "date" {
		t.Fatal("certificate validity")
	}
	a, b := net.Pipe()
	defer b.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	if got := verify(ctx, a, "relay.example", pool); got != "timeout" {
		t.Fatal(got)
	}
}
func demo(n int) []byte {
	in := fmt.Sprintf("trojan://demo@192.0.2.%d:443?sni=front.example&udp=1&allowInsecure=1", n)
	return profiles.Parse([]byte(in)).Nodes[0].Payload
}
func TestLimitAndDedup(t *testing.T) {
	a := demo(1)
	var calls, active, peak atomic.Int32
	var inputs [][]byte
	for n := 1; n <= 32; n++ {
		inputs = append(inputs, demo(n))
	}
	inputs = append(inputs, a, nil)
	r := check(context.Background(), inputs, func(ctx context.Context, e endpoint) string {
		if e.name != "front.example" || e.port != "443" {
			t.Error("identity lost")
		}
		calls.Add(1)
		n := active.Add(1)
		defer active.Add(-1)
		for p := peak.Load(); n > p && !peak.CompareAndSwap(p, n); p = peak.Load() {
		}
		time.Sleep(time.Millisecond)
		return "name"
	})
	if calls.Load() != 32 || peak.Load() > 4 || r.Winner != -1 || r.Results[32] != "name" || r.Results[33] != "invalid" {
		t.Fatal(r, calls.Load(), peak.Load())
	}
	r = check(context.Background(), make([][]byte, 49), nil)
	if r.Winner != -1 || len(r.Results) != 0 {
		t.Fatal("size limit")
	}
}
func TestStopsAfterWinnerOrCancel(t *testing.T) {
	r := check(context.Background(), [][]byte{demo(1), demo(2)}, func(ctx context.Context, e endpoint) string {
		if e.host == "192.0.2.2" {
			return "ok"
		}
		<-ctx.Done()
		return "cancelled"
	})
	if r.Winner != 1 || r.Results[1] != "ok" {
		t.Fatal(r)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	r = check(ctx, [][]byte{demo(1)}, nil)
	if r.Winner != -1 {
		t.Fatal("cancelled result")
	}
	if !Begin(10) || Begin(10) {
		t.Fatal("job isolation")
	}
	Cancel(10)
	if Run(10, []byte("[]")) != nil {
		t.Fatal("stale work")
	}
	if !Begin(11) || Run(11, []byte("invalid")) != nil || !Begin(11) {
		t.Fatal("malformed request cleanup")
	}
	Cancel(11)
}
func TestNoPrivateOrMixedResolution(t *testing.T) {
	for _, bad := range []string{"127.0.0.1", "10.7.0.1", "::1", "::ffff:192.168.1.1", "169.254.169.254", "fd00::1", "100.64.1.2"} {
		if address([]netip.Addr{netip.MustParseAddr("192.0.2.1"), netip.MustParseAddr(bad)}, "443") != "" {
			t.Fatal("nonpublic DNS answer")
		}
	}
}
