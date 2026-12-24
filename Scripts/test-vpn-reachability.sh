#!/bin/bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Keep the actual retry and model logic. Replace network I/O and the iOS
# controller only in this throwaway fixture, never in the app target.
cat > "$tmp/check.swift" <<'SWIFT'
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Observation
actor Network {
    static let shared = Network()
    private var replies: [ChatGPTReachability.Result] = []
    func load(_ values: [ChatGPTReachability.Result]) { replies = values }
    func probe() -> ChatGPTReachability.Result {
        precondition(!replies.isEmpty)
        return replies.removeFirst()
    }
}
SWIFT
sed -n '/^enum ChatGPTReachability/,$p' Examples/CellUseDemo/SessionConnection.swift |
  sed '/^    static func check() async -> Result {/,/^    }$/c\
    static func check() async -> Result { await Network.shared.probe() }
' >> "$tmp/check.swift"
grep -Fq 'await Network.shared.probe()' "$tmp/check.swift"
if grep -Fq 'URLSession(configuration:' "$tmp/check.swift"; then echo 'Live network code in test' >&2; exit 1; fi
cat >> "$tmp/check.swift" <<'SWIFT'
@MainActor @Observable final class Model {
SWIFT
sed -n '/^    private(set) var checkingVPN/,/^    \/\/ Direct means/{ /Direct means/!p; }' Examples/CellUseDemo/ProbeModel.swift >> "$tmp/check.swift"
cat >> "$tmp/check.swift" <<'SWIFT'
    func settle() async { await connectivityCheck?.value }
}
@main struct Main {
    @MainActor static func main() async throws {
        let net = Network.shared
        let model = Model()
        // No VPN or phone session is required for this independent HTTPS check.
        await net.load([.unreachable,.unreachable])
        model.checkVPNReachability()
        await model.settle()
        precondition(model.chatGPTUnreachable && !model.checkingVPN)
        await net.load([.unreachable,.reachable])
        model.checkVPNReachability()
        await model.settle()
        precondition(!model.chatGPTUnreachable && model.chatGPTReachability == .reachable)
        await net.load([.unknown])
        model.checkVPNReachability()
        await model.settle()
        precondition(!model.chatGPTUnreachable && model.chatGPTReachability == .unknown)
        await net.load([.unreachable])
        model.checkVPNReachability()
        try await Task.sleep(for:.milliseconds(30))
        model.clearVPNWarning()
        await model.settle()
        precondition(!model.chatGPTUnreachable && !model.checkingVPN)
        await net.load([.unreachable, .reachable])
        model.checkVPNReachability()
        try await Task.sleep(for:.milliseconds(30))
        model.checkVPNReachability()
        await model.settle()
        precondition(model.chatGPTReachability == .reachable && !model.checkingVPN)
        print("Independent HTTPS probe, transient recovery, cancellation and stale-result checks passed")
    }
}
SWIFT
swiftc -swift-version 6 -parse-as-library "$tmp/check.swift" -o "$tmp/check"
"$tmp/check"
