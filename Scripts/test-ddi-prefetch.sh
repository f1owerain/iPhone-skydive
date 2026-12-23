#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
python3 - <<'PY'
import pathlib, re
native = pathlib.Path("Patches/phone-ddi.rs").read_text()
swift = pathlib.Path("Examples/CellUseDemo/DDIPrefetch.swift").read_text()
files = re.findall(r'"([\w.]+)",\s+(\d+),\s+"([a-f0-9]{64})",',native.split('const FILES:')[1].split('];')[0])
roots = re.findall(r'"(https://[^"]+)"',native.split('const ROOTS:')[1].split('];')[0])
assert len(files) == 5 and files == re.findall(r'Asset\(name: "(.*?)", size: (\d+), digest: "(.*?)"\)',swift)
assert len(roots) == 2 and roots == re.findall(r'URL\(string: "(.*?)"\)',swift)
PY
cat > "$tmp/Tests.swift" <<'SWIFT'
import Foundation

@main struct Tests {
    static func main() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        if CommandLine.arguments.contains("--live") {
            let live = dir.appendingPathComponent("live")
            try await DDIPrefetch.fetch(in: live)
            precondition(DDIPrefetch.assets.count == 5 && DDIPrefetch.assets.allSatisfy { $0.cached(in: live) })
            print("Live DDI download verified")
        }
        try await run(dir)
        print("DDI prefetch checks passed")
    }

    static func run(_ dir: URL) async throws {
        let file = DDIPrefetch.Asset(name: "test", size: 3, digest: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let good = Data("abc".utf8)
        var hosts = [String]()
        try await DDIPrefetch.populate([file], in: dir) { url, _ in
            hosts.append(url.host!)
            if hosts.count == 1 { throw URLError(.timedOut) }
            return good
        }
        precondition(hosts == ["raw.githubusercontent.com", "cdn.jsdelivr.net"])
        try await DDIPrefetch.populate([file], in: dir) { _, _ in fatalError("cache not used") }
        let path = dir.appendingPathComponent(file.digest)
        try Data("bad".utf8).write(to: path)
        precondition(!file.cached(in: dir))
        do {
            try await DDIPrefetch.populate([file], in: dir) { _, _ in Data("bad".utf8) }
            fatalError("accepted corrupt mirror")
        } catch let e as URLError { precondition(e.code == .cannotDecodeContentData) }
        precondition(!file.cached(in: dir))
        try await DDIPrefetch.populate([file], in: dir) { _, _ in good }
        precondition(file.cached(in: dir))
        try FileManager.default.removeItem(at: path)
        do {
            try await DDIPrefetch.populate([file], in: dir) { _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return good
            }
            fatalError("continued after cancellation")
        } catch is CancellationError {}
        precondition(!file.cached(in: dir))
    }
}
SWIFT
swiftc -swift-version 6 -strict-concurrency=complete Examples/CellUseDemo/DDIPrefetch.swift "$tmp/Tests.swift" -o "$tmp/test"
"$tmp/test" "$@"
