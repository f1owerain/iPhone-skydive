// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
package profiles

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
)

func TestEnforceAtImportOnly(t *testing.T) {
	ref := Parse([]byte(demoLink))
	for _, k := range []string{"allowInsecure", "skip-cert-verify", "skipCertVerify", "insecure", "allow-insecure", "tlsAllowInsecure"} {
		for _, source := range []string{
			demoLink + "&" + k + "=1&" + k + "=0",
			demoYAML[:len(demoYAML)-1] + ", " + k + ": true}",
			"[Proxy]\nDemo = trojan, relay.example, 443, password=demo, server-name=tls.example, " + k + "=true",
		} {
			got := Parse([]byte(source))
			if len(got.Nodes) != 1 || got.Enforced != 1 || !bytes.Equal(got.Nodes[0].Payload, ref.Nodes[0].Payload) {
				t.Fatal(k, got.Failure, got.Enforced)
			}
		}
		var raw Map
		json.Unmarshal(ref.Nodes[0].Payload, &raw)
		raw[k] = true
		if Clean(raw) != nil {
			t.Fatal("tunnel accepted unsafe flag", k)
		}
	}
	for _, s := range []string{demoLink + "&allowInsecure=1&disable-sni=1", demoLink + "&disableSNI=1&insecure=1", "hysteria2://demo@edge.example:443?insecure=1"} {
		if l := Parse([]byte(s)); l.Failure != "tls" || l.Blocked != 1 || len(l.Nodes) != 0 {
			t.Fatal("TLS refusal")
		}
	}
}

func TestSubscriberBatch(t *testing.T) {
	var rows []string
	for n := 1; n <= 32; n++ {
		rows = append(rows, fmt.Sprintf("trojan://demo@192.0.2.%d:443?peer=tls.example&udp=1&allowInsecure=1", n))
	}
	rows = append(rows, rows[0], demoLink+"&disable-sni=1", demoLink+"&type=unsupported", "not a node")
	b := base64.StdEncoding.EncodeToString([]byte(strings.Join(rows, "\n")))
	got := Parse([]byte(b))
	if len(got.Nodes) != 32 || got.Enforced != 32 || got.Blocked != 1 || got.Unsupported != 1 || got.Duplicates != 1 || got.Skipped != 4 {
		t.Fatal("batch counts", len(got.Nodes), got.Skipped)
	}
	for _, node := range got.Nodes {
		if !node.UDP || !bytes.Contains(node.Payload, []byte("tls.example")) || bytes.Contains(node.Payload, []byte("insecure")) {
			t.Fatal("unsafe override or lost SNI/UDP")
		}
	}
}
