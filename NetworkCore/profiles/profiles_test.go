// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
package profiles

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"
)

const testID = "aa84d50f-309b-4d3a-bec0-9ad3f7dc18d2"

func TestClash(t *testing.T) {
	data := []byte(`mixed-port: 1080
external-controller: 0.0.0.0:9090
proxies:
 - {name: 香港 1, type: ss, server: edge.example, port: 443, cipher: aes-128-gcm, password: secret, udp: true}
 - {name: 香港 2, type: trojan, server: edge.example, port: 443, password: secret, udp: false, sni: front.example}
 - name: 美国
   type: vless
   uuid: ` + testID + `
   server: example.net
   port: 443
   tls: true
   network: ws
   ws-opts: {path: /web, headers: {Host: edge.example, Cookie: never-include}}
 - {name: 无验证, type: trojan, server: edge.example, port: 443, password: test, skip-cert-verify: true}
 - {name: 直连, type: direct, server: edge.example, port: 443}
 - {name: 测试, type: ss, server: edge.example, port: 443, cipher: aes-128-gcm, password: secret, udp: true}
 - {name: 安全, type: tuic, server: edge.example, port: "444", uuid: ` + testID + `, password: secret, certificate: "invalid"}
rules:
 - MATCH,DIRECT`)
	list := Parse(data)
	if len(list.Nodes) != 4 || list.Skipped != 3 || list.Enforced != 1 || list.Nodes[0].Name != "香港 1" || list.Nodes[1].UDP {
		t.Fatalf("accepted %d skipped %d", len(list.Nodes), list.Skipped)
	}
	for _, n := range list.Nodes {
		if bytes.Contains(n.Payload, []byte("never-include")) || bytes.Contains(n.Payload, []byte("external-controller")) {
			t.Fatal("untrusted input escaped filter")
		}
		var raw Map
		json.Unmarshal(n.Payload, &raw)
		out, _ := json.Marshal(Clean(raw))
		if !bytes.Equal(out, n.Payload) {
			t.Error("unstable normalization")
		}
	}
}
func TestStandardAndShadowrocket(t *testing.T) {
	enc := func(v string) string { return base64.RawURLEncoding.EncodeToString([]byte(v)) }
	lines := []string{
		"ss://" + enc("aes-256-gcm:example") + "@edge.example:9000#SG",
		"ss://" + enc("aes-128-gcm:example@edge.example:9010") + "#SG-2",
		"vmess://" + enc(`{"add":"edge.example","ps":"jp","port":"443","id":"`+testID+`","tls":"tls","net":"ws","host":"test.example","path":"/stream"}`),
		"vless://" + testID + "@edge.example:443?security=tls&type=grpc&serviceName=hello#Test",
		"trojan://a%3Ab@edge.example:443?sni=test.example#%E9%A6%99%E6%B8%AF",
		"hy2://token@edge.example:8443?sni=edge.example#Demo",
		"tuic://" + testID + ":word@edge.example:8433?sni=edge.example#Test",
		"vmess://" + enc("auto:"+testID+"@edge.example:443") + "?tls=1&remarks=SR",
	}
	raw := strings.Join(lines, "\r\n")
	for _, s := range []string{raw, enc(raw), base64.StdEncoding.EncodeToString([]byte(raw))} {
		list := Parse([]byte(s))
		if len(list.Nodes) != len(lines) {
			t.Fatalf("count %d skip %d", len(list.Nodes), list.Skipped)
		}
		if list.Nodes[4].Name != "香港" || list.Nodes[7].Name != "SR" {
			t.Fatal("name decode")
		}
	}
}
func TestRejectUnsafe(t *testing.T) {
	for _, bad := range []string{
		"trojan://a@localhost:443", "trojan://a@10.7.0.1:443", "trojan://a@[::1]:443", "trojan://a@edge.example:99999", "trojan://a@edge.example:443?disable-sni=1",
		"trojan://a@edge.example:443?type=ws&path=/%0d%0A",
		"vless://" + testID + "@edge.example:443?security=none",
		"ss://x@edge.example:443?plugin=unknown", "proxies: [bad]", "{", "<html>error</html>", strings.Repeat("a", MaxBody+1),
	} {
		if len(Parse([]byte(bad)).Nodes) > 0 {
			t.Fatal("accepted unsafe profile")
		}
	}
}
func TestNoPrivateDestinations(t *testing.T) {
	for _, ip := range []string{"10.7.0.1", "10.7.1.1", "::ffff:10.7.0.1", "169.254.169.254", "fd77:7::1", "224.0.0.251", "0.0.0.0", "100.88.0.1"} {
		if validServer(ip) {
			t.Error("allowed a local address")
		}
	}
}

