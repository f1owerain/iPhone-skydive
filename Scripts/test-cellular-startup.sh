#!/bin/bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
src=Examples/CellUseDemo
# Type-check the real monitor on Darwin and exercise its decision table on every host.
if [[ $(uname -s) == Darwin ]]; then
    swiftc -swift-version 6 -typecheck "$src/CellularStartup.swift"
fi
sed -e '/^import Network$/d' -e '/^        static func sample()/,/^        }$/d' \
    "$src/CellularStartup.swift" > "$tmp/main.swift"
cat >> "$tmp/main.swift" <<'SWIFT'
typealias Path = CellularStartup.Path
precondition(Path(wifi:true,cellular:true) == .wifi)
precondition(Path(wifi:true,cellular:false) == .wifi)
precondition(Path(wifi:false,cellular:true) == .cellular)
precondition(Path(wifi:false,cellular:false) == .offline)
precondition(Path(wifi:nil,cellular:true) == .unknown)
precondition(Path(wifi:false,cellular:nil) == .unknown)
precondition(Path(wifi:nil,cellular:nil) == .unknown)
print("Wi-Fi, cellular, offline and unconfirmed interface snapshots passed")
SWIFT
swiftc -swift-version 6 "$tmp/main.swift" -o "$tmp/test"
"$tmp/test"
if grep -Eq '飞行模式|cellularStep|CellularStartup\.eligible' "$src/GlideHome.swift" "$src/CellularStartup.swift"; then
    echo "Unexpected manual radio switch in cellular flow" >&2
    exit 1
fi
grep -q 'try await model.restorePhone()' "$src/GlideHome.swift"
grep -q 'await model.allowCellularRestart(on: interfaces)' "$src/GlideHome.swift"
grep -q 'let monitor = NWPathMonitor()' "$src/PhoneSetup.swift"
