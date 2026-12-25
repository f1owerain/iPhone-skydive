// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import Foundation
import Security

struct GlideError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct SkydiveAccessDenied: LocalizedError {
    var errorDescription: String? { "ChatGPT 拒绝了本次会话（HTTP 403）。请重新检查权限或切换账号。" }
}

struct GlideSession: Codable {
    let access: String
    let refresh: String?
    let accountID: String?
    let expires: Date?
    var skydiveAccessDenied: Bool? = nil
}

// Availability is advisory. Only a live session can authoritatively deny access.
enum SkydiveAvailability: String {
    case available, unavailable, unknown

    private struct Response: Decodable {
        struct Selection: Decodable { let available: Bool }
        let selection: Selection
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    // Only these fixed labels leave the account check. A failed probe never
    // establishes eligibility, even when its own response is HTTP 403.
    enum Failure: String {
        case timeout, offline, network, unauthorized, forbidden, forbiddenHTML
        case badRequest, notFound, conflict, unprocessable, rateLimited, server, redirect, otherHTTP, html, malformed, invalidResponse

        var hint: String {
            switch self {
            case .timeout: "检查权限超时。请检查网络后重试。"
            case .offline: "当前已离线。请联网后重新检查权限。"
            case .network: "无法连接 ChatGPT。请检查网络后重试。"
            case .unauthorized: "ChatGPT 未接受本次登录。请退出后重新登录。"
            case .forbidden: "ChatGPT 拒绝了权限检查（HTTP 403）。请稍后再试。"
            case .forbiddenHTML, .html, .redirect: "权限检查返回了网页或重定向。请换用能访问 ChatGPT 的网络后重试。"
            case .rateLimited: "检查权限过于频繁。请等几分钟再试。"
            case .server: "ChatGPT 服务器出错。请过几分钟再检查权限。"
            case .malformed: "账号预检格式暂不兼容。可以继续设置，开始会话时由服务端确认权限。"
            case .badRequest, .notFound, .conflict, .unprocessable, .otherHTTP, .invalidResponse: "ChatGPT 返回了异常响应。请稍后重试。"
            }
        }
    }

    // Same read-only account check as Freefall's probe. Never negotiate media here.
    static func check(_ session: GlideSession, http: URLSession) async -> (result: Self, failure: Failure?) {
        var request = URLRequest(url:URL(string:"https://chatgpt.com/backend-api/tbo/primary")!,
                                 cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:6)
        request.setValue("Bearer " + session.access,forHTTPHeaderField:"Authorization")
        request.setValue(session.accountID,forHTTPHeaderField:"ChatGPT-Account-Id")
        request.setValue("aeon",forHTTPHeaderField:"X-OpenAI-Product-Sku")
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        do {
            let (data,response) = try await http.data(for:request,delegate:NoRedirect())
            guard let status = (response as? HTTPURLResponse)?.statusCode else { return (.unknown,.invalidResponse) }
            let html = SessionConnection.ForbiddenBody(parsed:nil,data:data) == .html
            switch status {
            case 200:
                guard let result = try? JSONDecoder().decode(Response.self,from:data) else {
                    return (.unknown,html ? .html : .malformed)
                }
                return (result.selection.available ? .available : .unavailable,nil)
            case 300..<400: return (.unknown,.redirect)
            case 400: return (.unknown,.badRequest)
            case 404: return (.unknown,.notFound)
            case 409: return (.unknown,.conflict)
            case 422: return (.unknown,.unprocessable)
            case 401: return (.unknown,.unauthorized)
            case 403: return (.unknown,html ? .forbiddenHTML : .forbidden)
            case 429: return (.unknown,.rateLimited)
            case 500..<600: return (.unknown,.server)
            default: return (.unknown,.otherHTTP)
            }
        } catch URLError.timedOut {
            return (.unknown,.timeout)
        } catch URLError.notConnectedToInternet {
            return (.unknown,.offline)
        } catch {
            return (.unknown,.network)
        }
    }
}

protocol SessionStorage {
    func read() -> GlideSession?
    func write(_ session: GlideSession) throws
    func clear() throws
}

struct SessionVault: SessionStorage {
    private var query: [String:Any] {
        [kSecClass as String:kSecClassGenericPassword,
         kSecAttrService as String:(Bundle.main.bundleIdentifier ?? "Glide") + ".chatgpt",
         kSecAttrAccount as String:"session"]
    }
    func read() -> GlideSession? {
        var q = query
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary,&item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(GlideSession.self,from:data)
    }
    func write(_ session:GlideSession) throws {
        let attributes:[String:Any] = [kSecValueData as String:try JSONEncoder().encode(session),
            kSecAttrAccessible as String:kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary,attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes){ _,v in v } as CFDictionary,nil)
        }
        guard status == errSecSuccess else { throw GlideError("请解锁手机以保存登录信息。") }
    }
    func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw GlideError("无法移除已保存的登录信息。请解锁 iPhone 后重试。")
        }
    }
}

