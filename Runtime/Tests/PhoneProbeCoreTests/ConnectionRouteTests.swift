// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import Testing
@testable import PhoneProbeCore

@Test func vpnPeerAcceptsHostOrHostCIDR() throws {
    let route = try ConnectionRoute(mode: .localVPN, peer: " 10.7.0.1/32\n")
    #expect(route.peerBytes == [10, 7, 0, 1])
    #expect(route.peerHost == "10.7.0.1")
    #expect(route.port(advertised: 54321) == 49152)
    let advertised = try ConnectionRoute(mode: .vpnAdvertisedPort, peer: "10.7.0.1")
    #expect(advertised.port(advertised: 54321) == 54321)
}

@Test(arguments: ["", "10.7.0.1/24", "10.7.0.1/", "10.7.0.1/32/32", "10.7.0.256",
    "127.0.0.1", "0.0.0.0", "224.0.0.1", "8.8.8.8", "10.7.0", "010.7.0.1", "10.7.0.-1", "localhost"])
func vpnPeerRejectsAmbiguousOrNonPrivateDestinations(_ input: String) {
    #expect(throws: ConnectionRoute.ValidationError.self) { try ConnectionRoute(mode: .localVPN, peer: input) }
}

@Test func directRouteDoesNotDependOnVPNConfiguration() throws {
    let route = try ConnectionRoute(mode: .direct, peer: "")
    #expect(route.peerBytes.isEmpty)
    #expect(route.port(advertised: 54321) == 54321)
}

@Test func automaticRouteDoesNotTreatATunnelAsEvidence() {
    #expect(ConnectionRoute.Mode.automatic(reflected: true) == .vpnAdvertisedPort)
    #expect(ConnectionRoute.Mode.automatic(reflected: false) == .direct)
}

@Test func directSelectionRequiresActualLocalUnicast() {
    let mine: [UInt8] = [192, 168, 5, 3]
    #expect(LocalServiceAddress.matches(mine, scope: 0, local: mine, interface: 4))
    #expect(!LocalServiceAddress.matches(mine, scope: 0, local: [192,168,5,4], interface: 4))
    #expect(!LocalServiceAddress.matches(mine, scope: 1, local: mine, interface: 4))
    for invalid: [UInt8] in [[127,0,0,1], [224,0,0,1], [0,0,0,0], [], [10,0,1]] {
        #expect(!LocalServiceAddress.matches(invalid, scope: 0, local: invalid, interface: 2))
    }
}

@Test func ipv6RequiresTheActualLinkZone() {
    var address: [UInt8] = [0xfe,0x80,0,0,0,0,0,0,0,0,0,0,0,0,0,3]
    var local = address
    local[3] = 8
    #expect(LocalServiceAddress.matches(address, scope: 8, local: local, interface: 8))
    #expect(!LocalServiceAddress.matches(address, scope: 7, local: local, interface: 8))
    #expect(!LocalServiceAddress.matches(address, scope: 0, local: local, interface: 8))
    address[3] = 7
    #expect(!LocalServiceAddress.matches(address, scope: 8, local: local, interface: 8))
}
