#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -swift-version 6 -parse-as-library \
  Examples/CellUseDemo/SessionPrompt.swift Examples/CellUseDemo/SkydiveLaunch.swift \
  Tests/SessionOptions/SessionOptionsTests.swift -o "$tmp/check"
"$tmp/check"
