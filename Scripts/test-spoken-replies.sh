#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm "$out/test" 2>/dev/null || true; rmdir "$out"' EXIT
swiftc Voice/Sources/SkyVoice/{ReplyPolicy,SpokenText,VoiceFiles}.swift Tests/SpokenReplies/main.swift -o "$out/test"
"$out/test"
