// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import PhoneProbeCore
import Foundation
import DeviceHubFFI
import DeviceHubCore
import DeviceHubMedia
import NetworkExtension

enum GlideReconnectError: String, Error {
    case tunnel, unavailable, choose, pairing, network, busy
}

enum DiscoveryIssue: String, Error {
    case vpnDisconnected, localNetworkDenied, verificationRejected, verificationFailed, browserStopped, noResponse

    var guidance: String {
        switch self {
        case .vpnDisconnected: "本地连接中断。请重试以重新连接 Skydive。"
        case .localNetworkDenied: "请在设置中为 Skydive 开启“本地网络”，再返回重试。"
        case .verificationRejected: "iPhone 拒绝了已保存的配对。请在开发者模式中重新配对。"
        case .verificationFailed: "未能验证本机控制服务。请保持当前网络连接，解锁手机并查看“设置 → 网络诊断”。"
        case .browserStopped: "设备发现已停止。请保持 Skydive 打开并重试，以重新查找设备。"
        case .noResponse: "配对的 iPhone 没有响应。请检查本地网络权限和开发者模式后重试。如果已在开发者模式中移除 Skydive，请重新配对。"
        }
    }
}

enum PhoneCheck: String {
    case discovery = "正在查找已配对的 iPhone"
    case connection = "正在连接已配对的 iPhone"
    case firstFrame = "正在等待第一帧屏幕画面"
    case freshFrame = "正在等待新的屏幕画面"
    case touch = "正在等待触控就绪"
    case controls = "正在检查屏幕布局和触控"

    var recovery: String {
        switch self {
        case .discovery, .connection:
            "请保留当前 VPN，开启本地网络权限，在“设置 → 网络诊断”检查本机路由。"
        case .firstFrame, .freshFrame:
            "请解锁 iPhone 并保持 Skydive 打开。如果屏幕仍未更新，请重启 iPhone。"
        case .touch, .controls:
            "请解锁 iPhone 并确认开发者模式已开启。如果触控仍无响应，请重启 iPhone。"
        }
    }
}

// A service missing from the first snapshot can appear after preparation.
// This only selects the consent screen. It never arms an installation.
func offersPhonePreparation(_ failure: DeviceHubError?) -> Bool {
    failure == .developerImageUnavailable || failure == .developerImageIncompatible
}

// These values match phone_ddi::Stage. Only the phase crosses the bridge.
enum PreparationStep: UInt8 {
    case connecting = 0, checking, download, verify, identifiers, signing, transfer, confirm, controls

    var activity: String {
        switch self {
        case .connecting: "正在连接你的 iPhone"
        case .checking: "正在检查开发者镜像"
        case .download: "正在下载开发者镜像"
        case .verify: "正在验证下载的文件"
        case .identifiers: "正在读取设备信息"
        case .signing: "正在向 Apple 请求签名"
        case .transfer: "正在安装已签名的镜像"
        case .confirm: "正在确认安装结果"
        case .controls: "正在检查屏幕与触控"
        }
    }

    var recovery: String {
        switch self {
        case .connecting:
            "请保持网络连接和 iPhone 解锁。在设置中允许 Skydive 访问本地网络后重试。"
        case .checking, .identifiers:
            "请保持 iPhone 解锁和网络畅通。确认开发者模式仍已开启后重试。"
        case .download:
            "部分文件下载失败。请检查网络后重试，使用蜂窝数据可能产生流量费用。"
        case .verify:
            "文件验证失败，已停止安装。请更换网络或检查 Skydive 是否有更新。"
        case .signing:
            "无法取得 Apple 签名。请更换网络或稍后重试。"
        case .transfer, .confirm:
            "请保持 iPhone 解锁并打开 Skydive。重试时将先检查镜像是否装好，避免重复下载。"
        case .controls:
            "请保持 iPhone 解锁并重试。如果触控仍无响应，请重启 iPhone 后再试。"
        }
    }
}

@MainActor extension ProbeModel {
    var pendingPhoneCheck: PhoneCheck? {
        guard hasSession else { return .connection }
        guard let frame = latestFrame else { return .firstFrame }
        guard (0...1.5).contains(-frame.metadata.receivedAt.timeIntervalSinceNow) else { return .freshFrame }
        guard inputReady else { return .touch }
        return phoneReady ? nil : .controls
    }