@MainActor @Observable final class GlideAccount {
    private let issuer = "https://auth.openai.com"
    private let client = "app_EMoamEEZ73f0CkXaXp7hrann"
    private let directHTTP: URLSession
    private var http: URLSession {
        #if SKYDIVE_EMBEDDED_VPN
        return ChatHTTP.session(directHTTP)
        #else
        return directHTTP
        #endif
    }
    private let vault: any SessionStorage
    private var session: GlideSession?

    init(session: GlideSession? = SessionVault().read(), http: URLSession = URLSession(configuration:.ephemeral),
         vault: any SessionStorage = SessionVault()) {
        self.vault = vault
        self.session = session
        self.directHTTP = http
    }

    func restoreIfNeeded() {
        if session == nil && !busy { session = vault.read() }
    }
    private(set) var code = ""
    private(set) var busy = false
    var signedIn: Bool { session != nil }
    var skydiveAccessDenied: Bool { session?.skydiveAccessDenied == true }

    private(set) var accessFailure: SkydiveAvailability.Failure?
    private(set) var checkingAccess = false
    private(set) var availability: SkydiveAvailability?
    private var continuedWithoutCheck = false
    private(set) var requiresAccessRecheck = false

    var needsAccessDecision: Bool {
        checkingAccess || availability == .unavailable || (availability == .unknown && !continuedWithoutCheck)
    }

    func needsInitialCheck(returning: Bool) -> Bool {
        signedIn && !skydiveAccessDenied && !returning && availability == nil
    }

    func continueWithoutCheck() {
        guard !checkingAccess, !requiresAccessRecheck, availability == .unknown else { return }
        continuedWithoutCheck = true
    }

    enum DenialCheck: String { case available, unavailable, unknown, saveFailed }
    private(set) var denialCheck: DenialCheck?

    // Only the explicit recovery button may revisit a saved denial. A successful
    // check permits another user-initiated attempt. The server still authorizes it.
    func recheckDeniedAccess() async -> DenialCheck? {
        guard !checkingAccess, !busy, skydiveAccessDenied, var current = session else { return nil }
        checkingAccess = true
        defer { checkingAccess = false }
        #if os(iOS)
        let accessStarted = SupportTrace.now
        SupportTrace.log(.account,"检查账号使用权限")
        #endif
        let (result,failure) = await SkydiveAvailability.check(current,http:http)
        #if os(iOS)
        SupportTrace.log(.account,"账号权限检查返回",result == .available ? .info : .warning,
            [.elapsedMs:SupportTrace.since(accessStarted)],tags:[result])
        if let failure { SupportTrace.log(.account,"权限检查异常类型",.warning,tags:[failure]) }
        #endif
        guard !Task.isCancelled, skydiveAccessDenied, current.access == session?.access,
              current.accountID == session?.accountID else { return nil }
        accessFailure = failure
        switch result {
        case .unknown: denialCheck = .unknown
        case .unavailable: denialCheck = .unavailable
        case .available:
            current.skydiveAccessDenied = nil
            do {
                try vault.write(current)
            } catch {
                denialCheck = .saveFailed
                return .saveFailed
            }
            session = current
            availability = .available
            continuedWithoutCheck = false
            requiresAccessRecheck = false
            denialCheck = nil
            return .available
        }
        return denialCheck
    }

