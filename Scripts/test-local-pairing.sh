#!/bin/bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Compile the actual socket checks for Darwin. Only UIKit and the native
# registration entry point are replaced in this host test.
cat > "$work/main.swift" <<'SWIFT'
class UIApplication {
    static let shared = UIApplication()
    var isProtectedDataAvailable = true
}
var validator: (@convention(c) (Int32) -> Int32)?
func skyphone_pairing_validator(_ check: (@convention(c) (Int32) -> Int32)?) { validator = check }
SWIFT
sed '/^import DeviceHubFFI/d; /^import UIKit/d' Examples/CellUseDemo/LocalPairing.swift >> "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
@main struct Test { @MainActor static func main() {
LocalPairing.allow(false)
precondition(validator == nil)
UIApplication.shared.isProtectedDataAvailable = false
LocalPairing.allow(true)
precondition(validator == nil)
UIApplication.shared.isProtectedDataAvailable = true
LocalPairing.allow(true)
precondition(validator?(-1) == 0)
for address in ["127.0.0.1", "192.0.2.10", "::1", "::ffff:127.0.0.1", "2001:db8::1"] {
    var hints = addrinfo()
    hints.ai_flags = AI_NUMERICHOST
    hints.ai_socktype = SOCK_DGRAM
    var result:UnsafeMutablePointer<addrinfo>?
    precondition(getaddrinfo(address, "9", &hints, &result) == 0)
    defer { freeaddrinfo(result) }
    let entry = result!.pointee
    let fd = socket(entry.ai_family, SOCK_DGRAM, 0)
    defer { close(fd) }
    // No datagrams are sent. The kernel only selects a source address.
    let local = address.contains("127.0.0.1") || address == "::1"
    if connect(fd, entry.ai_addr, entry.ai_addrlen) != 0 { precondition(!local) }
    precondition(validator?(fd) == (local ? 1 : 0),address)
}
LocalPairing.allow(false)
precondition(validator == nil)
print("Local addresses, mapped IPv4, nonlocal endpoints, lock and disarm passed")
}}
SWIFT
if [[ $(uname -s) == Linux ]]; then
    sed -e 's/^import Darwin$/import Glibc/' -e 's/SOCK_DGRAM/Int32(SOCK_DGRAM.rawValue)/g' \
        "$work/main.swift" > "$work/linux.swift"
    swiftc -parse-as-library "$work/linux.swift" -o "$work/test"
else
    swiftc -parse-as-library "$work/main.swift" -o "$work/test"
fi
"$work/test"
