#!/bin/bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
voice=Voice/Sources/SkyVoice
manifest="$voice/VoiceFiles.swift"
if [[ $(uname -s) == Linux ]]; then
    # Only the static manifest is used by these tests. The iOS downloader
    # requires CryptoKit and Apple URLSession APIs, and is not exercised here.
    sed '/^import CryptoKit/d; /public static let bytes =/q' "$manifest" > "$out/Manifest.swift"
    echo '}' >> "$out/Manifest.swift"
    manifest="$out/Manifest.swift"
    echo "Linux: policy, formatting and original file manifest only"
fi
swiftc "$voice"/{ReplyPolicy,SpokenText}.swift "$manifest" Tests/SpokenReplies/main.swift -o "$out/test"
"$out/test"
