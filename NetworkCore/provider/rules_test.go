// SPDX-License-Identifier: GPL-3.0-only
// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
package main

import (
	"golang.org/x/net/dns/dnsmessage"
	"net/netip"
	"skydive.local/network/profiles"
	"strings"
	"testing"
)

func TestSubscriptionRules(t *testing.T) {
	for _, config := range []string{
		`proxies:
 - {name: site, type: trojan, server: example.org, password: demo, port: 443}
rules:
 - DOMAIN-SUFFIX,example.org,DIRECT
 - RULE-SET,unknown,Custom
 - IP-CIDR,8.0.0.0/8,REJECT,no-resolve
 - MATCH,DIRECT`,
		`[Proxy]
site=trojan,example.org,443,password=demo
[Rule]
DOMAIN-SUFFIX,example.org,DIRECT
RULE-SET,unknown,Custom
IP-CIDR,8.0.0.0/8,REJECT,no-resolve
FINAL,DIRECT`,
	} {
		l := profiles.Parse([]byte(config))
		if len(l.Nodes) != 1 || l.RuleCount != 3 || l.SkippedRules != 1 {
			t.Fatalf("bad rule import %d %d %d", len(l.Nodes), l.RuleCount, l.SkippedRules)
		}
		p, e := compile(l.Rules)
		if e != nil {
			t.Fatal(e)
		}
		a := netip.MustParseAddrPort("8.8.8.8:443")
		if p.choose("chatgpt.com", a, "tcp") != proxy || p.choose("API.OPENAI.COM.", a, "udp") != proxy || p.choose("foo.example.org", a, "udp") != direct || p.choose("notexample.org", a, "tcp") != reject || p.choose("", netip.MustParseAddrPort("1.1.1.1:443"), "tcp") != direct {
			t.Fatal("precedence")
		}
	}
	if _, e := compile([]byte(`["untrusted"]`)); e == nil {
		t.Fatal("unvalidated rules")
	}
}
func TestNoAccidentalGlobalFallback(t *testing.T) {
	data, _, skipped := profiles.Normalize([]string{"RULE-SET,cn,DIRECT", "MATCH,policy"})
	p, e := compile(data)
	if e != nil || skipped != 2 || p.choose("qq.com", netip.MustParseAddrPort("8.8.8.8:443"), "udp") != direct {
		t.Fatal("proxy catch-all remained after discarding all provider conditions")
	}
	data, _, _ = profiles.Normalize([]string{"DOMAIN-SUFFIX,qq.com,policy", "MATCH,DIRECT"})
	p, e = compile(data)
	if e != nil || p.choose("qq.com", netip.MustParseAddrPort("223.5.5.5:443"), "tcp") != proxy {
		t.Fatal("valid subscription override dropped")
	}
}
func TestDomesticFallback(t *testing.T) {
	p, e := compile([]byte("[]"))
	if e != nil {
		t.Fatal(e)
	}
	for _, s := range strings.Fields(domesticDomains) {
		if !knownDomain(s) {
			t.Fatal("missing", s)
		}
	}
	for i, v := range prefixes() {
		if i > 0 && prefixes()[i-1].Addr().Compare(v.Addr()) >= 0 {
			t.Fatal("out of order", v)
		}
	}
	for _, v := range []struct {
		host, ip string
		want     decision
	}{
		{"m.qq.com", "8.8.8.8", direct}, {"www.baidu.com", "8.8.8.8", direct}, {"news.example.cn", "8.8.8.8", direct}, {"unknown.example", "223.5.5.5", direct}, {"", "8.8.8.8", proxy}, {"cdn.oaistatic.com", "223.5.5.5", proxy}, {"chatgpt.com", "223.5.5.5", proxy},
	} {
		if p.choose(v.host, netip.MustParseAddrPort(v.ip+":443"), "tcp") != v.want {
			t.Fatal(v)
		}
	}
}
func TestDNSAssociation(t *testing.T) {
	p, _ := compile([]byte("[]"))
	ip := netip.MustParseAddr("8.8.8.8")
	name := dnsmessage.MustNewName("www.qq.com.")
	msg := dnsmessage.Message{Header: dnsmessage.Header{ID: 1}, Questions: []dnsmessage.Question{{Name: name, Type: dnsmessage.TypeA, Class: dnsmessage.ClassINET}}}
	q, _ := msg.Pack()
	msg.Response = true
	msg.Answers = []dnsmessage.Resource{{Header: dnsmessage.ResourceHeader{Name: name, Class: dnsmessage.ClassINET, TTL: 60}, Body: &dnsmessage.AResource{A: ip.As4()}}}
	a, _ := msg.Pack()
	p.observe(q, a)
	if p.host(ip) != "www.qq.com" {
		t.Fatal("DNS")
	}
	r := newRouter(fixture{})
	defer r.close()
	r.policy = p
	r.changePath()
	if p.host(ip) != "" {
		t.Fatal("stale DNS")
	}
	a[0]++
	p.observe(q, a)
	if p.host(ip) != "" {
		t.Fatal("wrong question")
	}
}