    var readyToStream: Bool {
        guard phoneReady, let frame = latestFrame else { return false }
        return (0...1.5).contains(-frame.metadata.receivedAt.timeIntervalSinceNow)
    }

    // Called only following an explicit Start. Never start pairing here.
    func restorePhone(requireLoopback: Bool = false) async throws {
        try Task.checkCancellation()
        if readyToStream && canDiscoverPhone { return }
        guard agentRun?.active != true, !pairing else { throw GlideReconnectError.busy }
        // Allow a returning foreground session to deliver its next frame.
        for _ in 0..<10 where closing || hasSession || connecting {
            try await Task.sleep(for:.milliseconds(150))
            if readyToStream && canDiscoverPhone { return }
        }
        guard !closing else { throw GlideReconnectError.busy }
        // Stop already closed the transport. Keep the idle paired client.
        if hasSession || connecting || discoveryActive { await stop() }
        try Task.checkCancellation()
        do { try await selectControlRoute() }
        catch is CancellationError { throw CancellationError() }
        catch { try Task.checkCancellation(); throw GlideReconnectError.tunnel }
        try Task.checkCancellation()
        if requireLoopback && routeMode != .skyPhone { throw GlideReconnectError.tunnel }
        await prepare()
        try Task.checkCancellation()
        guard initialized else { throw GlideReconnectError.network }
        startDiscovery()
        let saved = UserDefaults.standard.string(forKey:"glide.lastPhone")
        for _ in 0..<60 where devices.isEmpty {
            try await Task.sleep(for:.milliseconds(40))
        }
        try Task.checkCancellation()
        guard !devices.isEmpty else { throw GlideReconnectError.pairing }
        let selected: DeviceSummary
        if let saved, let match = devices.first(where:{ $0.id.rawValue == saved }) {
            selected = match
        } else if saved == nil && devices.count == 1 {
            // Upgrade from builds that saved only the connected-once flag.
            selected = devices[0]
        } else {
            throw GlideReconnectError.choose
        }
        var lastStage: PhoneCheck?
        do {
            try await waitForPhone(selected, requireLoopback: requireLoopback, check: { lastStage = $0 })
        } catch {
            if !Task.isCancelled { await captureConnectionFailure(for: selected, stage: lastStage) }
            if !closing && (hasSession || connecting) { await stop() }
            throw error
        }
    }

    func waitForPhone(_ selected: DeviceSummary, preparingImage: Bool = false, requireLoopback: Bool = false,
                      check: (PhoneCheck) -> Void = { _ in },
                      progress: (PreparationStep) -> Void = { _ in }) async throws {
        try Task.checkCancellation()
        guard !waitingForPhone else { throw GlideReconnectError.busy }
        waitingForPhone = true
        defer { waitingForPhone = false }
        do {
            try await checkPhone(selected, preparingImage:preparingImage,
                                 check:check, progress:progress, afterSnapshot:nil)
        } catch DiscoveryIssue.vpnDisconnected {
            try Task.checkCancellation()
            guard !preparingImage, canStart, !backgrounded, !closing, !hasSession, !connecting,
                  lastFailure != .peerAuthenticationFailed, lastFailure != .pairingRejected
            else { throw DiscoveryIssue.vpnDisconnected }
            let beforeRecovery = await verification(for: selected.id.rawValue)?.0 ?? 0
            try Task.checkCancellation()
            guard !backgrounded, canStart else { throw DiscoveryIssue.vpnDisconnected }
            let connected = try? await localConnection.recoverInterruptedStart()
            try Task.checkCancellation()
            let latest = await verification(for: selected.id.rawValue)
            try Task.checkCancellation()
            if let latest, latest.0 > beforeRecovery {
                if latest.1 == "rejected" { throw DiscoveryIssue.verificationRejected }
                if latest.1 == "failed" || latest.1 == "exhausted" { throw DiscoveryIssue.verificationFailed }
            }
            guard let connected, !backgrounded, !closing, canStart else { throw DiscoveryIssue.vpnDisconnected }
            if requireLoopback && !connected { throw DiscoveryIssue.vpnDisconnected }
            let snapshot = discoverySnapshots
            // A lost reflector may leave a valid, authenticated local service.
            // A new browser and a new snapshot are mandatory on either path.
            try await restartPhoneDiscovery(mode: connected ? .skyPhone : .direct)
            try Task.checkCancellation()
            guard !backgrounded, !closing, canStart else { throw DiscoveryIssue.vpnDisconnected }
            try await checkPhone(selected, preparingImage:false,
                                 check:check, progress:progress, afterSnapshot:snapshot)
        }
    }

