// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
// Parse data, never a remote executable configuration. The app and the
// extension both validate exactly one allow-listed outbound before use.
package profiles

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"go.yaml.in/yaml/v3"
)

const MaxBody = 2 << 20
const MaxNode = 12 << 10
const MaxChoices = 1500

type Map = map[string]any
type Node struct {
	ID      string `json:"id"`
	Name    string `json:"name"`
	Kind    string `json:"kind"`
	UDP     bool   `json:"udp"`
	Payload []byte `json:"payload"`
}
type List struct {
	Failure      string `json:"failure,omitempty"`
	Rules        []byte `json:"rules"`
	RuleCount    int    `json:"ruleCount"`
	SkippedRules int    `json:"skippedRules"`
	Nodes        []Node `json:"nodes"`
	Skipped      int    `json:"skipped"`
	Enforced     int    `json:"enforced,omitempty"`
	Blocked      int    `json:"blocked,omitempty"`
	Unsupported  int    `json:"unsupported,omitempty"`
	Duplicates   int    `json:"duplicates,omitempty"`
}

var uuid = regexp.MustCompile("(?i)^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
var domain = regexp.MustCompile("(?i)^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$")

func text(v any) string {
	switch x := v.(type) {
	case string:
		return x
	case int, uint64, float64, bool, json.Number:
		return fmt.Sprint(v)
	}
	return ""
}
func integer(v any) int {
	i, err := strconv.Atoi(text(v))
	if err != nil {
		return -1
	}
	return i
}
func truth(v any) bool {
	switch strings.ToLower(text(v)) {
	case "1", "true", "yes", "tls":
		return true
	}
	return false
}
func first(values ...string) string {
	for _, v := range values {
		if v != "" {
			return v
		}
	}
	return ""
}
func safe(s string) bool {
	return len(s) <= 2048 && utf8.ValidString(s) && strings.IndexFunc(s, func(r rune) bool { return unicode.IsControl(r) || unicode.Is(unicode.Cf, r) }) < 0
}
func validServer(s string) bool {
	if ip, err := netip.ParseAddr(s); err == nil {
		return ip.Zone() == "" && Public(ip)
	}
	if len(s) > 253 || !domain.MatchString(s) || strings.HasSuffix(strings.ToLower(s), ".local") || strings.EqualFold(s, "localhost") || !strings.Contains(s, ".") {
		return false
	}
	for _, l := range strings.Split(s, ".") {
		if len(l) == 0 || len(l) > 63 || strings.HasPrefix(l, "-") || strings.HasSuffix(l, "-") {
			return false
		}
	}
	return strings.ContainsAny(s, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
}

var shared = netip.MustParsePrefix("100.64.0.0/10")

func Public(ip netip.Addr) bool {
	ip = ip.Unmap()
	return ip.IsValid() && ip.IsGlobalUnicast() && !ip.IsPrivate() && !ip.IsLoopback() && !shared.Contains(ip) && !(ip.Is4() && (ip.As4()[0] == 0 || ip.As4()[0] >= 224))
}
func decode64(v string) []byte {
	v = strings.TrimRight(strings.TrimSpace(v), "=")
	for _, enc := range []*base64.Encoding{base64.RawStdEncoding, base64.RawURLEncoding} {
		if b, e := enc.DecodeString(v); e == nil && utf8.Valid(b) {
			return b
		}
	}
	return nil
}

func skipOption(k string) bool {
	switch strings.ToLower(k) {
	case "skip-cert-verify", "skipcertverify", "allowinsecure", "insecure", "allow-insecure", "tlsallowinsecure":
		return true
	}
	return false
}

func disablesName(k string) bool {
	return strings.EqualFold(k, "disable-sni") || strings.EqualFold(k, "disableSNI")
}

// Resolve only the names declared by this profile. Never derive an identity
// from a certificate, display name or a different subscription record.
func nameField(k string) bool {
	switch strings.ToLower(k) {
	case "sni", "servername", "server-name", "peer":
		return true
	}
	return false
}

func mergeName(name *string, v any) bool {
	if v == nil {
		return true
	}
	raw, ok := v.(string)
	if !ok || !safe(raw) {
		return false
	}
	value := strings.TrimSpace(raw)
	if value == "" {
		return true
	}
	if *name != "" && !strings.EqualFold(*name, value) {
		return false
	}
	*name = strings.ToLower(value)
	return true
}

func rejectsTLS(r Map) bool {
	for k, v := range r {
		if skipOption(k) || disablesName(k) {
			if truth(strings.TrimSpace(text(v))) {
				return true
			}
		}
	}
	return false
}

// Only at the import boundary. The extension's Clean still rejects untrusted
// flags even if the caller hands it a raw payload instead of an imported one.
func enforceTrojan(r Map) bool {
	if !strings.EqualFold(text(r["type"]), "trojan") {
		return false
	}
	enforced := false
	for k, v := range r {
		if skipOption(k) {
			enforced = enforced || truth(strings.TrimSpace(text(v)))
			delete(r, k)
		}
	}
	return enforced
}

func transport(raw string) string {
	switch v := strings.ToLower(strings.TrimSpace(raw)); v {
	case "", "raw", "none":
		return "tcp"
	default:
		return v
	}
}

// An allow-list prevents a subscription from supplying extra listeners, scripts,
// custom trust roots, file paths, DNS servers, external providers or routing rules.
func Clean(r Map) Map {
	kind := strings.ToLower(strings.TrimSpace(text(r["type"])))
	if kind == "hy2" {
		kind = "hysteria2"
	}
	server := strings.Trim(text(r["server"]), "[]")
	port := integer(r["port"])
	if port < 1 || port > 65535 || !validServer(server) {
		return nil
	}
	if rejectsTLS(r) {
		return nil
	}
	for _, k := range []string{"plugin", "plugin-opts", "dialer-proxy", "certificate", "private-key", "ech-opts", "smux", "ports", "shadow-tls-opts", "shadowtls-opts"} {
		if v := r[k]; v != nil && text(v) != "false" && v != "" {
			return nil
		}
	}
	p := Map{"name": "Skydive", "type": kind, "server": server, "port": port, "udp": r["udp"] == nil || truth(r["udp"])}
	pwd := text(r["password"])
	id := text(r["uuid"])
	sni := first(text(r["sni"]), text(r["servername"]))
	if kind == "trojan" {
		sni = ""
		for k, v := range r {
			if nameField(k) && !mergeName(&sni, v) {
				return nil
			}
		}
	}
	if !safe(pwd) || !safe(sni) || len(sni) > 253 || strings.ContainsAny(sni, "/ @") {
		return nil
	}
	if sni != "" {
		if kind == "vmess" || kind == "vless" {
			p["servername"] = sni
		} else {
			p["sni"] = sni
		}
	}
	switch kind {
	case "ss":
		if pwd == "" {
			return nil
		}
		method := strings.ToLower(text(r["cipher"]))
		switch method {
		case "aes-128-gcm", "aes-192-gcm", "aes-256-gcm", "chacha20-ietf-poly1305", "xchacha20-ietf-poly1305", "2022-blake3-aes-128-gcm", "2022-blake3-aes-256-gcm", "2022-blake3-chacha20-poly1305":
		default:
			return nil
		}
		p["cipher"] = method
		p["password"] = pwd
	case "vmess", "vless":
		if !uuid.MatchString(id) {
			return nil
		}
		p["uuid"] = id
		p["tls"] = truth(r["tls"])
		if kind == "vmess" {
			aid := integer(first(text(r["alterId"]), text(r["alter-id"]), "0"))
			cipher := first(text(r["cipher"]), "auto")
			switch cipher {
			case "auto", "aes-128-gcm", "chacha20-poly1305":
			default:
				return nil
			}
			if aid < 0 || aid > 64 {
				return nil
			}
			p["alterId"] = aid
			p["cipher"] = cipher
		} else {
			if !truth(p["tls"]) || first(text(r["encryption"]), "none") != "none" {
				return nil
			}
			if flow := text(r["flow"]); flow != "" {
				if flow != "xtls-rprx-vision" {
					return nil
				}
				p["flow"] = flow
			}
			if v := r["reality-opts"]; v != nil {
				m, _ := v.(Map)
				key, sid := text(m["public-key"]), text(m["short-id"])
				val, e := base64.RawURLEncoding.DecodeString(strings.TrimRight(key, "="))
				if e != nil || len(val) != 32 || len(sid) > 16 {
					return nil
				}
				if _, e = hex.DecodeString(sid); e != nil {
					return nil
				}
				p["reality-opts"] = Map{"public-key": key, "short-id": sid}
				p["client-fingerprint"] = "chrome"
			}
		}
	case "trojan", "hysteria2":
		if pwd == "" {
			return nil
		}
		p["password"] = pwd
		if kind == "hysteria2" {
			if obfs := text(r["obfs"]); obfs != "" {
				secret := text(r["obfs-password"])
				if obfs != "salamander" || secret == "" || !safe(secret) {
					return nil
				}
				p["obfs"] = obfs
				p["obfs-password"] = secret
			}
			p["udp"] = true
		}
	case "tuic":
		if !uuid.MatchString(id) || pwd == "" {
			return nil
		}
		p["uuid"] = id
		p["password"] = pwd
		p["udp"] = true
	case "socks5", "http":
		// Never transmit an unprotected proxy password on an external network.
		if !truth(r["tls"]) {
			return nil
		}
		p["tls"] = true
		if kind == "http" {
			p["udp"] = false
		}
		if user := text(r["username"]); user != "" {
			if !safe(user) {
				return nil
			}
			p["username"] = user
			p["password"] = pwd
		}
	default:
		return nil
	}
	if kind == "vless" || kind == "vmess" || kind == "trojan" {
		n := transport(text(r["network"]))
		p["network"] = n
		switch n {
		case "tcp":
		case "ws":
			ws, _ := r["ws-opts"].(Map)
			headers, _ := ws["headers"].(Map)
			path := first(text(ws["path"]), text(r["ws-path"]), "/")
			host := first(text(headers["Host"]), text(headers["host"]))
			if !safe(path) || !strings.HasPrefix(path, "/") || !safe(host) || strings.ContainsAny(host, "/ @") {
				return nil
			}
			opts := Map{"path": path}
			if host != "" {
				opts["headers"] = Map{"Host": host}
			}
			p["ws-opts"] = opts
		case "grpc":
			opts, _ := r["grpc-opts"].(Map)
			name := text(opts["grpc-service-name"])
			if !safe(name) {
				return nil
			}
			p["grpc-opts"] = Map{"grpc-service-name": name}
		default:
			return nil
		}
		if fp := text(r["client-fingerprint"]); fp != "" {
			switch fp {
			case "chrome", "safari", "firefox", "ios", "edge", "android", "random":
				p["client-fingerprint"] = fp
			default:
				return nil
			}
		}
		if pe := text(r["packet-encoding"]); pe != "" {
			if pe != "xudp" && pe != "packetaddr" {
				return nil
			}
			p["packet-encoding"] = pe
		}
	}
	if arr, ok := r["alpn"].([]any); ok {
		if len(arr) > 8 {
			return nil
		}
		for _, a := range arr {
			if text(a) == "" || len(text(a)) > 64 || !safe(text(a)) {
				return nil
			}
		}
		p["alpn"] = arr
	}
	return p
}

func uri(line string) Map {
	kind, body, ok := strings.Cut(line, "://")
	if !ok {
		return nil
	}
	kind = strings.ToLower(kind)
	if kind == "vmess" {
		var v Map
		if json.Unmarshal(decode64(strings.Split(body, "#")[0]), &v) == nil {
			network := first(text(v["net"]), "tcp")
			if rejectsTLS(v) {
				return Map{"skip-cert-verify": true}
			}
			return Map{"type": "vmess", "name": v["ps"], "server": v["add"], "port": v["port"], "uuid": v["id"], "alterId": v["aid"], "cipher": v["scy"], "tls": v["tls"], "servername": first(text(v["sni"]), text(v["host"])), "network": network, "ws-opts": Map{"path": v["path"], "headers": Map{"Host": v["host"]}}, "grpc-opts": Map{"grpc-service-name": v["path"]}}
		}
	}
	if kind == "ss" || kind == "vmess" {
		base, tag, _ := strings.Cut(body, "#")
		base, args, _ := strings.Cut(base, "?")
		if !strings.Contains(base, "@") {
			login, address, found := strings.Cut(string(decode64(strings.TrimSuffix(base, "/"))), "@")
			if !found {
				return nil
			}
			if _, _, e := net.SplitHostPort(address); e != nil {
				return nil
			}
			line = kind + "://" + base64.RawURLEncoding.EncodeToString([]byte(login)) + "@" + address + "?" + args + "#" + tag
		}
	}
	u, e := url.Parse(line)
	if e != nil || u.User == nil {
		return nil
	}
	q, err := url.ParseQuery(u.RawQuery)
	if err != nil {
		return nil
	}
	strict := false
	for key, values := range q {
		for _, v := range values {
			if rejectsTLS(Map{key: v}) {
				if kind == "trojan" && skipOption(key) {
					strict = true
					continue
				}
				return Map{"skip-cert-verify": true}
			}
		}
	}
	if q.Get("plugin") != "" || q.Get("obfs") != "" && !strings.EqualFold(q.Get("obfs"), "none") && kind != "hy2" && kind != "hysteria2" {
		return nil
	}
	r := Map{"type": kind, "name": first(u.Fragment, q.Get("remarks")), "server": u.Hostname(), "port": u.Port(), "sni": first(q.Get("sni"), q.Get("peer"), q.Get("host")), "client-fingerprint": q.Get("fp"), "flow": q.Get("flow"), "tls": truth(q.Get("tls")) || q.Get("security") == "tls" || q.Get("security") == "reality", "encryption": q.Get("encryption")}
	if kind == "trojan" {
		var name string
		for k, values := range q {
			if nameField(k) {
				for _, v := range values {
					if !mergeName(&name, v) {
						return nil
					}
				}
			}
		}
		r["sni"] = first(name, q.Get("host"))
	}
	if strict {
		r["skip-cert-verify"] = true
	}
	user := u.User.Username()
	pass, has := u.User.Password()
	if kind == "ss" || kind == "vmess" {
		if !has {
			user, pass, has = strings.Cut(string(decode64(user)), ":")
		}
		if !has {
			return nil
		}
		if kind == "ss" {
			r["cipher"] = user
			r["password"] = pass
		} else {
			r["uuid"] = pass
			r["cipher"] = user
		}
	} else if kind == "vless" {
		r["uuid"] = user
	} else if kind == "tuic" {
		r["uuid"] = user
		r["password"] = pass
	} else if kind == "trojan" || kind == "hysteria2" || kind == "hy2" {
		r["password"] = user
		if has {
			r["password"] = user + ":" + pass
		}
		r["obfs"] = q.Get("obfs")
		r["obfs-password"] = q.Get("obfs-password")
	} else {
		return nil
	}
	if q.Get("security") == "reality" || q.Get("pbk") != "" {
		r["reality-opts"] = Map{"public-key": q.Get("pbk"), "short-id": q.Get("sid")}
	}
	if v := q.Get("alpn"); v != "" {
		arr := []any{}
		for _, entry := range strings.Split(v, ",") {
			arr = append(arr, entry)
		}
		r["alpn"] = arr
	}
	r["network"] = first(q.Get("type"), q.Get("network"), "tcp")
	if q.Has("udp") {
		r["udp"] = truth(q.Get("udp"))
	}
	r["ws-opts"] = Map{"path": q.Get("path"), "headers": Map{"Host": q.Get("host")}}
	r["grpc-opts"] = Map{"grpc-service-name": q.Get("serviceName")}
	return r
}

var yamlKeys = regexp.MustCompile(`(?m)^[ \t]*["']?(proxies|proxy-providers|proxy-groups|rules)["']?[ \t]*:`)

func trimBody(b []byte) []byte {
	return bytes.TrimSpace(bytes.TrimPrefix(bytes.TrimSpace(b), []byte{0xef, 0xbb, 0xbf}))
}

// No response text, server-supplied error message, URL or parser error crosses
// the bridge on failure. Always supply arrays compatible with the Swift decoder.
func failed(code string, skipped int) List {
	return List{Failure: code, Nodes: []Node{}, Rules: []byte("[]"), Skipped: skipped}
}

func Parse(b []byte) (result List) {
	defer func() {
		if recover() != nil {
			result = failed("format", 0)
		}
	}()
	if len(b) > MaxBody {
		return failed("limit", 0)
	}
	if !utf8.Valid(b) {
		return failed("encoding", 0)
	}
	b = trimBody(b)
	if !bytes.Contains(b, []byte("://")) && !bytes.ContainsAny(b, ":<[{") {
		compact := strings.NewReplacer(" ", "", "\t", "", "\n", "", "\r", "").Replace(string(b))
		if d := decode64(compact); len(d) > 0 {
			b = trimBody(d)
		}
	}
	if len(b) == 0 {
		return failed("empty", 0)
	}
	if b[0] == '<' {
		return failed("page", 0)
	}
	seen := map[string]bool{}
	add := func(raw Map) {
		if len(result.Nodes) >= MaxChoices {
			result.Skipped++
			return
		}
		enforced := enforceTrojan(raw)
		clean := Clean(raw)
		if clean == nil {
			if rejectsTLS(raw) {
				result.Blocked++
			} else if strings.EqualFold(text(raw["type"]), "trojan") {
				switch transport(text(raw["network"])) {
				case "tcp", "ws", "grpc":
				default:
					result.Unsupported++
				}
			}
			result.Skipped++
			return
		}
		payload, err := json.Marshal(clean)
		if err != nil || len(payload) > MaxNode {
			result.Skipped++
			return
		}
		sum := sha256.Sum256(payload)
		key := hex.EncodeToString(sum[:])
		if seen[key] {
			result.Duplicates++
			result.Skipped++
			return
		}
		seen[key] = true
		if enforced {
			result.Enforced++
		}
		name := strings.TrimSpace(text(raw["name"]))
		if name == "" || !safe(name) || len(name) > 160 || strings.Contains(name, "://") {
			name = fmt.Sprintf("%s %d", strings.ToUpper(text(clean["type"])), len(result.Nodes)+1)
		}
		result.Nodes = append(result.Nodes, Node{key, name, text(clean["type"]), truth(clean["udp"]), payload})
	}
	var lines []string
	if yamlKeys.Match(b) || b[0] == '{' || bytes.HasPrefix(b, []byte("---")) {
		var file struct {
			Rules     any   `yaml:"rules"`
			Proxies   []any `yaml:"proxies"`
			Providers any   `yaml:"proxy-providers"`
		}
		if yaml.Unmarshal(b, &file) != nil {
			return failed("format", 0)
		}
		if len(file.Proxies) == 0 {
			if file.Providers != nil {
				return failed("providers", 0)
			}
			return failed("noProxies", 0)
		}
		if rules, ok := file.Rules.([]any); ok {
			for _, item := range rules {
				line, _ := item.(string)
				lines = append(lines, line) // Normalize counts non-string entries as skipped.
			}
		} else if file.Rules != nil {
			lines = append(lines, "")
		}
		for _, r := range file.Proxies {
			m, _ := r.(Map)
			add(m)
		}
	} else {
		section := ""
		for _, line := range strings.Split(string(b), "\n") {
			l := strings.TrimSpace(line)
			if l == "" || strings.HasPrefix(l, "#") {
				continue
			}
			if len(l) > MaxNode {
				result.Skipped++
				continue
			}
			if strings.HasPrefix(l, "[") && strings.HasSuffix(l, "]") {
				section = strings.ToLower(l)
				continue
			}
			switch section {
			case "[rule]", "[rules]":
				lines = append(lines, l)
			case "[proxy]":
				add(readSR(l))
			case "":
				add(uri(l))
			}
		}
	}
	if len(result.Nodes) == 0 {
		result.Nodes = []Node{}
		result.Rules = []byte("[]")
		switch {
		case result.Blocked > 0:
			result.Failure = "tls"
		case result.Unsupported > 0:
			result.Failure = "transport"
		case result.Skipped > 0 && (bytes.Contains(b, []byte("://")) || yamlKeys.Match(b) || bytes.Contains(bytes.ToLower(b), []byte("[proxy]"))):
			result.Failure = "filtered"
		default:
			result.Failure = "format"
		}
		return
	}
	result.Rules, result.RuleCount, result.SkippedRules = Normalize(lines)
	return
}

func ImportJSON(b []byte) []byte {
	data, err := json.Marshal(Parse(b))
	if err != nil || len(data) > 10<<20 {
		data, _ = json.Marshal(failed("limit", 0))
	}
	return data
}
