import XCTest
@testable import TunnelCore

final class TunnelNotificationTests: XCTestCase {
    private func tunnel(id: UUID = UUID()) -> TunnelConfig {
        TunnelConfig(id: id, name: "报告生成服务器", kind: .dynamic, host: "113.45.133.115",
                     user: "root", sshPort: 2222, listenPort: 2323)
    }

    func testPrivateRoundTripAndDisable() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = dir.appendingPathComponent("tunnels.json")
        let file = dir.appendingPathComponent("notifications.json")
        XCTAssertNil(try TunnelNotifications.read(beside: config))
        let endpoint = "https://example.invalid/key"
        try TunnelNotifications.save(.init(barkURL: endpoint), beside: config)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertThrowsError(try TunnelNotifications.save(.init(ntfyToken: "orphan"), beside: config))
        XCTAssertThrowsError(try TunnelNotifications.save(.init(barkURL: "http://example.invalid/key"), beside: config))
        XCTAssertEqual(try TunnelNotifications.read(beside: config)?.barkURL, endpoint)
        try TunnelNotifications.save(.init(), beside: config)
        XCTAssertEqual(TunnelNotifications.load(beside: config)?.requests(tunnel(), .recovered).count, 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertThrowsError(try TunnelNotifications.read(beside: config))
    }