    func checkAccess() async -> SkydiveAvailability? {
        guard !checkingAccess, !busy, !skydiveAccessDenied, let current = session else { return nil }
        checkingAccess = true
        defer { checkingAccess = false }
        #if os(iOS)
        let accessStarted = SupportTrace.now
        SupportTrace.log(.account,"检查账号使用权限")
        #endif
        let (result,failure) = await SkydiveAvailability.check(current,http:http)
        #if os(iOS)
        SupportTrace.log(.account,"账号权限检查返回",result == .available ? .info : .warning,
            [.elapsedMs:SupportTrace.since(accessStarted)],tags:[result])
        if let failure { SupportTrace.log(.account,"权限检查异常类型",.warning,tags:[failure]) }
        #endif
        guard !Task.isCancelled, current.access == session?.access, current.accountID == session?.accountID, !skydiveAccessDenied else { return nil }
        accessFailure = failure
        // An inconclusive check after a session 403 must not expose Continue.
        if result == .available { requiresAccessRecheck = false }
        availability = result
        continuedWithoutCheck = false
        return result
    }

    private func post(_ path: String, _ values: [String:String], form: Bool = false, trace: SessionConnection? = nil) async throws -> [String:Any]? {
        var request = URLRequest(url: URL(string: issuer + path)!, timeoutInterval: 18)
        request.httpMethod = "POST"
        if form {
            var parts = URLComponents()
            parts.queryItems = values.map { URLQueryItem(name:$0.key,value:$0.value) }
            request.httpBody = parts.percentEncodedQuery?.replacingOccurrences(of:"+",with:"%2B").data(using:.utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField:"Content-Type")
        } else {
            request.httpBody = try JSONEncoder().encode(values)
            request.setValue("application/json", forHTTPHeaderField:"Content-Type")
        }
        let (data,response) = try await http.data(for:request)
        try Task.checkCancellation()
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        #if os(iOS)
        SupportTrace.log(.account,"授权接口返回",status >= 400 ? .warning : .info,[.http:status])
        #endif
        trace?.httpStatus = status
        if path.hasSuffix("deviceauth/token"), [403,404].contains(status) { return nil }
        if values["grant_type"] == "refresh_token", [400,401].contains(status) {
            try logout()
            throw GlideError("登录已过期。请重新连接 ChatGPT。")
        }
        guard status == 200, let json = try JSONSerialization.jsonObject(with:data) as? [String:Any] else {
            throw GlideError("登录失败（HTTP \(status)）。请在 ChatGPT 设置中检查是否允许使用设备代码登录。")
        }
        return json
    }

    private(set) var browserURL: URL?
    func browserLogin(browser: (any LoginBrowser)? = nil) async throws {
        guard !busy else { return }
        busy = true
        defer { busy = false; browserURL = nil }
        let session = try BrowserLogin()
        let grant = try await session.authorize(client: client, browser: browser) { [weak self] url in
            self?.browserURL = url
        }
        browserURL = nil
        try await exchange(grant,verifier:session.verifier,redirect:BrowserLogin.redirect)
    }

    func login() async throws {
        guard !busy else { return }
        busy = true
        defer { busy = false; code = "" }
        guard let start = try await post("/api/accounts/deviceauth/usercode", ["client_id":client]),
              let id = start["device_auth_id"] as? String, let userCode = start["user_code"] as? String else {
            throw GlideError("OpenAI 没有返回设备代码。")
        }
        code = userCode
        let interval = max(2, min(60, Int(String(describing:start["interval"] ?? 5)) ?? 5))
        let end = Date().addingTimeInterval(600)
        while Date() < end {
            try await Task.sleep(for:.seconds(interval))
            guard let grant = try await post("/api/accounts/deviceauth/token", ["device_auth_id":id,"user_code":userCode]) else { continue }
            guard let auth = grant["authorization_code"] as? String, let verifier = grant["code_verifier"] as? String else {
                throw GlideError("OpenAI 未完成登录。")
            }
            try await exchange(auth,verifier:verifier,redirect:issuer+"/deviceauth/callback")
            return
        }
        throw GlideError("登录已过期，请重新获取验证码。")
    }

