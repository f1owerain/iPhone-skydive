// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
// Test-only support for the two Darwin Foundation URL conveniences missing from Swift 6.3 on Linux.
#if os(Linux)
import Foundation
extension URL {
    static var applicationSupportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }
    static var cachesDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }
}
#endif
