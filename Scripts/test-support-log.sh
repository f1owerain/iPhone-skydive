#!/bin/bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -swift-version 6 -parse-as-library \
  Examples/CellUseDemo/SupportTrace.swift Examples/CellUseDemo/ReplyTrace.swift \
  Tests/SupportLog/LinuxDirectories.swift Tests/SupportLog/SupportLogTests.swift -o "$tmp/check"
"$tmp/check"
