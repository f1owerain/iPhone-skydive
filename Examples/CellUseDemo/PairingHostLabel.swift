// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import Foundation
import Network

enum PairingHostLabel {
    static let base = "Skydive"
    private static let letters = Array("ABCDEFGHJKLMNPQRSTUVWXYZ")
    private static let key = "skyphone.pairingLabel"

    // DeviceHub advertises the controller UUID as the service instance.
    // Settings shows the TXT display name instead. Ignore our own cached rows.
    static func choose(ownService: String, hosts: [(service: String, name: String)],
                       defaults: UserDefaults = .standard) -> String {
        let taken = Set(hosts.compactMap { host in
            host.service.caseInsensitiveCompare(ownService) == .orderedSame ? nil : host.name.uppercased()
        })
        guard taken.contains(base.uppercased()) else { return base }
        if let suffix = defaults.string(forKey: key), suffix.count == 3,
           suffix.allSatisfy({ letters.contains($0) }),
           !taken.contains("\(base) \(suffix)".uppercased()) {
            return "\(base) \(suffix)"
        }
        // Untrusted Bonjour input must never force an unbounded retry loop.
        for _ in 0..<16 {
            let suffix = String((0..<3).map { _ in letters.randomElement()! })
            let label = "\(base) \(suffix)"
            if !taken.contains(label.uppercased()) {
                defaults.set(suffix, forKey: key)
                return label
            }
        }
        return base
    }

    static func browse() -> NWBrowser {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjourWithTXTRecord(
            type: "_remotepairing-pairable-host._tcp", domain: "local."), using: parameters)
        browser.start(queue: .main)
        return browser
    }

    static func hosts(in browser: NWBrowser?) -> [(service: String, name: String)] {
        guard let browser, case .ready = browser.state else { return [] }
        return browser.browseResults.compactMap { host(endpoint: $0.endpoint, metadata: $0.metadata) }
    }

    static func host(endpoint: NWEndpoint, metadata: NWBrowser.Result.Metadata) -> (service: String, name: String)? {
        guard case let .service(service, _, _, _) = endpoint,
              case let .bonjour(record) = metadata,
              let name = record["name"] else { return nil }
        return (service, name)
    }
}