    private func checkPhone(_ selected: DeviceSummary, preparingImage: Bool,
                            check: (PhoneCheck) -> Void, progress: (PreparationStep) -> Void,
                            afterSnapshot: Int?) async throws {
        let started = ContinuousClock.now
        var token: UInt64 = 0
        if preparingImage {
            token = selected.id.rawValue.withCString { skyphone_prepare_ddi($0) }
            guard token != 0 else { throw GlideReconnectError.busy }
            progress(.connecting)
            startDiscovery()
        }
        var lastCheck: PhoneCheck?
        func report(_ stage: PhoneCheck?) {
            guard let stage, stage != lastCheck else { return }
            lastCheck = stage
            check(stage)
        }
        report(.discovery)
        let probe = phoneNetworkProbe()
        defer { probe.stop() }
        let id = selected.id.rawValue
        let initialVerification = await verification(for: id)
        // A verified route recovery replaces the browser and clears its old results.
        // A fast result from that new browser must still be consumed on poll one.
        // A direct TCP refusal can be faster than the first UI poll. The current
        // browser owns its results. A retired browser cannot publish into it.
        let consumeCurrent = afterSnapshot != nil || routeMode == .direct || localConnection.usingExistingRoute
        var baseline = consumeCurrent ? 0 : (initialVerification?.0 ?? 0)
        var restarted = afterSnapshot != nil
        var verifiedAttempt = false
        var verifying = initialVerification?.1 == "started"
        var verifySnapshot: Int?
        var verifiedAfterRestart = false
        // Never reconnect from the previous browser's cached reachable snapshot.
        var retrySnapshot: Int?
        var requested = false
        var previous: PreparationStep?
        func updateProgress() {
            guard requested, token != 0 else { return }
            guard let step = PreparationStep(rawValue: skyphone_ddi_stage(token)),
                  step != previous else { return }
            previous = step
            progress(step)
        }
        defer {
            if token != 0 {
                // A failure may arrive between polls. Read it before releasing ownership.
                if !Task.isCancelled { updateProgress() }
                skyphone_finish_ddi(token)
            }
        }
        // Only explicit image preparation gets a separate post-discovery budget.
        let ordinaryDeadline = started.advanced(by: .seconds(10))
        let restartAt = started.advanced(by: .seconds(preparingImage ? 8 : 2))
        var deadline = started.advanced(by: .seconds(preparingImage ? 25 : 5))
        var renewals = 0
        var browserRetryAt: ContinuousClock.Instant?
        var browserRetryUsed = false
        // Recheck a stalled path only within the retry budget. The external
        // controller can probe again but never starts or cycles a VPN.
        func renewIfSafe() async throws -> Bool {
            guard afterSnapshot == nil, !preparingImage, renewals < 2,
                  !probe.denied, !localConnection.usingExistingRoute else { return false }
            let renewed = try await localConnection.renewStalledRoute(until:ordinaryDeadline) {
                self.canStart && !self.backgrounded && !self.closing && !self.hasSession &&
                    !self.connecting && self.lastFailure != .peerAuthenticationFailed &&
                    self.lastFailure != .pairingRejected
            }
            try Task.checkCancellation()
            guard renewed else { return false }
            renewals += 1
            let latest = await verification(for:id)
            try Task.checkCancellation()
            if let (sequence,status) = latest, sequence > baseline {
                if status == "rejected" { throw DiscoveryIssue.verificationRejected }
                if status == "failed" || status == "exhausted" { throw DiscoveryIssue.verificationFailed }
                baseline = sequence
            }
            guard canStart, !backgrounded, !closing, !hasSession, !connecting,
                  localConnection.status == .connected, ContinuousClock.now < ordinaryDeadline
            else { throw GlideReconnectError.unavailable }
            deadline = ordinaryDeadline
            return true
        }
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if requested {
                updateProgress()
                // A closed session is no longer waiting for connection. Preserve
                // the last observed gate so the failure can be attributed to it.
                if hasSession || (!preparingImage && connecting) { report(pendingPhoneCheck) }
            }
            if requested && readyToStream {
                UserDefaults.standard.set(selected.id.rawValue,forKey:"glide.lastPhone")
                UserDefaults.standard.set(true,forKey:"glide.connectedOnce")
                return
            }
            if !requested, !backgrounded {
                // Consume a native result before trusting a cached reachable
                // snapshot. Only explicitly retryable transport failures qualify.
                let result = await verification(for: id)
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { break }
                if let (sequence, status) = result, sequence > baseline {
                    baseline = sequence
                    verifying = status == "started"
                    // A real in-flight direct verification can try multiple
                    // local addresses within the same ten-second budget.
                    if verifying, routeMode == .direct, !preparingImage { deadline = ordinaryDeadline }
                    if status == "rejected" { throw DiscoveryIssue.verificationRejected }
                    if status == "succeeded" {
                        verifiedAttempt = false
                        browserRetryAt = nil
                        verifiedAfterRestart = true
                    } else if status == "unavailable" && routeMode == .skyPhone {
                        throw DiscoveryIssue.vpnDisconnected
                    } else if status == "failed" || status == "unavailable" || status == "exhausted" {
                        // Stop on protocol/identity failure or a spent address budget.
                        throw DiscoveryIssue.verificationFailed
                    } else if ["transport", "timeout", "unreachable"].contains(status) {
                        verifiedAttempt = true
                        verifiedAfterRestart = false
                        guard !preparingImage, retrySnapshot == nil,
                              canStart, !backgrounded else { throw DiscoveryIssue.verificationFailed }
                        if probe.denied { throw DiscoveryIssue.localNetworkDenied }
                        if !canDiscoverPhone { throw DiscoveryIssue.vpnDisconnected }
                        if verifySnapshot != nil {
                            // A shared route or an additional tunnel can make renewal unsafe.
                            // Give the peer one settling interval, still consuming native
                            // results so a rejection or success supersedes the pending retry.
                            guard !browserRetryUsed else { throw DiscoveryIssue.verificationFailed }
                            if browserRetryAt == nil, try await !renewIfSafe() {
                                try Task.checkCancellation()
                                let retryAt = ContinuousClock.now.advanced(by: .milliseconds(800))
                                guard afterSnapshot == nil, renewals == 0,
                                      retryAt.advanced(by: .seconds(2)) < ordinaryDeadline
                                else { throw DiscoveryIssue.verificationFailed }
                                browserRetryAt = retryAt
                                deadline = ordinaryDeadline
                                continue
                            }
                        }
                        if browserRetryAt == nil {
                            restarted = true
                            verifySnapshot = discoverySnapshots
                            // A late failure gets a short fresh verification window.
                            // The overall ten-second deadline still covers connection.
                            deadline = min(ordinaryDeadline, max(deadline, ContinuousClock.now.advanced(by: .seconds(3))))
                            // Only an explicitly retryable native transport error can
                            // switch the candidate. Authenticate it in a fresh browser.
                            // A working reflector can be the only usable destination on
                            // cellular. Retry it first, with a new service and verification.
                            let useEcho = localConnection.usingExistingRoute && localConnection.status == .connected
                            try await restartPhoneDiscovery(mode: routeMode == .skyPhone
                                ? (useEcho ? .skyPhone : .direct)
                                : (renewals > 0 && useEcho ? .skyPhone : nil))
                            continue
                        }
                    }
                }
                if probe.denied { throw DiscoveryIssue.localNetworkDenied }
                if retrySnapshot != nil || verifySnapshot != nil {
                    if !canDiscoverPhone { throw DiscoveryIssue.vpnDisconnected }
                    guard !backgrounded else { throw GlideReconnectError.unavailable }
                }
            }
            if let retryAt = browserRetryAt, !verifying, ContinuousClock.now >= retryAt {
                guard !backgrounded, canStart, discoveryActive,
                      lastFailure != .peerAuthenticationFailed, lastFailure != .pairingRejected
                else { throw DiscoveryIssue.verificationFailed }
                browserRetryAt = nil
                browserRetryUsed = true
                verifySnapshot = discoverySnapshots
                // After two transient failures give direct discovery its final
                // bounded attempt. Never rotate paths after identity rejection.
                try await restartPhoneDiscovery(mode: routeMode == .skyPhone ? .direct : nil)
                continue
            }
            if !requested, !backgrounded, !verifying, canStart, discoveryActive,
               afterSnapshot.map({ discoverySnapshots > $0 }) ?? true,
               verifySnapshot.map({ verifiedAfterRestart && discoverySnapshots > $0 }) ?? true,
               retrySnapshot.map({ discoverySnapshots > $0 }) ?? true,
               let target = devices.first(where:{ $0.id == selected.id && $0.reachability == .reachable }) {
                if preparingImage && !skyphone_arm_ddi(token) { throw GlideReconnectError.busy }
                report(.connection)
                connect(to:target)
                requested = true
                probe.stop()
                deadline = preparingImage ? ContinuousClock.now.advanced(by: .seconds(270)) : ordinaryDeadline
            }
            if !requested, !backgrounded {
                // Avoid interrupting a live Pair Verify exchange at the generic two-second mark.
                if !restarted, canStart, !discoveryActive || (!verifying && ContinuousClock.now >= restartAt) {
                    restarted = true
                    try await restartPhoneDiscovery()
                }
            }
            if requested && !connecting && !hasSession {
                if lastFailure == .peerAuthenticationFailed || lastFailure == .pairingRejected {
                    throw DiscoveryIssue.verificationRejected
                }
                // A secure transport failure can arrive during connect or before
                // the first frame, even immediately after a save. Wait for teardown to
                // finish, then rebuild discovery once, retaining the same ID,
                // vault and absolute deadline. Never retry an auth rejection.
                guard !preparingImage, let failedStage = lastCheck,
                      failedStage == .connection || failedStage == .firstFrame,
                      lastFailure == .secureConnectionFailed,
                      !backgrounded, canDiscoverPhone else {
                    throw GlideReconnectError.unavailable
                }
                if !closing {
                    if let (sequence, result) = await verification(for: id), sequence > baseline {
                        if result == "rejected" { throw DiscoveryIssue.verificationRejected }
                        if result == "failed" || result == "exhausted" { throw DiscoveryIssue.verificationFailed }
                        baseline = sequence
                    }
                    try Task.checkCancellation()
                    guard canStart, !backgrounded, discoveryActive, ContinuousClock.now < deadline else {
                        throw GlideReconnectError.unavailable
                    }
                    let renewed = try await renewIfSafe()
                    guard renewed || (retrySnapshot == nil && verifySnapshot == nil) else {
                        throw GlideReconnectError.unavailable
                    }
                    if renewed {
                        verifySnapshot = discoverySnapshots
                        verifiedAfterRestart = false
                    }
                    restarted = true
                    retrySnapshot = discoverySnapshots
                    requested = false
                    verifiedAttempt = false
                    report(.discovery)
                    try await restartPhoneDiscovery()
                    continue
                }
            }
            if requested && readyToStream { continue }
            try await Task.sleep(for: min(.milliseconds(40), max(.zero, ContinuousClock.now.duration(to: deadline))))
        }
        try Task.checkCancellation()
        if !requested {
            if probe.denied { throw DiscoveryIssue.localNetworkDenied }
            if !canDiscoverPhone { throw DiscoveryIssue.vpnDisconnected }
            if verifiedAttempt || verifying { throw DiscoveryIssue.verificationFailed }
            throw discoveryActive ? DiscoveryIssue.noResponse : DiscoveryIssue.browserStopped
        }
        throw GlideReconnectError.unavailable
    }
}
