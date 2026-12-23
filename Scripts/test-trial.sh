#!/usr/bin/env bash
# Run against deterministic fixtures without an iPhone or a live session.
set -euo pipefail
cd "$(dirname "$0")/.."
export RUSTUP_TOOLCHAIN=1.95.0
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failed=0
check() {
    local suite="$1"
    shift
    local log="$work/$suite.log"
    if "$@" >"$log" 2>&1; then
        echo "PASS $suite"
        tail -5 "$log"
    else
        echo "FAIL $suite"
        grep -Ei 'error:|failed|fatal|precondition|not found|no such file' "$log" | head -12 || true
        tail -8 "$log"
        failed=1
    fi
}
check swift-sdk swift test --scratch-path "$work/sdk"
# Run the same portable core that the Linux target uses.
mkdir -p "$work/Core/Sources" "$work/Core/Tests"
cp -R Runtime/Sources/PhoneProbeCore "$work/Core/Sources/"
cp -R Runtime/Tests/PhoneProbeCoreTests "$work/Core/Tests/"
sed '/^#if os(macOS)/,$d' Runtime/Package.swift > "$work/Core/Package.swift"
check swift-core swift test --package-path "$work/Core"
for suite in shadowrocket vpn-continuity vpn-reachability setup-recovery reconnect \
             pairing-background pairing-lease pairing-label local-pairing login \
             diagnostics sharing-attempt call-recovery audio live renderer spoken-replies \
             cellular-startup glide native-callbacks ddi-prefetch pair-setup pairing-names \
             landscape check-rejection cellular-restart launch-worker; do
    check "$suite" bash "Scripts/test-$suite.sh"
done
exit "$failed"