    func testRequestsWithoutDelivery() throws {
        let settings = TunnelNotifications.Settings(barkURL: "https://example.invalid/key", ntfyURL: "https://example.invalid/topic", ntfyToken: "test")
        let requests = TunnelNotifications(settings: settings).requests(tunnel(), .disconnected)
        XCTAssertEqual(requests.count, 2)
        guard requests.count == 2 else { return }
        let body = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(requests[0].httpBody))
        XCTAssertEqual(body["title"], "隧道已断开：报告生成服务器")
        XCTAssertEqual(body["body"], "地址：113.45.133.115\n用户：root\n端口：2222")
        XCTAssertNil(requests[0].value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Title"),
                       "=?UTF-8?B?\(Data("隧道已断开：报告生成服务器".utf8).base64EncodedString())?=")
        XCTAssertEqual(requests[1].httpBody, Data("地址：113.45.133.115\n用户：root\n端口：2222".utf8))
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer test")
    }

    func testRecoveredCopyAndFieldsWithoutSSHHost() {
        let remote = TunnelConfig(name: "", kind: .relay, host: "", user: "ignored",
                                  listenPort: 8080, targetHost: "example.invalid", targetPort: 80)
        let message = TunnelNotificationMessage(remote, .recovered)
        XCTAssertEqual(message.title, "隧道已恢复：未命名隧道")
        XCTAssertEqual(message.body, "地址：\(TunnelConfig.loopback)\n端口：8080")
        let ssh = TunnelNotificationMessage(tunnel(), .recovered)
        XCTAssertEqual(ssh.title, "隧道已恢复：报告生成服务器")
        XCTAssertEqual(ssh.body, "地址：113.45.133.115\n用户：root\n端口：2222")
    }

    func testRecoveredCopyReportsOutageDuration() {
        let config = TunnelConfig(name: "报告生成服务器", kind: .dynamic, host: "[IP]",
                                  user: "root", sshPort: 2222, listenPort: 2323)
        let recovered = TunnelNotificationMessage(config, .recovered, outage: 134)
        XCTAssertEqual(recovered.title, "隧道已恢复：报告生成服务器")
        XCTAssertEqual(recovered.body, "地址：[IP]\n用户：root\n端口：2222\n断开时长：2 分 14 秒")
        XCTAssertEqual(TunnelNotificationMessage(config, .disconnected, outage: 134).body,
                       "地址：[IP]\n用户：root\n端口：2222")
        XCTAssertEqual(TunnelNotificationMessage.duration(0.2), "1 秒")
        XCTAssertEqual(TunnelNotificationMessage.duration(45), "45 秒")
        XCTAssertEqual(TunnelNotificationMessage.duration(59.6), "1 分")
        XCTAssertEqual(TunnelNotificationMessage.duration(3725), "1 小时 2 分")
        XCTAssertEqual(TunnelNotificationMessage.duration(3600), "1 小时")
    }

    func testNtfyTitleHeaderStaysASCII() {
        XCTAssertEqual(TunnelNotifications.ntfyTitleHeader("Tunnel down"), "Tunnel down")
        XCTAssertEqual(TunnelNotifications.ntfyTitleHeader("隧道已断开"),
                       "=?UTF-8?B?\(Data("隧道已断开".utf8).base64EncodedString())?=")
        XCTAssertEqual(Data(base64Encoded: String(TunnelNotifications.ntfyTitleHeader("隧道已断开")
            .dropFirst("=?UTF-8?B?".count).dropLast("?=".count))), Data("隧道已断开".utf8))
    }

    func testDraftDeliveryAndSave() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = dir.appendingPathComponent("tunnels.json")
        var draft = TunnelNotifications.Settings(barkURL: "https://example.invalid", ntfyURL: "https://example.invalid/topic", ntfyToken: "private-token")
        draft.deviceKey = "private-device"
        draft.aesEnabled = true
        draft.aesKey = "1234567890123456"
        var paths: [String] = []
        try await TunnelNotifications.testAndSave(draft, beside: config) { request in
            let url = try XCTUnwrap(request.url)
            paths.append(url.path)
            XCTAssertNil(try TunnelNotifications.read(beside: config))
            if url.path == "/push" {
                let body = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
                XCTAssertEqual(Set(body.keys), ["device_key", "iv", "ciphertext"])
            } else {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer private-token")
            }
            return (Data(#"{"code":200}"#.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        XCTAssertEqual(paths, ["/push", "/topic"])
        paths.removeAll()
        draft.sound = "new-sound"
        do {
            try await TunnelNotifications.testAndSave(draft, beside: config) { request in
                let url = try XCTUnwrap(request.url)
                paths.append(url.path)
                if url.path == "/push" { throw NSError(domain: "private-device", code: 1) }
                return (Data("private-token".utf8), HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!)
            }
            XCTFail("Failed delivery saved the draft")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Bark"))
            XCTAssertTrue(error.localizedDescription.contains("ntfy"))
            XCTAssertTrue(error.localizedDescription.contains("401"))
            XCTAssertFalse(error.localizedDescription.contains("private"))
        }
        XCTAssertEqual(paths, ["/push", "/topic"])
        let saved = try XCTUnwrap(TunnelNotifications.read(beside: config))
        XCTAssertNil(saved.sound)
        XCTAssertEqual(saved.deviceKey, draft.deviceKey)
        do {
            try await TunnelNotifications.testAndSave(draft, beside: config) { request in
                let url = try XCTUnwrap(request.url)
                return (Data(), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            XCTFail("Unconfirmed Bark delivery saved the draft")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Bark 不可用"))
        }
        XCTAssertNil(try TunnelNotifications.read(beside: config)?.sound)
        try await TunnelNotifications.testAndSave(.init(), beside: config) { _ in
            XCTFail("Disabled channels sent a request")
            throw URLError(.badURL)
        }
        XCTAssertEqual(TunnelNotifications.load(beside: config)?.requests(tunnel(), .recovered).count, 0)
    }

    func testNodeCryptoVectors() throws {
        let vectors: [(Int, TunnelNotifications.Mode, String, String)] = [
            (128, .CBC, "abcdefghijklmnop", "QIIYXjaXk93yJ3RmwczbGof6MnVp3iXssH13Hwfvwc4="),
            (128, .ECB, "", "9DXwqpfDL+sImpcxiWErso01o9M87Eb7nQ7OjBsbW80="),
            (128, .GCM, "abcdefghijkl", "s7fISrcfnCh5STB4nhdf+jijKRx3/GsISUlqi5GrBDv9"),
            (192, .CBC, "abcdefghijklmnop", "CseJfhDphwCSyedKFTCLDRjCuuu/2hbMKR8uf8+k5nw="),
            (192, .ECB, "", "Stc9Pp0sAALVj4UxhvJX+NJNWqg0M17iO5hdAmGcZ2s="),
            (192, .GCM, "abcdefghijkl", "JxY4JHRGuXLvnLbOKQSgDI8ZD0FSG6pPzJC7uyjS6Y0D"),
            (256, .CBC, "abcdefghijklmnop", "os/Wsjqe0tGSwW4zSEYg2uReH7M0eEbvLNide8MirM0="),
            (256, .ECB, "", "7T7nV2bHVcCBo3dhXaD1cir/RBTOzQ3NZQ/uH/smeto="),
            (256, .GCM, "abcdefghijkl", "FUnpo8TzjcmVnKnqSXXtgOfiv/VrklWD6wRJIESCyoWC")
        ]
        for (bits, mode, iv, expected) in vectors {
            let actual = try TunnelNotifications.ciphertext(Data(#"{"body":"隧道"}"#.utf8),
                key: String(repeating: "k", count: bits / 8), iv: iv, mode: mode)
            XCTAssertEqual(actual, expected, "AES-\(bits)-\(mode)")
        }
    }

    func testDeviceAddressRouting() async throws {
        var settings = TunnelNotifications.Settings(barkURL: "https://example.invalid/proxy/device")
        settings.deviceKey = "device"
        XCTAssertEqual(TunnelNotifications(settings: settings).requests(tunnel(), .recovered).first?.url?.path, "/proxy/device")
        do {
            try await TunnelNotifications.testAndSave(.init(barkURL: "https://example.invalid/push"), beside: URL(fileURLWithPath: "/unused")) { _ in
                XCTFail("Missing key reached transport")
                throw URLError(.badURL)
            }
            XCTFail("Missing key accepted")
        } catch { XCTAssertTrue(error.localizedDescription.contains("设备 Key")) }
    }

    func testOfficialCBCFixture() throws {
        let json = Data(#"{"body": "test", "sound": "birdsong"}"#.utf8)
        XCTAssertEqual(try TunnelNotifications.ciphertext(json, key: "1234567890123456", iv: "1234567890123456"),
                       "+aPt5cwN9GbTLLSFri60l3h1X00u/9j1FENfWiTxhNHVLGU+XoJ15JJG5W/d/yf0")
    }

    func testPushEnvelopeAndInvalidEncryption() throws {
        var settings = TunnelNotifications.Settings(barkURL: "https://example.invalid/proxy", ntfyURL: "https://example.invalid/topic")
        settings.deviceKey = "test-device"
        settings.group = "隧道"
        settings.sound = "birdsong"
        settings.level = "timeSensitive"
        func barkBody() throws -> [String: String] {
            let request = try XCTUnwrap(TunnelNotifications(settings: settings).requests(tunnel(), .recovered).first)
            XCTAssertEqual(request.url?.path, "/proxy/push")
            return try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
        }
        let plain = try barkBody()
        XCTAssertEqual(plain["group"], settings.group)
        XCTAssertEqual(plain["sound"], settings.sound)
        XCTAssertEqual(plain["level"], settings.level)
        settings.aesEnabled = true
        settings.aesKey = "1234567890123456"
        let encrypted = try barkBody()
        XCTAssertEqual(Set(encrypted.keys), ["ciphertext", "iv", "device_key"])
        XCTAssertEqual(encrypted["device_key"], settings.deviceKey)
        XCTAssertEqual(encrypted["iv"]?.utf8.count, 16)
        XCTAssertNotEqual(try barkBody()["iv"], encrypted["iv"])
        settings.aesIV = "invalid"
        XCTAssertEqual(TunnelNotifications(settings: settings).requests(tunnel(), .recovered).map { $0.url?.path }, ["/topic"])
    }

    func testRejectsUnsafeEndpoints() {
        let settings = TunnelNotifications.Settings(barkURL: "http://example.invalid/key", ntfyURL: "https://user:pass@example.invalid/topic", ntfyToken: nil)
        XCTAssertTrue(TunnelNotifications(settings: settings).requests(tunnel(), .recovered).isEmpty)
    }
}
