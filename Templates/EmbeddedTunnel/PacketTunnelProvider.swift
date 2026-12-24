// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import CellUseEmbeddedTunnel
import CellUseTunnel
import Foundation
import Network

final class PacketTunnelProvider: CellUsePacketTunnelProvider, @unchecked Sendable {
    #if SKYDIVE_PROXY_EXTENSION
    private var monitor: NWPathMonitor?

    override func prepareInternet(_ launch: TunnelLaunch) throws -> UInt64 {
        let token = launch.node.withUnsafeBytes { raw in
            launch.credential.withCString { credential in
                launch.rules.withUnsafeBytes { rules in
                    SkyProxyStart(raw.baseAddress, Int32(raw.count), Int32(launch.port), credential,
                                  launch.policy.flags, rules.baseAddress, Int32(rules.count))
                }
            }
        }
        guard token != 0 else { throw TunnelError.connectionStopped }
        guard launch.policy.resetOnChange else { return token }
        let monitor = NWPathMonitor()
        let previous = PreviousPath()
        monitor.pathUpdateHandler = { path in
            let next = path.status != .satisfied ? 0 : path.usesInterfaceType(.wifi) ? 1 :
                path.usesInterfaceType(.cellular) ? 2 : 3
            if let old = previous.value, old != next { SkyProxyPathChanged(token) }
            previous.value = next
        }
        monitor.start(queue: DispatchQueue(label: "dev.celluse.underlying-path"))
        self.monitor = monitor
        return token
    }

    override func closeInternet(_ engine: UInt64) {
        monitor?.cancel()
        monitor = nil
        SkyProxyStop(engine)
    }

    override func sendInternet(_ packet: Data, engine: UInt64) {
        packet.withUnsafeBytes { SkyProxyInput(engine, $0.baseAddress, Int32($0.count)) }
    }

    override func receiveInternet(_ engine: UInt64, into buffer: inout [UInt8]) -> Int {
        buffer.withUnsafeMutableBytes { Int(SkyProxyRead(engine, $0.baseAddress, Int32($0.count))) }
    }
    #endif
}

// Accessed only on the monitor's serial callback queue.
private final class PreviousPath: @unchecked Sendable { var value: Int? }
