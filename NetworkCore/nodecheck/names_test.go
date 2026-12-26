// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
package nodecheck

import (
	"fmt"
	"strings"
	"testing"

	"skydive.local/network/profiles"
)

func TestNamesFromSubscription(t *testing.T) {
	for _, k := range []string{"peer", "sni", "server-name", "servername", "serverName", "SNI"} {
		var rows []string
		for n := 0; n < 32; n++ {
			rows = append(rows, fmt.Sprintf("  - {name: L%d, type: trojan, server: 192.0.2.%d, port: 443, password: demo, udp: true, %s: Edge.example, skip-cert-verify: true}", n, n%29+1, k))
		}
		got := profiles.Parse([]byte("proxies:\n" + strings.Join(rows, "\n")))
		if len(got.Nodes) != 29 || got.Enforced != 29 || got.Duplicates != 3 {
			t.Fatalf("invalid batch for %s", k)
		}
		for _, node := range got.Nodes {
			ep, ok := target(node.Payload)
			if !ok || ep.name != "edge.example" || !node.UDP || ep.port != "443" {
				t.Fatalf("wrong TLS identity for %s", k)
			}
		}
		for _, raw := range []string{
			"trojan://demo@192.0.2.1:443?host=ws.example&" + k + "=Edge.example&allowInsecure=1",
			"[Proxy]\nExample = trojan, 192.0.2.1, 443, password=demo, " + k + "=Edge.example, skip-cert-verify=true",
		} {
			parsed := profiles.Parse([]byte(raw))
			if len(parsed.Nodes) != 1 || parsed.Enforced != 1 {
				t.Fatal("missing node", k)
			}
			if ep, ok := target(parsed.Nodes[0].Payload); !ok || ep.name != "edge.example" || ep.host != "192.0.2.1" {
				t.Fatal("alias lost", k)
			}
		}
		t.Logf("%s: 29 validated names, 3 duplicates, URI and proxy list OK", k)
	}
}

func TestAmbiguousOrDisabledName(t *testing.T) {
	for _, raw := range []string{
		"trojan://demo@192.0.2.1:443?peer=test.example&sni=bad.example",
		"trojan://demo@192.0.2.1:443?sni=test.example&sni=bad.example",
		"trojan://demo@192.0.2.1:443?server-name=one.example&disableSNI=1&allowInsecure=1",
		"proxies:\n  - {type: trojan, server: 192.0.2.1, port: 443, password: demo, peer: a.example, server-name: b.example}",
		"proxies:\n  - {type: trojan, server: 192.0.2.1, port: 443, password: demo, server-name: [example.org]}",
		"[Proxy]\nExample = trojan, 192.0.2.1, 443, password=demo, peer=one.example, servername=two.example",
	} {
		if len(profiles.Parse([]byte(raw)).Nodes) != 0 {
			t.Fatal("did not reject invalid or conflicting names")
		}
	}
	same := profiles.Parse([]byte("trojan://demo@192.0.2.1:443?sni=One.example&server-name=one.example"))
	if len(same.Nodes) != 1 {
		t.Fatal("same DNS identity")
	}
}
