#!/bin/bash
# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/check.swift" <<'SWIFT'
import Foundation
final class FixtureVault: SessionStorage {
    var saved: GlideSession?
    func read() -> GlideSession? { saved }
    func write(_ session: GlideSession) throws {
        if session.accountID == "writeFailure" { throw GlideError("fixture") }
        saved = session
    }
    func clear() throws { saved = nil }
}

final class AvailabilityStub: URLProtocol, @unchecked Sendable {
    static let resumeCheck = DispatchSemaphore(value:0)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        if request.url?.path == "/oauth/token" {
            respond(200,#"{"access_token":"renewed"}"#)
            return
        }
        if request.url?.path == "/realtime/sd" {
            let key = request.value(forHTTPHeaderField:"ChatGPT-Account-Id")!
            precondition(request.timeoutInterval == 40)
            switch key {
            case "slowAnswer":
                client?.urlProtocol(self,didFailWithError:URLError(.timedOut))
                return
            case "yes", "writeFailure": respond(403,#"{"error":{"message":"private"}} "#)
            case "detail": respond(403,#"{"detail":"private"}"#)
            case "other": respond(403,#"{"message":"private"}"#)
            case "html": respond(403,"  <!DOCTYPE HTML><html>private")
            case "retry" where request.value(forHTTPHeaderField:"Authorization") == "Bearer fixture":
                respond(401,"")
            case "retry", "expired":
                precondition(request.value(forHTTPHeaderField:"Authorization") == "Bearer renewed")
                respond(403,"<HTML>private")
            case "success": respond(200,#"{"transport":{"sdp":"answer"}}"#)
            case "limited": respond(429,#"{"error":{}}"#)
            default: respond(403,"private")
            }
            return
        }
        precondition(request.url?.absoluteString == "https://chatgpt.com/backend-api/tbo/primary")
        precondition(request.httpMethod == "GET" && request.httpBody == nil)
        let refreshed = ["retry","expired"].contains(request.value(forHTTPHeaderField:"ChatGPT-Account-Id") ?? "")
        precondition(request.value(forHTTPHeaderField:"Authorization") == (refreshed ? "Bearer renewed" : "Bearer fixture"))
        precondition(request.value(forHTTPHeaderField:"X-OpenAI-Product-Sku") == "aeon")
        let key = request.value(forHTTPHeaderField:"ChatGPT-Account-Id")!
        if key == "held" {
            precondition(Self.resumeCheck.wait(timeout:.now()+5) == .success)
            respond(200,#"{"selection":{"available":true}}"#)
            return
        }
        if key == "blockedPage" {
            respond(403,"<html>private@example.com</html>")
            return
        }
        if key == "offline" {
            client?.urlProtocol(self,didFailWithError:URLError(.notConnectedToInternet))
            return
        }
        if key == "timeout" {
            client?.urlProtocol(self,didFailWithError:URLError(.timedOut))
            return
        }
        let body: String = switch key {
        case "yes", "plain", "success", "writeFailure": #"{"selection":{"available":true}}"#
        case "no": #"{"selection":{"available":false}}"#
        case "missing": #"{"selection":{}}"#
        case "wrongType": #"{"selection":{"available":1}}"#
        case "html": "<html>Proxy</html>"
        default: #"{"selection":{"available":false}}"#
        }
        respond(Int(key) ?? 200,body)
    }
    private func respond(_ status: Int, _ body: String) {
        let response = HTTPURLResponse(url:request.url!,statusCode:status,
                                       httpVersion:nil,headerFields:nil)!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor final class FakeBrowser: LoginBrowser {
    enum Mode { case cancel, interrupt, unavailable, success }
    let mode: Mode
    var closed = 0
    var opened = 0
    var onClose: (@MainActor (Bool) -> Void)?
    var deliver: ((URL) -> Void)?
    init(_ mode: Mode) { self.mode = mode }
    func open(_ url: URL, onClose: @escaping @MainActor (Bool) -> Void) -> Bool {
        opened += 1
        self.onClose = onClose
        switch mode {
        case .cancel: onClose(true)
        case .interrupt: onClose(false)
        case .unavailable: return false
        case .success: deliver?(url)
        }
        return true
    }
    func close() {
        closed += 1
        // Model the cancellation emitted when dismissing a successful session.
        onClose?(true)
    }
}

@main struct Check {
    @MainActor static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AvailabilityStub.self]
        let http = URLSession(configuration:config)
        let cases: [String:SkydiveAvailability] = [
            "yes":.available, "no":.unavailable, "missing":.unknown, "wrongType":.unknown,
            "html":.unknown, "timeout":.unknown, "401":.unknown, "403":.unknown,
            "429":.unknown, "503":.unknown, "blockedPage":.unknown, "offline":.unknown,
            "302":.unknown, "400":.unknown, "404":.unknown, "409":.unknown, "422":.unknown, "418":.unknown
        ]
        let probeFailures: [String:SkydiveAvailability.Failure] = [
            "429":.rateLimited, "503":.server, "401":.unauthorized, "403":.forbidden,
            "blockedPage":.forbiddenHTML, "offline":.offline, "html":.html, "timeout":.timeout,
            "missing":.malformed, "wrongType":.malformed, "302":.redirect, "400":.badRequest, "404":.notFound, "409":.conflict, "422":.unprocessable, "418":.otherHTTP
        ]
        for (key, expected) in cases {
            let credentials = GlideSession(access:"fixture",refresh:nil,accountID:key,expires:nil)
            let account = GlideAccount(session:credentials,http:http)
            precondition(account.needsInitialCheck(returning:false))
            precondition(!account.needsInitialCheck(returning:true))
            let actual = await account.checkAccess()
            precondition(account.accessFailure == probeFailures[key],key)
            precondition(actual == expected, "Unexpected availability for " + key)
            precondition(!account.needsInitialCheck(returning:false) && !account.checkingAccess)
            precondition(account.needsAccessDecision == (expected != .available))
            account.continueWithoutCheck()
            precondition(account.needsAccessDecision == (expected == .unavailable))
            precondition(!account.skydiveAccessDenied)
            if expected == .unknown {
                let retried = await account.checkAccess()
                precondition(retried == .unknown && account.needsAccessDecision)
            }
        }
        let denied = GlideAccount(session:GlideSession(access:"fixture",refresh:nil,accountID:"yes",
                                                       expires:nil,skydiveAccessDenied:true),http:http)
        let blocked = await denied.checkAccess()
        precondition(blocked == nil && denied.skydiveAccessDenied)
        // A saved 106 denial must survive failed checks. Only a manual, positive
        // check and a successful Keychain update allow a fresh session request.
        for (key, expected) in [("success",GlideAccount.DenialCheck.available), ("yes",.available),
                                ("timeout",.unknown), ("blockedPage",.unknown), ("401",.unknown), ("no",.unavailable), ("writeFailure",.saveFailed)] {
            let vault = FixtureVault()
            vault.saved = GlideSession(access:"fixture",refresh:"refresh",accountID:key,expires:nil,skydiveAccessDenied:true)
            let account = GlideAccount(session:vault.read(),http:http,vault:vault)
            let result = await account.recheckDeniedAccess()
            precondition(result == expected)
            precondition(account.accessFailure == probeFailures[key],key)
            let allowed = expected == .available
            precondition(account.skydiveAccessDenied == !allowed && !account.checkingAccess)
            precondition((vault.saved?.skydiveAccessDenied == true) == !allowed)
            precondition(vault.saved?.refresh == "refresh" && vault.saved?.accountID == key)
            account.continueWithoutCheck()
            let trace = SessionConnection()
            do {
                let answer = try await account.answer("offer",width:1,height:1,pairedLaunchAvailable:false,trace:trace)
                precondition(key == "success" && answer == "answer")
                let repeated = await account.recheckDeniedAccess()
                precondition(repeated == nil)
            } catch {
                precondition(error is SkydiveAccessDenied && account.skydiveAccessDenied)
                precondition(trace.httpStatus == (key == "yes" ? 403 : nil))
                precondition(vault.saved?.skydiveAccessDenied == true)
            }
        }
        // A concurrent tap cannot start a second check. Signing out during the
        // request must never resurrect the old credentials or clear a new denial.
        let staleVault = FixtureVault()
        staleVault.saved = GlideSession(access:"fixture",refresh:nil,accountID:"held",expires:nil,skydiveAccessDenied:true)
        let stale = GlideAccount(session:staleVault.read(),http:http,vault:staleVault)
        let pending = Task { @MainActor in await stale.recheckDeniedAccess() }
        let deadline = ContinuousClock.now.advanced(by:.seconds(4))
        while !stale.checkingAccess && ContinuousClock.now < deadline { await Task.yield() }
        precondition(stale.checkingAccess)
        let duplicate = await stale.recheckDeniedAccess()
        precondition(duplicate == nil)
        try stale.logout()
        AvailabilityStub.resumeCheck.signal()
        let staleResult = await pending.value
        precondition(staleResult == nil && staleVault.saved == nil && !stale.signedIn)
        for (code, category) in [("permission_denied","permission_denied"),("private@example.com","other")] {
            let trace = SessionConnection()
            trace.stage = .sessionAnswer
            trace.httpStatus = 403
            let body = Data(#"{"error":{"code":"\#(code)","message":"private"}}"#.utf8)
            _ = try? GlideAccount.sessionAnswer(from:body,status:403,trace:trace)
            precondition(trace.forbiddenCode.rawValue == category)
        }
        for (key, shape, write) in [
            ("yes","jsonErrorObject","saved"), ("detail","jsonDetailString","saved"),
            ("writeFailure","jsonErrorObject","failed"), ("other","otherJSON","notAttempted"),
            ("html","html","notAttempted"), ("retry","html","notAttempted"),
            ("expired","html","notAttempted"), ("plain","unknown","notAttempted"),
            ("success","",""), ("limited","",""), ("slowAnswer","","")
        ] {
            let vault = FixtureVault()
            let credentials = GlideSession(access:"fixture",refresh:"fixture",accountID:key,
                                           expires:key == "expired" ? .distantPast : nil)
            let account = GlideAccount(session:credentials,http:http,vault:vault)
            if key == "yes" || key == "html" {
                _ = await account.checkAccess()
                account.continueWithoutCheck()
            }
            let attempt = SessionConnection()
            let locks = write == "saved" || write == "failed"
            do {
                let result = try await account.answer("offer",width:1,height:1,pairedLaunchAvailable:false,trace:attempt)
                precondition(key == "success" && result == "answer")
            } catch {
                attempt.record(error)
                precondition(key != "success" && (error is SkydiveAccessDenied) == locks)
            }
            if key == "slowAnswer" {
                precondition(attempt.answerTimedOut && attempt.requestCount == 1 && attempt.requestSeconds != nil)
            }
            if key == "retry" { precondition(attempt.requestCount == 2) }
            precondition(account.skydiveAccessDenied == locks)
            let recheck = !shape.isEmpty && !locks
            precondition(account.requiresAccessRecheck == recheck)
            if recheck {
                account.continueWithoutCheck()
                precondition(account.needsAccessDecision && account.availability == .unknown)
                let retryTrace = SessionConnection()
                do {
                    _ = try await account.answer("offer",width:1,height:1,pairedLaunchAvailable:false,trace:retryTrace)
                    fatalError("Unexpected retry")
                } catch {
                    precondition(retryTrace.stage == .authentication && retryTrace.httpStatus == nil)
                }
                _ = await account.checkAccess()
                precondition(account.requiresAccessRecheck == (key != "plain") && !account.skydiveAccessDenied)
                account.continueWithoutCheck()
                precondition(account.needsAccessDecision == (key != "plain"), key)
                if key == "html" {
                    precondition(account.accessFailure == .html)
                    let again = await account.checkAccess()
                    precondition(again == .unknown && account.requiresAccessRecheck)
                    let blockedTrace = SessionConnection()
                    do {
                        _ = try await account.answer("offer",width:1,height:1,pairedLaunchAvailable:false,trace:blockedTrace)
                        fatalError("Inconclusive recheck allowed a session")
                    } catch {
                        precondition(blockedTrace.httpStatus == nil)
                    }
                }
            }
            precondition((vault.saved?.skydiveAccessDenied == true) == (write == "saved"))
            if shape.isEmpty {
                precondition(attempt.forbiddenBody == nil)
                continue
            }
            precondition(attempt.forbiddenCode == .missing, key)
            precondition(attempt.forbiddenBody?.rawValue == shape, key)
            precondition(attempt.denialWrite.rawValue == write, key)
            let availability = key == "yes" ? "available" : key == "html" ? "unknown" : "notChecked"
            precondition((attempt.availabilityAtRequest?.rawValue ?? "notChecked") == availability, key)
            precondition(attempt.refreshed == ["retry","expired"].contains(key), key)
        }
        print("Session 403 diagnostics and manual recheck checks passed")
        http.invalidateAndCancel()
        print("Skydive availability request and response checks passed")
        let trace = SessionConnection()
        trace.stage = .realtimeRequest
        trace.record(URLError(.timedOut))
        precondition(trace.networkCode == -1001 && trace.audioCode == nil)
        let audio = SessionConnection()
        audio.stage = .audioSession
        audio.record(NSError(domain:NSOSStatusErrorDomain,code:-50))
        precondition(audio.audioCode == -50 && audio.networkCode == nil)
        precondition(ChatGPTReachability.isNetworkFailure(URLError(.cannotFindHost)))
        precondition(!ChatGPTReachability.isNetworkFailure(URLError(.cancelled)))
        precondition(!ChatGPTReachability.isNetworkFailure(SkydiveAccessDenied()))
        precondition(ChatGPTReachability.possibleConflict(before:.reachable,after:.unreachable))
        precondition(!ChatGPTReachability.possibleConflict(before:.unknown,after:.unreachable))
        precondition(!ChatGPTReachability.possibleConflict(before:.reachable,after:.reachable))
        precondition(!ChatGPTReachability.possibleConflict(before:.reachable,after:.unknown))
        for mode in [FakeBrowser.Mode.cancel, .interrupt, .unavailable] {
            let presenter = FakeBrowser(mode)
            let attempt = try BrowserLogin()
            let fallback = AsyncStream<Void>.makeStream()
            var fallbackCount = 0
            let job = Task {
                try await attempt.authorize(client:"fixture", browser:presenter) { url in
                    precondition(url.host == "auth.openai.com")
                    fallbackCount += 1
                    fallback.continuation.yield(())
                }
            }
            let deadline = Task {
                try await Task.sleep(for: .seconds(8))
                fatalError("Login lifecycle timed out")
            }
            if mode == .unavailable {
                for await _ in fallback.stream { job.cancel(); break }
            }
            defer { deadline.cancel(); fallback.continuation.finish() }
            do {
                _ = try await job.value
                fatalError("Unexpected login")
            } catch is CancellationError {
                precondition(mode != .interrupt)
            } catch {
                precondition(mode == .interrupt && error is GlideError)
            }
            precondition(fallbackCount == (mode == .unavailable ? 1 : 0))
            precondition(presenter.opened == 1 && presenter.closed == 1)
            try await Task.sleep(for:.milliseconds(100))
        }

        let session = try BrowserLogin()
        let url = session.authorizeURL(client:"fixture")
        let fields = URLComponents(url:url,resolvingAgainstBaseURL:false)!.queryItems!
        func value(_ key:String) -> String { fields.first { $0.name == key }!.value! }
        precondition(url.host == "auth.openai.com")
        precondition(value("code_challenge_method") == "S256" && value("code_challenge").count == 43)
        precondition(value("redirect_uri") == BrowserLogin.redirect)
        let state = value("state")
        let watchdog = Task {
            try await Task.sleep(for:.seconds(8))
            fatalError("Loopback timed out")
        }
        let presenter = FakeBrowser(.success)
        presenter.deliver = { opened in
            precondition(URLComponents(url:opened,resolvingAgainstBaseURL:false)?.queryItems?.first(where:{$0.name=="state"})?.value == state)
            Task {
                for (token,code) in [("unrelated","wrong"),(state,"fixture")] {
                    let callback = URL(string:BrowserLogin.redirect+"?state="+token+"&code="+code)!
                    _ = try? await URLSession.shared.data(from:callback)
                }
            }
        }
        let grant = try await session.authorize(client:"fixture", browser:presenter) { _ in
            fatalError("Unexpected second browser")
        }
        watchdog.cancel()
        precondition(presenter.closed == 1 && presenter.opened == 1)
        precondition(grant == "fixture")
        print("Browser sign-in loopback and state checks passed")

        let offerResponse = Data(#"{"transport":{"sdp":"fixture-answer"}}"#.utf8)
        for status in [200, 201] {
            let answer = try GlideAccount.sessionAnswer(from:offerResponse,status:status)
            precondition(answer == "fixture-answer")
        }

        let errorResponse = #"{"error":{"message":"Forbidden"}}"#
        let failures: [(Int, String, String)] = [
            (403, errorResponse, "ChatGPT 拒绝了本次会话（HTTP 403）。"),
            (403, #"{"detail":"Forbidden"}"#, "ChatGPT 拒绝了本次会话（HTTP 403）。"),
            (403, "<html>Forbidden</html>", "ChatGPT 无法验证本次连接（HTTP 403）。"),
            (401, errorResponse, "Skydive 无法验证你的 ChatGPT 登录信息。"),
            (429, #"{"error":{"code":"insufficient_quota","type":"rate_limit_error"}}"#, "ChatGPT 提示用量已达上限。"),
            (429, #"{"error":{"code":"rate_limit_exceeded"}}"#, "ChatGPT 暂时限制了会话启动频率。"),
            (429, errorResponse, "ChatGPT 暂时限制了会话启动频率。"),
            (503, errorResponse, "Skydive 无法启动会话（HTTP 503）。"),
            (200, "invalid JSON", "Skydive 无法启动会话（HTTP 200）。"),
        ]
        for (status, body, message) in failures {
            do {
                _ = try GlideAccount.sessionAnswer(from:Data(body.utf8),status:status)
                fatalError("Expected session response HTTP \(status) to fail")
            } catch {
                precondition(error.localizedDescription.hasPrefix(message))
                precondition((error is SkydiveAccessDenied) == (status == 403 && body.hasPrefix("{")))
            }
        }
        let legacy = Data(#"{"access":"fixture"}"#.utf8)
        var stored = try JSONDecoder().decode(GlideSession.self,from:legacy)
        precondition(stored.skydiveAccessDenied == nil)
        stored.skydiveAccessDenied = true
        let roundTrip = try JSONDecoder().decode(GlideSession.self,from:JSONEncoder().encode(stored))
        precondition(roundTrip.skydiveAccessDenied == true)
        print("Skydive session access response checks passed")
    }
}
SWIFT
swiftc -swift-version 6 Examples/CellUseDemo/{SessionConnection,SessionPrompt,GlideAccount,AccountUsage,BrowserLogin}.swift "$tmp/check.swift" -o "$tmp/check"
"$tmp/check"
