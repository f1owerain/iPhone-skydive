import CryptoKit
import Foundation

/// Public cryptex files only. Call fetch after the user chooses to download
/// while still on their existing VPN. Device preparation has separate consent.
enum DDIPrefetch {
    struct Asset: Sendable {
        let name: String
        let size: Int
        let digest: String

        func valid(_ data: Data) -> Bool {
            data.count == size && SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == digest
        }

        func cached(in directory: URL) -> Bool {
            let url = directory.appendingPathComponent(digest)
            guard let info = try? url.resourceValues(forKeys: [.fileSizeKey]),
                  info.fileSize == size, let data = try? Data(contentsOf: url) else { return false }
            return valid(data)
        }
    }

    // Scripts/test-ddi-prefetch.sh compares both lists to Patches/phone-ddi.rs.
    static let roots = [
        URL(string: "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/69c05aa371c3b85178bd293eea030a4bfb40b847/PersonalizedImages/Xcode_iOS_DDI_Cryptex")!,
        URL(string: "https://cdn.jsdelivr.net/gh/doronz88/DeveloperDiskImage@69c05aa371c3b85178bd293eea030a4bfb40b847/PersonalizedImages/Xcode_iOS_DDI_Cryptex")!,
    ]
    static let assets = [
        Asset(name: "BuildManifest.plist", size: 804097, digest: "82dfaea6380c3c4e4c9f2d367b0f8524d3ccf3669ad5ce7d4a4f84b9daed61cb"),
        Asset(name: "Image.dmg.trustcache", size: 1983, digest: "d679b8aba65c3b38a0effb50c6e64865bcf83501bf614e212bd1343731b540ba"),
        Asset(name: "Image.dmg.cryptex_info", size: 428, digest: "d4cc2a0ac05e7df055e508a121188f046e0c811fb51df3196b47fa6d27631dfc"),
        Asset(name: "Image.dmg.root_hash", size: 229, digest: "757685da3dbc0d572682359ae9fb6ddcc53bf46f9af178359d55a03c6d40f500"),
        Asset(name: "Image.dmg", size: 19717632, digest: "e4b0de4bdf85edaacd01da60813e19aace08c727acb4ceb0e5309c7a3d2d8cea"),
    ]
    static var directory: URL {
        URL.cachesDirectory.appendingPathComponent("SkyPhoneDDI", isDirectory: true)
    }

    static func isCached() async -> Bool {
        assets.allSatisfy { $0.cached(in: directory) }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func fetch(in directory: URL = directory) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 60
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        try await populate(assets, in: directory) { url, size in
            let request = URLRequest(url: url, timeoutInterval: size > 1_000_000 ? 60 : 12)
            let (temp, response) = try await session.download(for: request)
            defer { try? FileManager.default.removeItem(at: temp) }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize == size else {
                throw URLError(.badServerResponse)
            }
            return try Data(contentsOf: temp)
        }
    }

    static func populate(_ files: [Asset], in directory: URL,
                         load: (URL, Int) async throws -> Data) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var preferred = 0
        for file in files {
            try Task.checkCancellation()
            if file.cached(in: directory) { continue }
            for attempt in roots.indices {
                let data: Data
                do {
                    data = try await load(roots[preferred].appendingPathComponent(file.name), file.size)
                    guard file.valid(data) else { throw URLError(.cannotDecodeContentData) }
                } catch {
                    try Task.checkCancellation()
                    guard attempt + 1 < roots.count else { throw error }
                    preferred = (preferred + 1) % roots.count
                    continue
                }
                try Task.checkCancellation()
                try data.write(to: directory.appendingPathComponent(file.digest), options: .atomic)
                break
            }
        }
    }
}
