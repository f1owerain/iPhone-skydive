// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
/// A decision belongs only to one connect attempt and the interfaces seen then.
/// No provider names, addresses or device identifiers leave the controller.
package struct VPNRoutePolicy {
    private let approved: Set<UInt32>

    /// A freshly loaded profile can still be reasserting, and a retiring
    /// interface can outlive the VPN. Give an apparent conflict one bounded
    /// recheck. Never reuse an earlier user's decision for a later attempt.
    @MainActor
    package static func resolve(candidates: @MainActor () throws -> Set<UInt32>,
                        reuse: @MainActor () async throws -> Bool,
                        confirm: @MainActor () async -> Bool) async throws -> Self? {
        try Task.checkCancellation()
        if try await reuse() { return nil }
        if try !candidates().isEmpty {
            try await Task.sleep(for: .milliseconds(250))
            if try await reuse() { return nil }
        }
        return try await authorize(candidates(), confirm: confirm)
    }

    @MainActor
    static func authorize(_ candidates: Set<UInt32>,
                          confirm: @MainActor () async -> Bool) async throws -> Self {
        try Task.checkCancellation()
        if !candidates.isEmpty {
            guard await confirm() else { throw CancellationError() }
            try Task.checkCancellation()
        }
        return Self(approved: candidates)
    }

    package func permits(_ current: Set<UInt32>) -> Bool {
        current.isSubset(of: approved)
    }
}

/// A pending UI confirmation is valid only for the VPN interfaces seen on tap.
/// This value alone never causes a VPN to start.
public struct VPNChangeContext: Sendable {
    let indices: Set<UInt32>

    func permits(_ current: Set<UInt32>) -> Bool { current.isSubset(of: indices) }

    #if os(iOS)
    public var stillValid: Bool {
        guard let current = try? ExistingLocalRoute.activeTunnels() else { return false }
        return permits(current)
    }
    #endif
}
