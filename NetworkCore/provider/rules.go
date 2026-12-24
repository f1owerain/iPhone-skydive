// SPDX-License-Identifier: GPL-3.0-only
// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
package main

import (
	"bytes"
	_ "embed"
	"encoding/json"
	"net/netip"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/net/dns/dnsmessage"
	"skydive.local/network/profiles"
)

//go:embed data/domains.txt
var domesticDomains string

//go:embed data/prefixes.txt
var domesticNetworks string

type decision uint8

const (
	proxy decision = iota
	direct
	reject
)

type entry struct {
	kind, value string
	prefix      netip.Prefix
	action      decision
}
type observation struct {
	host  string
	until time.Time
}
type policy struct {
	entries  []entry
	lock     sync.Mutex
	observed map[netip.Addr]observation
}

func compile(data []byte) (*policy, error) {
	if len(data) > profiles.MaxRules {
		return nil, invalid
	}
	var rules []string
	if json.Unmarshal(data, &rules) != nil {
		return nil, invalid
	}
	clean, _, skipped := profiles.Normalize(rules)
	if skipped != 0 || !bytes.Equal(clean, data) {
		return nil, invalid
	}
	p := &policy{observed: make(map[netip.Addr]observation)}
	for _, line := range rules {
		f := strings.Split(line, ",")
		e := entry{kind: f[0], value: f[1]}
		switch f[len(f)-1] {
		case "DIRECT":
			e.action = direct
		case "REJECT":
			e.action = reject
		}
		if strings.HasPrefix(e.kind, "IP-CIDR") {
			e.prefix, _ = netip.ParsePrefix(e.value)
		}
		p.entries = append(p.entries, e)
	}
	return p, nil
}
func chatDomain(name string) bool {
	if permitted(name) {
		return true
	}
	for _, base := range []string{"oaistatic.com", "oaiusercontent.com", "chatgpt.live"} {
		if name == base || strings.HasSuffix(name, "."+base) {
			return true
		}
	}
	return false
}

var prefixes = sync.OnceValue(func() []netip.Prefix {
	var result []netip.Prefix
	for _, s := range strings.Fields(domesticNetworks) {
		result = append(result, netip.MustParsePrefix(s))
	}
	return result
})

func inChina(ip netip.Addr) bool {
	list := prefixes()
	i := sort.Search(len(list), func(i int) bool { return list[i].Addr().Compare(ip) > 0 })
	return i != 0 && list[i-1].Contains(ip)
}

// Search a sorted newline-delimited string in place. Avoid a 100k-entry map
// inside the memory-limited iPhone packet tunnel process.
func knownDomain(domain string) bool {
	lo, hi := 0, len(domesticDomains)
	for lo < hi {
		mid := (lo + hi) / 2
		start := strings.LastIndexByte(domesticDomains[lo:mid], '\n') + 1 + lo
		end := strings.IndexByte(domesticDomains[mid:hi], '\n') + mid
		if end < mid {
			return false
		}
		word := domesticDomains[start:end]
		if word == domain {
			return true
		}
		if word < domain {
			lo = end + 1
		} else {
			hi = start
		}
	}
	return false
}
func chineseDomain(host string) bool {
	if strings.HasSuffix(host, ".cn") {
		return true
	}
	for strings.Contains(host, ".") {
		if knownDomain(host) {
			return true
		}
		_, host, _ = strings.Cut(host, ".")
	}
	return false
}
func (p *policy) choose(host string, dst netip.AddrPort, network string) decision {
	if p == nil {
		return proxy
	}
	host = strings.TrimSuffix(strings.ToLower(host), ".")
	if chatDomain(host) {
		return proxy
	}
	for _, e := range p.entries {
		match := false
		switch e.kind {
		case "MATCH":
			match = true
		case "DOMAIN":
			match = host == e.value
		case "DOMAIN-SUFFIX":
			match = host == e.value || strings.HasSuffix(host, "."+e.value)
		case "DOMAIN-KEYWORD":
			match = strings.Contains(host, e.value)
		case "IP-CIDR", "IP-CIDR6":
			match = e.prefix.Contains(dst.Addr())
		case "NETWORK":
			match = network == e.value
		case "DST-PORT":
			match = strconv.Itoa(int(dst.Port())) == e.value
		case "GEOIP":
			match = inChina(dst.Addr())
		case "GEOSITE":
			if e.value == "cn" {
				match = chineseDomain(host)
			}
			if e.value == "geolocation-!cn" {
				match = host != "" && !chineseDomain(host)
			}
		}
		if match {
			return e.action
		}
	}
	if chineseDomain(host) || inChina(dst.Addr()) {
		return direct
	}
	return proxy
}
func (p *policy) host(ip netip.Addr) string {
	p.lock.Lock()
	defer p.lock.Unlock()
	o := p.observed[ip]
	if time.Now().Before(o.until) {
		return o.host
	}
	return ""
}
func (p *policy) observe(query, reply []byte) {
	if p == nil {
		return
	}
	var q, answer dnsmessage.Message
	if q.Unpack(query) != nil || answer.Unpack(reply) != nil || !answer.Response || q.Response || q.ID != answer.ID ||
		len(q.Questions) != 1 || len(answer.Questions) != 1 || q.Questions[0] != answer.Questions[0] || answer.RCode != dnsmessage.RCodeSuccess {
		return
	}
	name := strings.TrimSuffix(strings.ToLower(q.Questions[0].Name.String()), ".")
	valid := map[dnsmessage.Name]bool{q.Questions[0].Name: true}
	p.lock.Lock()
	defer p.lock.Unlock()
	for _, a := range answer.Answers {
		if !valid[a.Header.Name] {
			continue
		}
		var ip netip.Addr
		switch v := a.Body.(type) {
		case *dnsmessage.CNAMEResource:
			valid[v.CNAME] = true
			continue
		case *dnsmessage.AResource:
			ip = netip.AddrFrom4(v.A)
		case *dnsmessage.AAAAResource:
			ip = netip.AddrFrom16(v.AAAA)
		default:
			continue
		}
		if !profiles.Public(ip) {
			continue
		}
		// Prefer a known OpenAI destination over another site sharing a CDN address.
		if old := p.observed[ip]; chatDomain(old.host) && time.Now().Before(old.until) && !chatDomain(name) {
			continue
		}
		if len(p.observed) >= 2048 {
			for k := range p.observed {
				delete(p.observed, k)
				break
			}
		}
		p.observed[ip] = observation{name, time.Now().Add(time.Second * time.Duration(min(a.Header.TTL, uint32(600))))}
	}
}
