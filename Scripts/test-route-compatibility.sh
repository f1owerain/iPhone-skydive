#!/usr/bin/env bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
# Deterministic host-side checks. No VPN, phone, account or model session is started.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 Scripts/check-shadowrocket.py
python3 Scripts/test-device-trust.py
if [[ $(uname -s) == Darwin ]]; then
    bash Scripts/test-connect-assistant.sh
    swift test --filter ExistingLocalRouteTests
fi
for suite in cellular-startup setup-recovery direct-route shadowrocket embedded-vpn vpn-reachability vpn-continuity path-recovery reconnect local-pairing; do
    printf '\n[%s]\n' "$suite"
    bash "Scripts/test-$suite.sh"
done