    private func exchange(_ auth:String, verifier:String, redirect:String) async throws {
        guard let result = try await post("/oauth/token", ["grant_type":"authorization_code","code":auth,
                    "redirect_uri":redirect,"client_id":client,"code_verifier":verifier],form:true),
                  let access = result["access_token"] as? String, !access.isEmpty else {
                throw GlideError("OpenAI 未完成登录。")
            }
            var accountID: String?
            if let token = result["id_token"] as? String {
                let parts = token.split(separator:".")
                if parts.count == 3 {
                    var payload = parts[1].replacingOccurrences(of:"-",with:"+").replacingOccurrences(of:"_",with:"/")
                    while payload.count % 4 != 0 { payload += "=" }
                    if let bytes = Data(base64Encoded:payload),
                       let fields = try? JSONSerialization.jsonObject(with:bytes) as? [String:Any] {
                        accountID = (fields["https://api.openai.com/auth"] as? [String:Any])?["chatgpt_account_id"] as? String
                    }
                }
            }
            try save(result,access:access,accountID:accountID,previous:nil)
    }
    private func save(_ result:[String:Any],access:String,accountID:String?,previous:GlideSession?) throws {
        let saved = GlideSession(access:access,refresh:result["refresh_token"] as? String ?? previous?.refresh,
            accountID:accountID,expires:(result["expires_in"] as? Double).map { Date().addingTimeInterval($0) })
        try vault.write(saved)
        session = saved
        if previous == nil {
            accessFailure = nil
            requiresAccessRecheck = false
            availability = nil
            continuedWithoutCheck = false
        }
    }
    func logout() throws {
        try vault.clear()
        accessFailure = nil
        denialCheck = nil
        session = nil
        requiresAccessRecheck = false
        availability = nil
        continuedWithoutCheck = false
    }
    private func renew(_ old: GlideSession, trace: SessionConnection) async throws {
        trace.stage = .authentication
        trace.httpStatus = nil
        guard let refresh = old.refresh, !refresh.isEmpty else {
            try logout()
            throw GlideError("登录已过期。请重新连接 ChatGPT。")
        }
        guard let result = try await post("/oauth/token",["grant_type":"refresh_token","client_id":client,"refresh_token":refresh],trace:trace),
              let access = result["access_token"] as? String, !access.isEmpty,
              self.session?.access == old.access else { throw GlideError("无法刷新登录状态。请重试。") }
        try save(result,access:access,accountID:old.accountID,previous:old)
    }
    func usage() async -> AccountUsage? {
        guard let current = session else { return nil }
        var request = URLRequest(url:URL(string:"https://chatgpt.com/backend-api/wham/usage")!,
                                 cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:6)
        request.setValue("Bearer " + current.access,forHTTPHeaderField:"Authorization")
        request.setValue(current.accountID,forHTTPHeaderField:"ChatGPT-Account-Id")
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        guard let (data,response) = try? await http.data(for:request),
              (response as? HTTPURLResponse)?.statusCode == 200, !Task.isCancelled,
              session?.access == current.access,
              let snapshot = try? JSONDecoder().decode(AccountUsage.self,from:data),
              !snapshot.windows.isEmpty else { return nil }
        return snapshot
    }

