#!/bin/bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation

var early = SetupJourney.Handoff()
precondition(early.leave(waitingForPeer:false, starting:true) == .leftBeforeAdvertising)
precondition(early.leave(waitingForPeer:true) == nil)
precondition(early.resume(waitingForPeer:true, reachedPeer:false, expired:false) == .returnedBeforePeer)
precondition(early.offerHelp)
precondition(early.leave(waitingForPeer:true) == .leftForApproval)
precondition(early.resume(waitingForPeer:false, reachedPeer:true, expired:false) == .returnedAfterPeer)
precondition(!early.offerHelp)
var handoff = SetupJourney.Handoff()
precondition(handoff.leave(waitingForPeer:false) == nil)
precondition(handoff.resume(waitingForPeer:true, reachedPeer:false, expired:false) == nil)
precondition(!handoff.offerHelp)
precondition(handoff.leave(waitingForPeer:true) == .leftForApproval)
precondition(handoff.leave(waitingForPeer:true) == nil)
precondition(handoff.resume(waitingForPeer:true, reachedPeer:false, expired:false) == .returnedBeforePeer)
precondition(handoff.resume(waitingForPeer:true, reachedPeer:false, expired:false) == nil)
precondition(handoff.offerHelp)
precondition(handoff.leave(waitingForPeer:true) == .leftForApproval)
precondition(handoff.resume(waitingForPeer:false, reachedPeer:true, expired:false) == .returnedAfterPeer)
precondition(!handoff.offerHelp)
precondition(handoff.leave(waitingForPeer:true) == .leftForApproval)
precondition(handoff.resume(waitingForPeer:false, reachedPeer:false, expired:true) == .returnedExpired)
precondition(!handoff.offerHelp)
precondition(handoff.leave(waitingForPeer:true) == .leftForApproval)
precondition(handoff.resume(waitingForPeer:false, reachedPeer:false, expired:false) == .returnedEnded)
precondition(!handoff.offerHelp)

precondition(SetupJourney.reference(.secureConnectionFailed) == "LINK-01")
precondition(SetupJourney.reference(.authenticationFailed) == "PAIR-02")
precondition(SetupJourney.reference(.localNetworkDenied) == "NET-02")
precondition(SetupJourney.reference(.pairingTimeout) != SetupJourney.reference(.secureConnectionFailed))

var wifi = SetupJourney.NetworkRecovery()
precondition(!wifi.shouldRetry(failedDiscovery:true, canResume:true))
wifi.path = .available
precondition(!wifi.shouldRetry(failedDiscovery:true, canResume:true))
wifi.path = .unavailable
precondition(!wifi.shouldRetry(failedDiscovery:true, canResume:true))
// Leaving the failed discovery screen disarms any pending retry.
precondition(!wifi.shouldRetry(failedDiscovery:false, canResume:true))
wifi.path = .available
precondition(!wifi.shouldRetry(failedDiscovery:true, canResume:true))
wifi.path = .unavailable
precondition(!wifi.shouldRetry(failedDiscovery:true, canResume:true))
wifi.path = .available
precondition(!wifi.shouldRetry(failedDiscovery:true, canResume:false))
precondition(wifi.shouldRetry(failedDiscovery:true, canResume:true))
wifi.path = .unavailable
precondition(!wifi.shouldRetry(failedDiscovery:true, canResume:true))
wifi.path = .available
precondition(!wifi.shouldRetry(failedDiscovery:true, canResume:true))
print("Setup recovery checks passed")
SWIFT
swiftc -swift-version 6 Examples/CellUseDemo/SetupJourney.swift "$tmp/main.swift" -o "$tmp/test"
"$tmp/test"
