// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import CryptoKit
import Darwin
import DeviceHubFFI
import Foundation
import Security

// A dedicated identity made on this phone. The USB helper only sees a public
// enrollment request. The only persistent copy of the key is in this app's vault.
enum DeviceTrust {
    enum Problem: Error { case key, storage, response, expired, cancelled }
    struct Request: Codable {
        let version: Int
        let nonce: String
        let deadline: Int
        let publicKey: Data
        let proof: Data
    }
    struct Reply: Codable {
        let version: Int
        let nonce: String
        let host: String
        let system: String
        let identity: Data
        let root: Data
        let device: Data
        let client: Data
    }
    private struct Saved: Codable {
        let identity: Data
        let host: String
        let system: String
        let root: Data
        let device: Data
        let client: Data
        let signing: Data
    }
    struct Pending {
        fileprivate let key: SecKey
        fileprivate let request: Request
        fileprivate let folder: URL
        func clean() {
            for name in ["request.json","response.json","response.tmp","declined"] {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
        }
    }

    static let statusKey = "skydive.deviceTrust.lastStatus"
    private static let enabledKey = "skydive.deviceTrust.enrolled"
    static var enabled: Bool { UserDefaults.standard.bool(forKey:enabledKey) }
    static func install() {
        skydive_install_device_trust(readDeviceTrust, reportDeviceTrust)
    }

    private static func item() -> [String:Any] {
        [kSecClass as String:kSecClassGenericPassword,
         kSecAttrService as String:(Bundle.main.bundleIdentifier ?? "Skydive") + ".dedicated-wifi.v1",
         kSecAttrAccount as String:"user-approved",
         kSecAttrSynchronizable as String:false]
    }

    static func remove() throws {
        let code = SecItemDelete(item() as CFDictionary)
        guard code == errSecSuccess || code == errSecItemNotFound else { throw Problem.storage }
        UserDefaults.standard.removeObject(forKey:enabledKey)
        UserDefaults.standard.removeObject(forKey:statusKey)
    }

    static func begin() throws -> Pending {
        guard !enabled else { throw Problem.storage }
        let options: [String:Any] = [kSecAttrKeyType as String:kSecAttrKeyTypeRSA,
                                     kSecAttrKeySizeInBits as String:2048,
                                     kSecAttrIsPermanent as String:false]
        guard let key = SecKeyCreateRandomKey(options as CFDictionary, nil),
              let pub = SecKeyCopyPublicKey(key),
              let bytes = SecKeyCopyExternalRepresentation(pub,nil) as Data? else { throw Problem.key }
        let nonce = UUID().uuidString
        let deadline = Int(Date().timeIntervalSince1970) + 240
        let text = Data("Skydive-USB-v1|\(nonce)|\(deadline)".utf8)
        guard let proof = SecKeyCreateSignature(key,.rsaSignatureMessagePKCS1v15SHA256,
                                                 text as CFData,nil) as Data? else { throw Problem.key }
        let req = Request(version:1,nonce:nonce,deadline:deadline,publicKey:bytes,proof:proof)
        let support = try FileManager.default.url(for:.applicationSupportDirectory, in:.userDomainMask,
                                                  appropriateFor:nil, create:true)
        var dir = support.appendingPathComponent("SkydiveSetup-v1",isDirectory:true)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try dir.setResourceValues(flags)
        let pending = Pending(key:key,request:req,folder:dir)
        pending.clean()
        try JSONEncoder().encode(req).write(to:dir.appendingPathComponent("request.json"),
                                            options:[.atomic,.completeFileProtection])
        return pending
    }

    static func accept(_ pending: Pending) throws -> Bool {
        let folder = pending.folder
        let response = folder.appendingPathComponent("response.json")
        guard Int(Date().timeIntervalSince1970) <= pending.request.deadline else { throw Problem.expired }
        if FileManager.default.fileExists(atPath:folder.appendingPathComponent("declined").path) {
            throw Problem.cancelled
        }
        guard FileManager.default.fileExists(atPath:response.path) else { return false }
        let attrs = try response.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey])
        guard attrs.isRegularFile == true, attrs.isSymbolicLink != true,
              (attrs.fileSize ?? Int.max) <= 16384 else { throw Problem.response }
        let result = try JSONDecoder().decode(Reply.self,from:Data(contentsOf:response))
        guard result.version == 1, result.nonce == pending.request.nonce, result.identity.count == 32,
              UUID(uuidString:result.host) != nil, UUID(uuidString:result.system) != nil,
              result.host != result.system,
              [result.root,result.device,result.client].allSatisfy({ (256...4096).contains($0.count) }),
              let client = SecCertificateCreateWithData(nil,result.client as CFData),
              let clientKey = SecCertificateCopyKey(client),
              SecKeyCopyExternalRepresentation(clientKey,nil) as Data? == pending.request.publicKey,
              SecCertificateCreateWithData(nil,result.root as CFData) != nil,
              SecCertificateCreateWithData(nil,result.device as CFData) != nil,
              result.device != result.client,
              let der = SecKeyCopyExternalRepresentation(pending.key,nil) as Data? else { throw Problem.response }
        let saved = Saved(identity:result.identity,host:result.host,system:result.system,
                          root:result.root,device:result.device,client:result.client,signing:der)
        var entry = item()
        entry[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        entry[kSecValueData as String] = try PropertyListEncoder().encode(saved)
        guard SecItemAdd(entry as CFDictionary,nil) == errSecSuccess else { throw Problem.storage }
        UserDefaults.standard.set(true,forKey:enabledKey)
        UserDefaults.standard.set(0,forKey:statusKey)
        return true
    }

