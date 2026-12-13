import Foundation
import Darwin
import CommonCrypto
import CryptoKit

public enum TunnelEvent: String {
    case disconnected, recovered

    public var title: String {
        switch self {
        case .disconnected: return "隧道已断开"
        case .recovered: return "隧道已恢复"
        }
    }
}

/// Notification copy for one tunnel event. Only the tunnel's own display
/// fields are used; credentials never reach this type.
public struct TunnelNotificationMessage: Equatable, Sendable {
    public let title: String
    public let body: String

    public init(title: String, body: String) {
        self.title = title
        self.body = body
    }

    public init(_ config: TunnelConfig, _ event: TunnelEvent, outage: TimeInterval = 0) {
        let name = config.name.isEmpty ? "未命名隧道" : config.name
        title = "\(event.title)：\(name)"
        var lines = config.notificationFields.map { "\($0.0)：\($0.1)" }
        if event == .recovered, outage > 0 {
            lines.append("断开时长：\(Self.duration(outage))")
        }
        body = lines.joined(separator: "\n")
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = max(1, Int(seconds.rounded()))
        let hours = total / 3600, minutes = total % 3600 / 60, remainder = total % 60
        if hours > 0 { return minutes > 0 ? "\(hours) 小时 \(minutes) 分" : "\(hours) 小时" }
        if minutes > 0 { return remainder > 0 ? "\(minutes) 分 \(remainder) 秒" : "\(minutes) 分" }
        return "\(remainder) 秒"
    }
}

extension TunnelConfig {
    /// Labeled address/user/port lines shown in push notifications.
    var notificationFields: [(String, String)] {
        guard !host.isEmpty else {
            return [("地址", bindAddress), ("端口", String(listenPort))]
        }
        var fields = [("地址", host)]
        if let user, !user.isEmpty { fields.append(("用户", user)) }
        fields.append(("端口", String(sshPort ?? 22)))
        return fields
    }
}

private final class RejectRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public struct TunnelNotifications {
    public enum Mode: String, Codable, CaseIterable {
        case CBC, ECB, GCM
        public var padding: String { self == .GCM ? "noPadding" : "pkcs7" }
    }

    public struct Settings: Codable {
        public init(barkURL: String? = nil, ntfyURL: String? = nil, ntfyToken: String? = nil) {
            self.barkURL = barkURL
            self.ntfyURL = ntfyURL
            self.ntfyToken = ntfyToken
        }

        public var deviceKey: String?
        public var sound: String?
        public var group: String?
        public var level: String?
        public var aesEnabled: Bool?
        public var aesMode: Mode?
        public var aesBits: Int?
        public var aesKey: String?
        public var aesIV: String?
        public let barkURL: String?
        public let ntfyURL: String?
        public let ntfyToken: String?
    }

    let settings: Settings
    private static let session = URLSession(configuration: .ephemeral, delegate: RejectRedirect(), delegateQueue: nil)

    public static func load(beside config: URL) -> Self? {
        guard let settings = try? read(beside: config) else { return nil }
        return Self(settings: settings)
    }

    public static func read(beside config: URL = ConfigStore.defaultURL) throws -> Settings? {
        let url = config.deletingLastPathComponent().appendingPathComponent("notifications.json")
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o077 == 0, let data = try file.read(upToCount: 16385), data.count <= 16384
        else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode(Settings.self, from: data)
    }

    private static func endpoint(_ value: String, allowRoot: Bool = false) -> URL? {
        guard value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let url = URL(string: value), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, (allowRoot || !url.path.split(separator: "/").isEmpty) else { return nil }
        return url
    }