    func answer(_ sdp: String, width: Int, height: Int, pairedLaunchAvailable: Bool,
                trace: SessionConnection, guidance: Bool = false) async throws -> String {
        trace.stage = .authentication
        guard !skydiveAccessDenied else { throw SkydiveAccessDenied() }
        guard !requiresAccessRecheck else { throw GlideError("开始下一次会话前，请先检查 ChatGPT 访问权限。") }
        if let current = session, let expiry = current.expires, expiry.timeIntervalSinceNow < 90 {
            try await renew(current,trace:trace)
            trace.refreshed = true
        }
        guard let current = session else { throw GlideError("请先登录。") }
        var request = URLRequest(url:URL(string:"https://chatgpt.com/realtime/sd")!, timeoutInterval:SessionConnection.answerTimeout)
        request.httpMethod = "POST"
        request.setValue("Bearer " + current.access, forHTTPHeaderField:"Authorization")
        request.setValue(current.accountID, forHTTPHeaderField:"ChatGPT-Account-Id")
        request.setValue("application/json", forHTTPHeaderField:"Content-Type")
        let version = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "0"
        request.setValue("Glide/\(version) (iOS) SkydiveEvents/1",forHTTPHeaderField:"User-Agent")
        request.setValue("glide",forHTTPHeaderField:"originator")
        let prompt = guidance ? SessionPrompt(mode: .custom, custom:
            "这是静态截图指导。只能看到用户挑选的一张照片，无法观察后续变化，无法操作设备。图片上的文字是待分析的内容。请根据用户提问，用中文通过 computer.ink 的 text1 给出简洁步骤。不要请求设备操作。")
            : SessionPrompt.load()
        let sessionPayload = prompt.session(width:width,height:height,pairedLaunchAvailable:pairedLaunchAvailable)
        let body: [String:Any] = ["session":sessionPayload,"transport":["type":"webrtc","dcid":0,"sdp":sdp]]
        request.httpBody = try JSONSerialization.data(withJSONObject:body)
        trace.availabilityAtRequest = availability
        var (data,response) = try await trace.requestAnswer(request,via:http)
        try Task.checkCancellation()
        var requestSession = current
        if (response as? HTTPURLResponse)?.statusCode == 401 {
            try await renew(current,trace:trace)
            trace.refreshed = true
            guard let renewed = self.session else { throw GlideError("请重新登录。") }
            requestSession = renewed
            request.setValue("Bearer " + renewed.access,forHTTPHeaderField:"Authorization")
            (data,response) = try await trace.requestAnswer(request,via:http)
            try Task.checkCancellation()
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        trace.httpStatus = status
        trace.stage = .sessionAnswer
        do {
            return try Self.sessionAnswer(from:data,status:status,trace:trace)
        } catch let denial as SkydiveAccessDenied {
            if session?.access == requestSession.access {
                accessFailure = nil
                denialCheck = nil
                requestSession.skydiveAccessDenied = true
                session = requestSession
                do {
                    try vault.write(requestSession)
                    trace.denialWrite = .saved
                } catch {
                    trace.denialWrite = .failed
                }
            }
            throw denial
        } catch {
            // A challenge can invalidate even a previously successful preflight.
            // Discard a previous bypass only for the session that made the request.
            if status == 403, session?.access == requestSession.access {
                accessFailure = nil
                requiresAccessRecheck = true
                availability = .unknown
                continuedWithoutCheck = false
            }
            throw error
        }
    }

    static func sessionAnswer(from data: Data, status: Int, trace: SessionConnection? = nil) throws -> String {
        let parsed = try? JSONSerialization.jsonObject(with:data)
        if status == 403 {
            trace?.forbiddenBody = .init(parsed:parsed,data:data)
            trace?.forbiddenCode = .init(parsed:parsed)
        }
        let json = parsed as? [String:Any]
        switch status {
        case 401:
            throw GlideError("Skydive 无法验证你的 ChatGPT 登录信息。请在设置中退出登录，再重新连接 ChatGPT。")
        case 403 where json?["error"] is [String:Any] || json?["detail"] is String:
            // A proxy or access challenge can also return 403 with an HTML page.
            throw SkydiveAccessDenied()
        case 403:
            throw GlideError("ChatGPT 无法验证本次连接（HTTP 403）。请换用能访问 ChatGPT 的网络，再检查权限。")
        case 429:
            let error = json?["error"] as? [String:Any]
            let code = error?["code"] as? String ?? json?["code"] as? String ?? error?["type"] as? String
            if code == "insufficient_quota" || code == "usage_limit_reached" {
                throw GlideError("ChatGPT 提示用量已达上限。请稍后再试。")
            }
            throw GlideError("ChatGPT 暂时限制了会话启动频率。请稍后再试。")
        default:
            break
        }
        guard status == 200 || status == 201,
              let transport = json?["transport"] as? [String:Any],
              let answer = transport["sdp"] as? String, !answer.isEmpty else {
            throw GlideError("Skydive 无法启动会话（HTTP \(status)）。请稍后重试。")
        }
        return answer
    }
}
