#!/bin/bash
# Test the generated native and Swift paths with synthetic peer metadata.
set -euo pipefail
cd "$(dirname "$0")/../.build/devicehub"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
model=Rust/DeviceHubFFI/src/model.rs
sources=Packages/DeviceHubKit/Sources
boundary="$sources/DeviceHubTransport/NativeSessionBoundary.swift"
grep -Fq 'display_name: peer_display_name(&peer.peer.name).to_owned(),' "$model"
{
    echo "struct ValidationError; impl ValidationError { fn new(_: &'static str) -> Self { Self } }"
    sed -n '/^const MAX_DISPLAY_NAME_BYTES:/p; /^fn peer_display_name(/,/^}/p; /^fn require_owned_text(/,/^}/p' "$model"
    cat <<'RUST'
fn main() {
    for name in ["Alex 👩‍💻", "Family 👨‍👩‍👧", "iPhone\u{200f}", "小明的手机", &"📱".repeat(64)] {
        assert_eq!(peer_display_name(name), name);
    }
    for name in ["", " iPhone", "iPhone ", "A\0B", "A\nB", &"📱".repeat(65)] {
        assert_eq!(peer_display_name(name), "iPhone");
        assert!(require_owned_text(name, 256, "identifier").is_err());
    }
}
RUST
} > "$tmp/check.rs"
rustc "$tmp/check.rs" -o "$tmp/check"
"$tmp/check"
{
    cat <<'SWIFT'
import Foundation
public struct DeviceID: Equatable, Sendable { let rawValue: String }
public enum NativePairingCompletion: Sendable { case provisional }
enum NativeSessionContractError: Error { case invalidKeyMaterial, invalidText }
enum PairingPersistenceError: Error {
    enum TextField { case displayName, peerIdentifier }
    case invalidText(TextField)
}
SWIFT
    sed -n '/^public struct NativeTargetPairingRecord:/,/^}/p; /^public struct NativeVerifiedPeer:/,/^}/p; /^enum NativeSessionValidation {/,/^}/p' "$boundary"
    sed -n '/^enum PairingTextValidation {/,/^}/p' "$sources/DeviceHubPersistence/PairingIdentifiers.swift"
    cat <<'SWIFT'
func peer(_ name: String, identifier: String = "peer") throws -> NativeVerifiedPeer {
    try NativeVerifiedPeer(deviceID: DeviceID(rawValue: "test"), accountIdentifier: "account",
        peerIdentifier: identifier, peerPublicKey: Data(repeating: 1, count: 32),
        peerAlternateIRK: Data(repeating: 1, count: 16), displayName: name, productType: "iPhone")
}
func accepts(_ value: String, _ field: PairingPersistenceError.TextField) -> Bool {
    do {
        try PairingTextValidation.require(value, field: field, maximumUTF8Length: 256)
        return true
    } catch { return false }
}
for name in ["iPhone", "Alex’s iPhone", "小明的手机", "هاتف", "Alex 👩‍💻", "Family 👨‍👩‍👧",
             "iPhone\u{200f}", "iPhone\u{200b}", String(repeating: "📱", count: 64)] {
    let record = try peer(name)
    precondition(record.displayName.utf8.elementsEqual(name.utf8))
    precondition(accepts(record.displayName, .displayName))
}
for name in ["", " iPhone", "iPhone ", "A\0B", "A\nB", String(repeating: "📱", count: 65)] {
    precondition((try? peer(name)) == nil && !accepts(name, .displayName))
}
for identifier in ["peer\u{200d}", "peer\u{200f}", "peer\0"] {
    precondition((try? peer("iPhone", identifier: identifier)) == nil)
    precondition(!accepts(identifier, .peerIdentifier))
}
print("Rust fallback, Swift peer decoding, persistence and strict identifiers passed")
SWIFT
} > "$tmp/main.swift"
swift "$tmp/main.swift"