    private static func barkEndpoint(_ settings: Settings) throws -> URL? {
        func invalid(_ message: String) -> NSError {
            NSError(domain: "MTunl.Bark", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        guard let address = settings.barkURL else {
            guard settings.deviceKey == nil else { throw invalid("请填写 Bark 服务器地址，或清空设备 Key。") }
            return nil
        }
        guard let url = endpoint(address, allowRoot: settings.deviceKey != nil) else { throw invalid("请填写有效的 Bark HTTPS 地址。") }
        if settings.aesEnabled == true {
            let mode = settings.aesMode ?? .CBC
            let bytes = settings.aesKey?.utf8.count ?? 0
            guard [16, 24, 32].contains(bytes), (settings.aesBits ?? bytes * 8) == bytes * 8 else {
                throw invalid("请按 AES 位数填写 16、24 或 32 字节的密钥。")
            }
            if mode == .CBC, let iv = settings.aesIV, iv.utf8.count != 16 {
                throw invalid("CBC 的 IV 须留空或填写 16 字节。")
            }
        }
        if let level = settings.level, !["active", "timeSensitive", "passive", "critical"].contains(level) { throw invalid("请选择有效的 Bark 提醒级别。") }
        if let key = settings.deviceKey {
            guard !key.isEmpty, !key.contains(where: { $0.isWhitespace }) else { throw invalid("设备 Key 不能为空或含空格。") }
            if url.lastPathComponent == key { return url }
            return url.lastPathComponent == "push" ? url : url.appendingPathComponent("push")
        }
        guard url.lastPathComponent != "push" else { throw invalid("使用 /push 地址时须单独填写设备 Key。") }
        return url
    }

    static func ciphertext(_ data: Data, key: String, iv: String, mode: Mode = .CBC) throws -> String {
        let key = Array(key.utf8), iv = Array(iv.utf8)
        guard [16, 24, 32].contains(key.count), (mode == .ECB || iv.count == (mode == .GCM ? 12 : 16)) else { throw CocoaError(.coderInvalidValue) }
        if mode == .GCM {
            let box = try AES.GCM.seal(data, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: iv))
            return (box.ciphertext + box.tag).base64EncodedString()
        }
        let capacity = data.count + kCCBlockSizeAES128
        var output = [UInt8](repeating: 0, count: capacity), length = 0
        let status = data.withUnsafeBytes { bytes in
            CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding | (mode == .ECB ? kCCOptionECBMode : 0)),
                    key, key.count, iv, bytes.baseAddress, data.count, &output, capacity, &length)
        }
        guard status == kCCSuccess else { throw CocoaError(.coderInvalidValue) }
        return Data(output.prefix(length)).base64EncodedString()
    }

    public static func save(_ settings: Settings, beside config: URL = ConfigStore.defaultURL) throws {
        func invalid(_ message: String) -> NSError {
            NSError(domain: "MTunl.Notifications", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        _ = try barkEndpoint(settings)
        _ = try ntfyEndpoint(settings)
        let data = try JSONEncoder().encode(settings)
        guard data.count <= 16384 else { throw invalid("通知配置过长。") }
        let directory = config.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = directory.appendingPathComponent("notifications.json")
        let temp = directory.appendingPathComponent(".notifications-" + UUID().uuidString)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { unlink(temp.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        guard rename(temp.path, target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    private static func ntfyEndpoint(_ settings: Settings) throws -> URL? {
        func invalid(_ message: String) -> NSError {
            NSError(domain: "MTunl.ntfy", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        guard let address = settings.ntfyURL else {
            guard settings.ntfyToken == nil else { throw invalid("填写 ntfy 地址，或清空令牌。") }
            return nil
        }
        guard let url = endpoint(address) else {
            throw invalid("请填写带路径的 ntfy HTTPS 地址，不含登录信息、查询或片段。")
        }
        if let token = settings.ntfyToken {
            guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw invalid("ntfy 令牌只能包含可打印的 ASCII 字符，不能含空格。")
            }
        }
        return url
    }

    /// ntfy accepts UTF-8 headers, but CFNetwork drops non-ASCII header values,
    /// so the title goes out as an RFC 2047 base64 encoded word.
    static func ntfyTitleHeader(_ title: String) -> String {
        guard !title.unicodeScalars.allSatisfy({ $0.isASCII }) else { return title }
        return "=?UTF-8?B?\(Data(title.utf8).base64EncodedString())?="
    }

    private func ntfyRequest(_ message: TunnelNotificationMessage) throws -> URLRequest? {
        guard let url = try Self.ntfyEndpoint(settings) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.ntfyTitleHeader(message.title), forHTTPHeaderField: "Title")
        if let token = settings.ntfyToken {
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = Data(message.body.utf8)
        return request
    }

    func requests(_ config: TunnelConfig, _ event: TunnelEvent, outage: TimeInterval = 0) -> [URLRequest] {
        let message = TunnelNotificationMessage(config, event, outage: outage)
        return [try? barkRequest(message), try? ntfyRequest(message)].compactMap { $0 }
    }

    public static func testAndSave(_ settings: Settings) async throws {
        try await testAndSave(settings, beside: ConfigStore.defaultURL) { request in
            try await session.data(for: request)
        }
    }

    private struct TestFailure: LocalizedError {
        let messages: [String]
        var errorDescription: String? { messages.joined(separator: "\n") }
    }

    private struct BarkResponse: Decodable {
        let code: Int
    }

    static func testAndSave(_ settings: Settings, beside config: URL,
                            transport: (URLRequest) async throws -> (Data, URLResponse)) async throws {
        let notifications = Self(settings: settings)
        let message = TunnelNotificationMessage(title: "MTunl 测试通知", body: "这是一条来自 MTunl 的测试通知。")
        var failures: [String] = []
        for (provider, build) in [("Bark", notifications.barkRequest), ("ntfy", notifications.ntfyRequest)] {
            let request: URLRequest
            do {
                guard let built = try build(message) else { continue }
                request = built
            } catch {
                let validation = error as NSError
                let reason = validation.domain == "MTunl.\(provider)" ? validation.localizedDescription : "无法构建测试请求。"
                failures.append("\(provider) 不可用：\(reason)")
                continue
            }
            do {
                let (data, response) = try await transport(request)
                guard let http = response as? HTTPURLResponse else {
                    failures.append("\(provider) 不可用：未收到 HTTP 响应。")
                    continue
                }
                if !(200..<300).contains(http.statusCode) {
                    let hint: String
                    switch http.statusCode {
                    case 300..<400: hint = "请直接填写最终 HTTPS 地址。"
                    case 401, 403: hint = "请检查认证及发布权限。"
                    case 404, 405: hint = "请检查推送路径及反向代理。"
                    case 429: hint = "请稍后重试。"
                    default: hint = provider == "Bark" ? "请核对设备 Key 与服务器，并检查服务器日志。" : "请核对主题并检查服务器日志。"
                    }
                    failures.append("\(provider) 不可用（HTTP \(http.statusCode)）：\(hint)")
                } else if provider == "Bark" {
                    guard let result = try? JSONDecoder().decode(BarkResponse.self, from: data) else {
                        failures.append("Bark 不可用：未收到 Bark JSON 确认，请检查地址是否指向推送接口。")
                        continue
                    }
                    if result.code != 200 {
                        failures.append("Bark 不可用（Bark \(result.code)）：请检查设备注册及服务器日志。")
                    }
                }
            } catch let error as URLError {
                let hint: String
                switch error.code {
                case .timedOut: hint = "请求超时，请检查服务器连接后重试。"
                case .cannotFindHost, .dnsLookupFailed: hint = "无法解析服务器，请检查域名和 DNS。"
                case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate:
                    hint = "HTTPS 验证失败，请检查证书与系统时间。"
                default: hint = "请检查网络及服务器连接。"
                }
                failures.append("\(provider) 不可用（网络 \(error.code.rawValue)）：\(hint)")
            } catch {
                failures.append("\(provider) 不可用：无法发送测试通知，请检查网络和服务器设置。")
            }
        }
        guard failures.isEmpty else { throw TestFailure(messages: failures) }
        do {
            try save(settings, beside: config)
        } catch {
            throw TestFailure(messages: ["无法写入通知配置，请检查配置大小及目录权限。"])
        }
    }

    private func barkRequest(_ message: TunnelNotificationMessage) throws -> URLRequest? {
        guard let url = try Self.barkEndpoint(settings) else { return nil }
        var payload = ["title": message.title, "body": message.body]
        payload["sound"] = settings.sound
        payload["level"] = settings.level
        payload["group"] = settings.group
        if settings.aesEnabled == true {
            guard let key = settings.aesKey else { throw CocoaError(.coderInvalidValue) }
            let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
            let mode = settings.aesMode ?? .CBC
            let iv: String
            switch mode {
            case .ECB: iv = ""
            case .CBC: iv = settings.aesIV ?? String((0..<16).map { _ in alphabet.randomElement()! })
            case .GCM:
                iv = Data((0..<9).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedString()
            }
            payload = ["ciphertext": try Self.ciphertext(JSONEncoder().encode(payload), key: key, iv: iv, mode: mode)]
            if mode != .ECB { payload["iv"] = iv }
        }
        payload["device_key"] = settings.deviceKey
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(payload)
        return request
    }

    public func send(_ config: TunnelConfig, _ event: TunnelEvent, outage: TimeInterval = 0) {
        for request in requests(config, event, outage: outage) {
            Self.session.dataTask(with: request) { _, _, _ in }.resume()
        }
    }
}
