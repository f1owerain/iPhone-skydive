// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
package profiles

import (
	"encoding/json"
	"net/netip"
	"strconv"
	"strings"
)

const MaxRules = 128 << 10
const MaxRulesCount = 3000

// Normalize provider names to one selected node. Never pass a server-defined
// policy string to a general config loader or fetch remote rule sets.
func rule(line string) string {
	fields := strings.Split(line, ",")
	for i := range fields {
		fields[i] = strings.TrimSpace(fields[i])
	}
	if len(fields) < 2 || len(fields) > 4 {
		return ""
	}
	kind := strings.ToUpper(fields[0])
	if kind == "FINAL" {
		kind = "MATCH"
	}
	last := 2
	value := ""
	if kind == "MATCH" {
		last = 1
	} else if len(fields) < 3 {
		return ""
	} else {
		value = strings.ToLower(fields[1])
	}
	if fields[last] == "" || !safe(fields[last]) || len(value) > 253 || !safe(value) {
		return ""
	}
	if len(fields) > last+1 && (len(fields) != last+2 || !strings.EqualFold(fields[last+1], "no-resolve")) {
		return ""
	}
	action := "PROXY"
	switch strings.ToUpper(fields[last]) {
	case "DIRECT":
		action = "DIRECT"
	case "REJECT", "REJECT-DROP":
		action = "REJECT"
	case "PASS", "COMPATIBLE":
		return ""
	}
	switch kind {
	case "MATCH":
		return kind + "," + action
	case "DOMAIN", "DOMAIN-SUFFIX", "DOMAIN-KEYWORD":
		value = strings.TrimPrefix(value, ".")
		if value == "" || strings.ContainsAny(value, "/: *") {
			return ""
		}
	case "IP-CIDR", "IP-CIDR6":
		p, e := netip.ParsePrefix(value)
		if e != nil {
			return ""
		}
		value = p.Masked().String()
	case "GEOIP":
		if value != "cn" {
			return ""
		}
	case "GEOSITE":
		if value != "cn" && value != "geolocation-!cn" && value != "openai" {
			return ""
		}
	case "NETWORK":
		if value != "tcp" && value != "udp" {
			return ""
		}
	case "DST-PORT", "DEST-PORT":
		kind = "DST-PORT"
		n, e := strconv.Atoi(value)
		if e != nil || n <= 0 || n > 65535 {
			return ""
		}
		value = strconv.Itoa(n)
	default:
		return ""
	}
	return kind + "," + value + "," + action
}

func Normalize(lines []string) ([]byte, int, int) {
	var accepted []string
	skipped, size := 0, 2
	for _, line := range lines {
		s := rule(line)
		if s == "" || len(accepted) >= MaxRulesCount || size+len(s)+3 > MaxRules {
			skipped++
			continue
		}
		accepted = append(accepted, s)
		size += len(s) + 3
	}
	// A remote rule-set plus a sole proxy catch-all otherwise turns rule mode
	// into a global proxy when the unsupported rule-set is dropped.
	if skipped > 0 && len(accepted) == 1 && accepted[0] == "MATCH,PROXY" {
		return []byte("[]"), 0, len(lines)
	}
	if len(accepted) == 0 {
		return []byte("[]"), 0, skipped
	}
	data, _ := json.Marshal(accepted)
	if len(data) > MaxRules {
		return []byte("[]"), 0, len(lines)
	}
	return data, len(accepted), skipped
}

func readSR(l string) Map {
	name, desc, ok := strings.Cut(l, "=")
	if !ok {
		return nil
	}
	args := strings.Split(desc, ",")
	if len(args) < 3 {
		return nil
	}
	m := Map{"name": strings.TrimSpace(name), "type": strings.ToLower(strings.TrimSpace(args[0])), "server": strings.TrimSpace(args[1]), "port": strings.TrimSpace(args[2])}
	for _, field := range args[3:] {
		k, v, found := strings.Cut(strings.TrimSpace(field), "=")
		if !found {
			return nil
		}
		k = strings.ToLower(strings.TrimSpace(k))
		v = strings.TrimSpace(v)
		switch k {
		case "encrypt-method", "method":
			m["cipher"] = v
		case "username":
			if m["type"] == "vmess" || m["type"] == "vless" {
				m["uuid"] = v
			} else {
				m["username"] = v
			}
		case "udp-relay", "udp":
			m["udp"] = v
		case "server-name", "servername", "peer", "sni":
			identity := text(m["sni"])
			if m["type"] == "trojan" {
				if !mergeName(&identity, v) {
					return nil
				}
				m["sni"] = identity
			} else {
				m["sni"] = v
			}
		case "tfo", "fast-open":
			// Optional TCP hints never change the verified endpoint.
		case "obfs":
			if !strings.EqualFold(v, "none") {
				return nil
			}
		case "tls", "password", "uuid", "skip-cert-verify", "allow-insecure", "plugin", "network", "allowinsecure", "skipcertverify", "insecure", "tlsallowinsecure", "disable-sni", "disablesni":
			if _, exists := m[k]; exists {
				return nil
			}
			m[k] = v
		default:
			return nil
		}
	}
	return m
}
