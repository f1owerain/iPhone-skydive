#if canImport(Darwin)
import Foundation
import Darwin
import Testing
@testable import CellUseTunnel

struct ExistingLocalRouteTests {
    @Test func cancelledCheckCannotAdoptATunnel() async {
        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await ExistingLocalRoute.verify()
        }.value
        #expect(result == nil)
    }

    @Test func darwinSelectsSourceBeforeProbe() {
        let loopback = inet_addr("127.0.0.1")
        #expect(ExistingLocalRoute.selectedSource(for:loopback) == loopback)
    }

    @Test func tcpChecksLocalRoundTripOnAnotherAddress() async {
        let address = inet_addr("127.0.0.1")
        let route = ExistingLocalRoute.Route(index:if_nametoindex("lo0"), address:address)
        let passed = await ExistingLocalRoute.probeTCP(route, peer:address)
        #expect(passed)
        let mismatch = await ExistingLocalRoute.probeTCP(route, peer:inet_addr("127.0.0.2"))
        #expect(!mismatch)
    }

    @Test func ordinaryNetworkDoesNotQualify() async throws {
        guard ExistingLocalRoute.current() == nil else { return }
        let result = await ExistingLocalRoute.verify()
        #expect(result == nil)
    }
}
#endif