const demoLink = "trojan://demo@relay.example:443?sni=tls.example"
const demoYAML = "proxies:\n  - {name: Demo, type: trojan, server: relay.example, port: 443, password: demo, sni: tls.example}"

func TestTrojanFormats(t *testing.T) {
	packed := base64.StdEncoding.EncodeToString([]byte("\uFEFF" + demoLink))
	for _, source := range []string{demoLink, demoLink + "&type=raw", demoLink + "&type=none",
		demoLink + "&type=TCP", demoLink + "&obfs=none", packed[:20] + "\r\n  " + packed[20:],
		demoYAML, strings.Replace(demoYAML, "proxies:", "\"proxies\":", 1),
		"[Proxy]\nDemo = trojan, relay.example, 443, password=demo, server-name=tls.example, tfo=true, obfs=none"} {
		var got List
		if err := json.Unmarshal(ImportJSON([]byte(source)), &got); err != nil || len(got.Nodes) != 1 || got.Failure != "" || string(got.Rules) != "[]" {
			t.Fatalf("unexpected import: %s", got.Failure)
		}
		var clean Map
		if json.Unmarshal(got.Nodes[0].Payload, &clean) != nil || clean["network"] != "tcp" || clean["sni"] != "tls.example" || clean["password"] != "demo" || Clean(clean) == nil {
			t.Error("unstable node")
		}
	}
	for _, network := range []string{"ws", "grpc"} {
		list := Parse([]byte(demoLink + "&type=" + network + "&udp=0"))
		if len(list.Nodes) != 1 || list.Nodes[0].UDP || !bytes.Contains(list.Nodes[0].Payload, []byte(`"network":"`+network+`"`)) {
			t.Error(network)
		}
	}
}
func TestMixedItems(t *testing.T) {
	for _, source := range []string{demoYAML + "\n  - invalid\nrules:\n  - {a: b}\n  - MATCH,PROXY",
		demoYAML + "\n  - invalid\nrules: {other: nested}"} {
		got := Parse([]byte(source))
		if len(got.Nodes) != 1 || got.Skipped != 1 || got.SkippedRules == 0 || string(got.Rules) != "[]" {
			t.Fatal("bad item hid a usable node or triggered global fallback")
		}
	}
	got := Parse([]byte(demoYAML + "\nrules:\n  - DOMAIN,edge.example,DIRECT\n  - {a: b}\n  - MATCH,PROXY"))
	if got.RuleCount != 2 || got.SkippedRules != 1 || string(got.Rules) != `["DOMAIN,edge.example,DIRECT","MATCH,PROXY"]` {
		t.Fatal("lost rule order")
	}
}

func TestFailureDiagnostics(t *testing.T) {
	for _, tc := range []struct{ source, code string }{
		{"", "empty"}, {"<html>demo</html>", "page"}, {"\xff", "encoding"},
		{"{", "format"}, {`{"message":"demo"}`, "noProxies"}, {"proxy-providers: {demo: {type: http}}", "providers"},
		{demoLink + "&disable-sni=1", "tls"}, {demoLink + "&insecure=1&disableSNI=1", "tls"},
		{demoYAML[:len(demoYAML)-1] + ", disable-sni: true}", "tls"},
		{demoLink + "&type=quic", "transport"}, {demoLink + "&plugin=demo", "filtered"},
		{"trojan://demo@127.0.0.1:443", "filtered"}, {strings.Repeat("X", MaxBody+1), "limit"},
	} {
		b := ImportJSON([]byte(tc.source))
		var got List
		if json.Unmarshal(b, &got) != nil || got.Failure != tc.code || got.Nodes == nil || len(got.Nodes) != 0 || string(got.Rules) != "[]" || bytes.Contains(b, []byte("demo")) || bytes.Contains(b, []byte(".example")) || len(b) > 220 {
			t.Errorf("bad failure response for %s", tc.code)
		}
	}
}
