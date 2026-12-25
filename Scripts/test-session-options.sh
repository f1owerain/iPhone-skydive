#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -swift-version 6 -parse-as-library \
  Examples/CellUseDemo/SessionPrompt.swift Examples/CellUseDemo/SkydiveLaunch.swift \
  Examples/CellUseDemo/SessionCheck.swift Tests/SessionOptions/SessionOptionsTests.swift -o "$tmp/check"
"$tmp/check"
if [[ $(uname -s) == Darwin ]]; then
    bash Scripts/test-audio.sh
    bash Scripts/test-live.sh
fi
