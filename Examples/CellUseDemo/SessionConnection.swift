// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import Foundation

/// Local connection diagnostics and retry state.
@MainActor
final class SessionConnection {
    enum Stage: String {
        case microphonePermission, audioSession, peerCreation, mediaTracks, dataChannel
        case offer, localDescription, iceGathering, authentication, realtimeRequest
        case sessionAnswer, remoteDescription, channelOpen, audioStream, videoStream
    }
    var stage: Stage = .microphonePermission {
        didSet {
            #if os(iOS)
            if oldValue != stage { SupportTrace.log(.link,"实时连接阶段",.info,tags:[stage]) }
            #endif
        }
    }
    var httpStatus: Int? {
        didSet {
            #if os(iOS)
            if let httpStatus {
                SupportTrace.log(.account,"会话请求返回",httpStatus >= 400 ? .warning : .info,
                    [.http:httpStatus,.attempt:requestCount,.elapsedMs:requestSeconds.map(SupportTrace.ms) ?? -1],tags:[stage])
            }
            #endif
        }
    }
    enum ForbiddenBody: String {
        case jsonErrorObject, jsonDetailString, otherJSON, html, unknown

        // Describe the response format only. No signature proves entitlement denial yet.
        init(parsed: Any?, data: Data) {
            let object = parsed as? [String:Any]
            if object?["error"] is [String:Any] { self = .jsonErrorObject }
            else if object?["detail"] is String { self = .jsonDetailString }
            else if parsed != nil { self = .otherJSON }
            else {
                let prefix = String(decoding:data.prefix(256),as:UTF8.self)
                    .trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
                self = prefix.hasPrefix("<!doctype html") || prefix.hasPrefix("<html") ? .html : .unknown
            }
        }
    }
    enum DenialWrite: String { case notAttempted, saved, failed }
    // Keep only known categories, never arbitrary server messages.
    enum ForbiddenCode: String {
        case missing, other, access_denied, permission_denied, insufficient_permissions
        case invalid_token, token_expired, unsupported_country_region_territory, rate_limit_exceeded
        init(parsed: Any?) {
            let error = (parsed as? [String:Any])?["error"] as? [String:Any]
            guard let code = error?["code"] as? String else { self = .missing; return }
            self = Self(rawValue:code) ?? .other
        }
    }
    var forbiddenCode: ForbiddenCode = .missing
    var forbiddenBody: ForbiddenBody?
    var denialWrite: DenialWrite = .notAttempted
    var availabilityAtRequest: SkydiveAvailability?
    var refreshed = false

    // A session POST may have succeeded even if its response timed out.
    // Allow a slow answer without replaying the offer or starting a second session.
    static let answerTimeout: TimeInterval = 40
    private(set) var requestSeconds: TimeInterval?
    private(set) var requestCount = 0

    func requestAnswer(_ request: URLRequest, via http: URLSession) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        stage = .realtimeRequest
        httpStatus = nil
        requestCount += 1
        let start = ProcessInfo.processInfo.systemUptime
        defer { requestSeconds = ProcessInfo.processInfo.systemUptime - start }
        return try await http.data(for:request)
    }

    var answerTimedOut: Bool {
        stage == .realtimeRequest && networkCode == URLError.timedOut.rawValue
    }

    var networkCode: Int?
    var audioCode: Int?

    func record(_ error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { networkCode = ns.code }
        if stage == .audioSession && ns.domain == NSOSStatusErrorDomain { audioCode = ns.code }
    }
}

enum ChatGPTReachability {
    enum Result: String, Sendable { case reachable, unreachable, unknown }

    static func isNetworkFailure(_ error: Error) -> Bool {
        guard let url = error as? URLError else { return false }
        return [.timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                .networkConnectionLost, .notConnectedToInternet].contains(url.code)
    }

    // A response (including 401/403) demonstrates connectivity. Never send credentials.
    @MainActor
    static func check() async -> Result {
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = true
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 4
        #if SKYDIVE_EMBEDDED_VPN
        ChatHTTP.configure(config)
        #endif
        let session = URLSession(configuration:config)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url:URL(string:"https://chatgpt.com/")!)
        request.httpMethod = "HEAD"
        do {
            let (_, response) = try await session.data(for:request)
            guard let http = response as? HTTPURLResponse, http.url?.scheme == "https",
                  http.url?.host?.lowercased() == "chatgpt.com" else { return .unknown }
            return .reachable
        } catch {
            return isNetworkFailure(error) ? .unreachable : .unknown
        }
    }

    // A route handoff can briefly drop packets. Only warn on two transport
    // failures, never on an HTTP status, cancelled task or indeterminate probe.
    static func afterSwitch(probe: @Sendable () async -> Result = { await check() }) async -> Result {
        guard !Task.isCancelled else { return .unknown }
        let first = await probe()
        guard !Task.isCancelled else { return .unknown }
        guard first == .unreachable else { return first }
        do { try await Task.sleep(for: .milliseconds(600)) }
        catch { return .unknown }
        guard !Task.isCancelled else { return .unknown }
        let second = await probe()
        return Task.isCancelled ? .unknown : second
    }

    static func possibleConflict(before: Result, after: Result) -> Bool {
        before == .reachable && after == .unreachable
    }
}