    // Scoped to the current non-loopback Wi-Fi interface. No interface is forced,
    // no external address is accepted, and the callback cannot open a socket.
    static func isWiFi(_ bytes: Data) -> Bool {
        guard bytes.count == 4 else { return false }
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return false }
        defer { freeifaddrs(first) }
        for current in sequence(first:first,next:{ $0.pointee.ifa_next }) {
            let link = current.pointee
            guard let ptr = link.ifa_addr, ptr.pointee.sa_family == sa_family_t(AF_INET),
                  link.ifa_flags & UInt32(IFF_UP) != 0,
                  String(cString:link.ifa_name) == "en0" else { continue }
            var ip = ptr.withMemoryRebound(to:sockaddr_in.self,capacity:1) { $0.pointee.sin_addr }
            if Data(bytes:&ip,count:4) == bytes { return true }
        }
        return false
    }

    static func provide(ip: Data, id: Data, buffer: UnsafeMutablePointer<UInt8>, size: Int) -> Int32 {
        guard enabled, isWiFi(ip) else { return 0 }
        var query = item()
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary,&value) == errSecSuccess, let data = value as? Data,
              let saved = try? PropertyListDecoder().decode(Saved.self,from:data) else { return -1 }
        let host = Data(saved.host.utf8)
        guard Data(SHA256.hash(data:host + id)) == saved.identity else { return -2 }
        let body = saved.signing.base64EncodedString(options:[.lineLength64Characters,.endLineWithLineFeed])
        let key = Data("-----BEGIN RSA PRIVATE KEY-----\n\(body)\n-----END RSA PRIVATE KEY-----\n".utf8)
        var offset = 0
        for field in [host,Data(saved.system.utf8),saved.root,saved.device,saved.client,key] {
            guard (1...4096).contains(field.count), offset + field.count + 2 <= size else { return -1 }
            buffer[offset] = UInt8(field.count >> 8)
            buffer[offset+1] = UInt8(field.count & 255)
            field.copyBytes(to:buffer.advanced(by:offset+2),count:field.count)
            offset += field.count + 2
        }
        return Int32(offset)
    }

    static func summary(_ code: Int) -> String {
        switch code {
        case 1: "上次已验证本机身份。画面和触控以本次自检为准。"
        case 11: "未能读取专用信任。请确认手机已解锁，保留原配对。"
        case 12: "设备身份与授权对象不符，已停止。"
        case 13: "本机 Wi-Fi 同步服务未接通。小火箭和配对已保留。"
        case 14: "本机安全会话未通过验证。未发送控制指令。"
        case 15: "已连接系统同步服务，开发服务未就绪。"
        case 16: "本机开发服务超时。已停止本次连接。"
        default: "请保持 Wi-Fi 连接。自检通过后才可确认这台手机支持独立控制。"
        }
    }
}

private func readDeviceTrust(_ address: UnsafePointer<UInt8>?, _ count: Int,
                             _ target: UnsafePointer<UInt8>?, _ length: Int,
                             _ buffer: UnsafeMutablePointer<UInt8>?, _ size: Int) -> Int32 {
    guard let address, count == 4, let target, (1...256).contains(length),
          let buffer, size == 16384 else { return -1 }
    return DeviceTrust.provide(ip:Data(bytes:address,count:count),id:Data(bytes:target,count:length),
                               buffer:buffer,size:size)
}

private func reportDeviceTrust(_ code: Int32) {
    guard code == 1 || (11...16).contains(code) else { return }
    UserDefaults.standard.set(Int(code),forKey:DeviceTrust.statusKey)
    SupportTrace.log(.network,"独立连接检查",code == 1 ? .info : .warning,[.state:Int(code)])
}
