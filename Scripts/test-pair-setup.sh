#!/bin/bash
# Exercise the pinned Swift wire sanitizer and error type with no device state.
set -euo pipefail
cd "$(dirname "$0")/.."
transport=.build/devicehub/Packages/DeviceHubKit/Sources/DeviceHubTransport
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
{
    echo 'import Foundation'
    sed -n '/^public struct NativeSessionFailure:/,/^}/p' "$transport/NativeSessionBoundary.swift"
    sed -n '/^public struct PairSetupFailure:/,/^}/p' "$transport/PairingOperation.swift"
    cat <<'SWIFT'
for stage in ["pair_setup", "pair_setup_sent", "pair_setup_received", "pair_setup_identity", "pair_setup_saving"] {
    for reason in ["auth","closed","socket","response","peer","storage","timeout","failed"] {
        let wire = NativeSessionFailure(code:"pair_setup_" + reason, stage:stage, retryable:false)
        let detail = PairSetupFailure(wire)
        precondition(detail?.reason.rawValue == reason && detail?.stage.rawValue == stage)
    }
}
for (code, stage) in [("pair_setup_private", "pair_setup_sent"), ("pair_setup_auth", "private"),
                      ("pair_verify_failed", "pair_verify"), ("pair_setup_timeout", "pair_verify")] {
    precondition(PairSetupFailure(NativeSessionFailure(code:code, stage:stage, retryable:false)) == nil)
}
for (commit, ack, reason) in [(false,false,"provisionalWrite"), (true,false,"commitWrite"),
                              (false,true,"provisionalAck"), (true,true,"commitAck")] {
    let detail = PairSetupFailure.persistence(committing:commit, ack:ack)
    precondition(detail.needsSaveRecovery && detail.reason.rawValue == reason && detail.stage == .saving)
    precondition(PairSetupFailure(NativeSessionFailure(code:"pair_setup_" + reason, stage:"pair_setup_saving", retryable:false)) == nil)
}
precondition(PairSetupFailure(NativeSessionFailure(code:"pair_setup_storage", stage:"pair_setup_saving", retryable:false))?.needsSaveRecovery == true)
for category in ["record", "provisionalBridge", "commitBridge", "saveDeadline"] {
    let detail = PairSetupFailure(NativeSessionFailure(code:"pair_setup_" + category, stage:"pair_setup_saving", retryable:false))
    precondition(detail?.reason.rawValue == category && detail?.needsSaveRecovery == (category != "record"))
}
precondition(!PairSetupFailure.incomplete.needsSaveRecovery)
precondition(PairSetupFailure.incomplete.reason == .incomplete)
print("Pair setup categories and unknown-value filtering passed")
SWIFT
} > "$tmp/main.swift"
swift "$tmp/main.swift"

# Exercise the generated implementation with a failing store and native channel.
{
    sed -n '/^import Foundation/,/^for stage in /{ /^for stage in /!p; }' "$tmp/main.swift"
    cat <<'SWIFT'
import Security
typealias TargetPairingRecord = Int
typealias NativePersistenceRequestID = Int
enum DeviceHubError: Error { case secureConnectionFailed }
enum Outcome { case succeeded, failed }
final class Channel {
    var outcomes: [Outcome] = []
    var loseAck = false
    func completePersistence(_ id: Int, outcome: Outcome) async throws {
        precondition(id == 7)
        outcomes.append(outcome)
        if loseAck { throw DeviceHubError.secureConnectionFailed }
    }
}
struct Probe {
    let nativeSession: Channel?
SWIFT
    driver=.build/devicehub/Packages/DeviceHubKit/Sources/DeviceHubPersistence/KeychainDriver.swift
    sed -n '/^public enum KeychainOperation:/,/^}/p; /^public enum KeychainDriverError:/,/^}/p' "$driver"
    sed -n '/^    private func persist(/,/^    }$/p' "$transport/PairingOperation.swift"
    cat <<'SWIFT'
    static func check() async {
        for committing in [false,true] {
            for (status, failures, attempts) in [(errSecNotAvailable,1,2), (errSecNotAvailable,2,2),
                                                  (errSecItemNotFound,1,1), (errSecAuthFailed,1,1)] {
                let channel = Channel()
                var calls = 0
                do {
                    let value = try await Probe(nativeSession:channel).persist(requestID:7, committing:committing) {
                        calls += 1
                        if calls <= failures { throw KeychainDriverError.osStatus(operation:.update,status:status) }
                        return 42
                    }
                    precondition(value == 42 && attempts > failures && channel.outcomes == [.succeeded])
                } catch let detail as PairSetupFailure {
                    precondition(attempts <= failures && channel.outcomes == [.failed])
                    precondition(detail.reason == (committing ? .commitWrite : .provisionalWrite))
                } catch { fatalError("Unexpected retry result") }
                precondition(calls == attempts)
            }
            for loseAck in [false,true] {
                for writeFailed in [false,true] {
                    let channel = Channel()
                    channel.loseAck = loseAck
                    do {
                        let value = try await Probe(nativeSession:channel).persist(requestID:7, committing:committing) {
                            if writeFailed { throw DeviceHubError.secureConnectionFailed }
                            return 42
                        }
                        precondition(!writeFailed && !loseAck && value == 42)
                    } catch let detail as PairSetupFailure {
                        precondition(writeFailed || loseAck)
                        let expected = PairSetupFailure.persistence(committing:committing, ack:!writeFailed)
                        precondition(detail.reason == expected.reason)
                    } catch { fatalError("Lost the persistence failure category") }
                    precondition(channel.outcomes == [writeFailed ? .failed : .succeeded])
                }
            }
        }
    }
}
await Probe.check()
print("Pairing persistence and single acknowledgement checks passed")
SWIFT
} > "$tmp/persist.swift"
swift "$tmp/persist.swift"
