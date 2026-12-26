#!/usr/bin/env bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation

let bad = LineReview(winner: -1, results: ["name", "name", "trust", "timeout", "cancelled", ""])
precondition(bad.checked == 4 && bad.verifiedIndex == nil)
precondition(bad.explanation.contains("域名不匹配 2") && bad.explanation.contains("超时 1"))
precondition(!bad.explanation.contains("已通过检查"))
precondition(LineReview(winner: 1, results: ["ok"]).verifiedIndex == nil)
precondition(LineReview(winner: 0, results: ["trust"]).verifiedIndex == nil)
let ok = try JSONDecoder().decode(LineReview.self, from: Data(#"{"winner":1,"results":["name","ok"]}"#.utf8))
precondition(ok.verifiedIndex == 1 && ok.explanation.contains("尚未使用节点密码"))
for command in ["click", "drag", "scroll", "text", "press", "open", "launch", "unknown"] {
    precondition(PictureResponse.parse(["type":"computer." + command, "text":"sample"]) == .reject)
}
precondition(PictureResponse.parse(["type":"computer.ink", "tool":"text1", "text":"提示"]) == .words("提示"))
precondition(PictureResponse.parse(["type":"computer.ink", "tool":"text1"]) == .reject)
precondition(PictureResponse.parse(["type":"computer.hangup"]) == .end)
print("Verified 127 line classification and read-only picture response policy")
SWIFT
swiftc -swift-version 6 Examples/SharedBrand/SessionNote.swift Examples/CellUseDemo/{LineReview,PictureGuide}.swift "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
swiftc -swift-version 6 -parse-as-library -DLINE_REVIEW_TESTS Examples/CellUseDemo/LineReview.swift Scripts/test-subscription-review.swift -o "$tmp/subscription"
"$tmp/subscription"
