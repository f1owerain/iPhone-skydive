#!/usr/bin/env bash
# Simulator only. Do not interact with a paired device or start a live session.
set -euo pipefail
cd "$(dirname "$0")/.."
udid=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
for runtime, devices in sorted(json.load(sys.stdin)["devices"].items(), reverse=True):
    if ".iOS-27-" in runtime:
        for dev in sorted(devices, key=lambda x: "Pro" not in x["name"]):
            if dev["name"].startswith("iPhone"):
                print(dev["udid"])
                sys.exit(0)
')
if [[ -z "$udid" ]]; then
    xcrun simctl list runtimes
    echo "No preinstalled iPhone iOS 27 simulator available"
    exit 1
fi
xcrun simctl list devices available | grep -F "$udid"
work=$(mktemp -d)
trap 'xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
destination="platform=iOS Simulator,id=$udid"
bundle=com.skyphone.rockettrial
xcrun simctl bootstatus "$udid" -b > "$work/boot.log" 2>&1 &
boot=$!
run_xcode() {
    local log="$work/$1.log"
    shift
    if ! xcodebuild "$@" > "$log" 2>&1; then
        grep -Ei 'error:|failed|not found|no such file|unable to|undefined symbol|Test Case' "$log" | tail -30 || true
        tail -10 "$log"
        return 1
    fi
    grep -E 'Test Case|Executed [0-9]+ tests|SUCCEEDED' "$log" | tail -15 || true
}
run_xcode simulator -project CellUseDemo.xcodeproj -scheme CellUseDemo -skipMacroValidation \
    -configuration Debug -destination "$destination" -derivedDataPath .build/DerivedData \
    ONLY_ACTIVE_ARCH=YES PROBE_BUNDLE_ID="$bundle" build
wait "$boot"
app=.build/DerivedData/Build/Products/Debug-iphonesimulator/CellUseDemo.app
xcrun simctl install "$udid" "$app"
installed=$(xcrun simctl get_app_container "$udid" "$bundle" app)
[[ $(plutil -extract CFBundleDisplayName raw "$installed/Info.plist") == Skydive ]]
echo "PASS installed Skydive display name"
cd Tests/DeveloperModeDiscovery
xcodegen generate
run_xcode phonechecks -project DiscoveryCheck.xcodeproj -scheme PhoneChecks \
    -destination "$destination" -parallel-testing-enabled NO \
    -only-testing:PhoneChecks/DiscoveryTests/testFirstRunBeforeVPN \
    -only-testing:PhoneChecks/DiscoveryTests/testVPNChoice \
    -only-testing:PhoneChecks/DiscoveryTests/testDiscoveryDenialOffersSettingsWithoutManualExpansion \
    -only-testing:PhoneChecks/DiscoveryTests/testMissingSettingRetriesAndShowsNetworkHelp \
    PROBE_BUNDLE_ID="$bundle" test
grep -Eq 'Executed 4 tests?, with 0 failures' "$work/phonechecks.log"
