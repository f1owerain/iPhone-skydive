#!/bin/bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation
import Network
let suite = "Skydive.LabelTest." + UUID().uuidString
let defaults = UserDefaults(suiteName:suite)!
defer { defaults.removePersistentDomain(forName:suite) }
let own = UUID().uuidString
let other = UUID().uuidString
let key = "skyphone.pairingLabel"
let endpoint = NWEndpoint.service(name: other, type: "_remotepairing-pairable-host._tcp",
                                  domain: "local.", interface: nil)
let txt = NWTXTRecord(["name": "Skydive", "identifier": other])
let parsed = PairingHostLabel.host(endpoint: endpoint, metadata: .bonjour(NWTXTRecord(txt.data)))
precondition(parsed?.service == other && parsed?.name == "Skydive")
precondition(PairingHostLabel.host(endpoint: endpoint, metadata: .none) == nil)
precondition(PairingHostLabel.host(endpoint: endpoint, metadata: .bonjour(NWTXTRecord(["model":"Mac"]))) == nil)
precondition(PairingHostLabel.hosts(in: nil).isEmpty)
@MainActor func label(_ hosts: [(String, String)]) -> String {
    PairingHostLabel.choose(ownService: own, hosts: hosts, defaults: defaults)
}
precondition(label([]) == "Skydive" && defaults.string(forKey:key) == nil)
defaults.set("SQZ", forKey:key)
precondition(label([]) == "Skydive")
precondition(label([(own.lowercased(), "Skydive"), (other, "Skydive SQZ"), (other, "Mac")]) == "Skydive")
precondition(label([(own, "Skydive"), (other, "skydive")]) == "Skydive SQZ")
let hosts = [(other, "Skydive"), (UUID().uuidString, "Skydive SQZ")]
let replacement = label(hosts)
precondition(replacement != "Skydive SQZ" && replacement != "Skydive")
precondition(label(hosts) == replacement)
precondition(label([]) == "Skydive")
for invalid in ["", "ABCDEF", "123", "a b", "aab", "A😀B", "I0O", "John’s iPhone"] {
    defaults.set(invalid,forKey:key)
    let resolved = label(hosts)
    precondition(resolved.wholeMatch(of:/Skydive [A-HJ-NP-Z]{3}/) != nil)
    precondition(resolved == label(hosts))
}
print("Plain name, own rows, unrelated hosts, simultaneous collisions, suffix reuse and reset passed")
SWIFT
swiftc -swift-version 6 Examples/CellUseDemo/PairingHostLabel.swift "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
