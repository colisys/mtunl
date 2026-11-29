import Foundation

public struct TunnelValidationError: LocalizedError, Equatable, Sendable {
    public let message: String
    public var errorDescription: String? { message }
    public init(_ message: String) { self.message = message }
}

extension TunnelConfig {
    private static let hostCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_:"
    )
    private static let userCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-"
    )
    private static let jumpCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_:@,[]"
    )

    /// A value that ssh or socat could mistake for an option, or that carries
    /// control characters, is rejected before it can reach an argument list.
    private static func isPlain(_ value: String, allowed: CharacterSet, maxLength: Int = 253) -> Bool {
        !value.isEmpty && value.count <= maxLength && !value.hasPrefix("-")
            && value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func validPort(_ port: Int) -> Bool { (1...65535).contains(port) }

    private static func isP2PAddress(_ address: String) -> Bool {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        let octets = parts.compactMap { Int($0) }
        guard octets.count == 4 else { return false }
        guard octets.allSatisfy({ (0...255).contains($0) }), octets[0] == 10 else { return false }
        return octets != [10, 0, 0, 0] && octets != [10, 255, 255, 255]
    }

    private static func ipv4Value(_ address: String) -> UInt32? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard let octet = UInt32(part), octet <= 255 else { return nil }
            value = (value << 8) | octet
        }
        return value
    }

    private static func validP2PPeerEntry(_ entry: String) -> Bool {
        let text = entry.trimmingCharacters(in: .whitespaces)
        if !text.contains("/") { return isP2PAddress(text) }
        let pieces = text.split(separator: "/", omittingEmptySubsequences: false)
        guard pieces.count == 2,
              let address = ipv4Value(String(pieces[0])),
              let prefix = Int(pieces[1]), (8...32).contains(prefix),
              isP2PAddress(String(pieces[0])) else { return false }
        let mask: UInt32 = prefix == 0 ? 0 : (UInt32.max << UInt32(32 - prefix))
        return address & mask == address
    }

    private static func validP2PPeerList(_ value: String) -> Bool {
        let entries = value.split(separator: ",", omittingEmptySubsequences: false)
        guard !entries.isEmpty else { return false }
        return entries.allSatisfy { validP2PPeerEntry(String($0)) }
    }

    private static func peerListExcludesAddress(_ value: String, address: String) -> Bool {
        guard let wanted = ipv4Value(address) else { return false }
        for item in value.split(separator: ",", omittingEmptySubsequences: false) {
            let text = item.trimmingCharacters(in: .whitespaces)
            if !text.contains("/"), ipv4Value(text) == wanted {
                return false
            }
        }
        return true
    }

    public func validate() throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, name.count <= 64,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw TunnelValidationError("名称不能为空，最长 64 个字符，且不能含控制字符")
        }
        guard Self.validPort(listenPort) else { throw TunnelValidationError("监听端口必须在 1–65535 之间") }
        guard Self.isPlain(bindAddress, allowed: Self.hostCharacters) else {
            throw TunnelValidationError("监听地址无效")
        }
        if kind == .relay, bindAddress.contains(":") {
            throw TunnelValidationError("socat 中继暂不支持 IPv6 地址")
        }
        if kind == .p2p {

            guard ["127.0.0.1", "localhost", "::1"].contains(bindAddress.lowercased()) else {
                throw TunnelValidationError("P2P 本地桥接地址必须是回环地址")
            }
            guard Self.validPort(targetPort) else {
                throw TunnelValidationError("服务器中继端口必须在 1–65535 之间")
            }
            guard Self.isP2PAddress(p2pVirtualIP) else {
                throw TunnelValidationError("虚拟 IP 必须在 10.0.0.0/8 内")
            }
            if p2pRole == .master {
                if let master = p2pMasterIP, !master.isEmpty {
                    guard Self.isP2PAddress(master) else {
                        throw TunnelValidationError("房主 IP 必须在 10.0.0.0/8 内")
                    }
                    guard master == p2pVirtualIP else {
                        throw TunnelValidationError("房主模式的虚拟 IP 和房主 IP 必须一致")
                    }
                }
                guard p2pBannedPeers.allSatisfy({ $0 != p2pVirtualIP && Self.isP2PAddress($0) }) else {
                    throw TunnelValidationError("封禁加入者列表中的地址无效或指向房主自身")
                }
                guard let peers = p2pPeerIP,
                      Self.validP2PPeerList(peers),
                      Self.peerListExcludesAddress(peers, address: p2pVirtualIP) else {
                    throw TunnelValidationError("房主必须填写加入者虚拟 IP 或 CIDR，多个条目用英文逗号分隔（如 10.8.0.2,10.8.0.0/24）")
                }
            } else {
                guard let master = p2pMasterIP, !master.isEmpty, Self.isP2PAddress(master) else {
                    throw TunnelValidationError("加入者必须填写房主 IP（10.0.0.0/8）")
                }
                if master == p2pVirtualIP {
                    throw TunnelValidationError("加入者的虚拟 IP不能与房主 IP 相同")
                }
            }
            guard kind.usesSSH else { return }
        }
        if kind.needsTarget {
            guard Self.isPlain(targetHost, allowed: Self.hostCharacters) else {
                throw TunnelValidationError("目标主机无效")
            }
            guard Self.validPort(targetPort) else { throw TunnelValidationError("目标端口必须在 1–65535 之间") }
            if kind == .relay, targetHost.contains(":") {
                throw TunnelValidationError("socat 中继暂不支持 IPv6 地址")
            }
        }
        guard kind.usesSSH else { return }
        guard Self.isPlain(host, allowed: Self.hostCharacters) else {
            throw TunnelValidationError("SSH 主机无效（可填 ~/.ssh/config 中的别名）")
        }
        if let user, !user.isEmpty, !Self.isPlain(user, allowed: Self.userCharacters, maxLength: 64) {
            throw TunnelValidationError("SSH 用户名无效")
        }
        if let sshPort, !Self.validPort(sshPort) { throw TunnelValidationError("SSH 端口必须在 1–65535 之间") }
        if let jumpHost, !jumpHost.isEmpty {
            let hops = jumpHost.split(separator: ",", omittingEmptySubsequences: false)
            guard Self.isPlain(jumpHost, allowed: Self.jumpCharacters, maxLength: 512),
                  hops.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") }) else {
                throw TunnelValidationError("跳板机无效")
            }
        }
        if let identityFile, !identityFile.isEmpty {
            guard identityFile.hasPrefix("/") || identityFile.hasPrefix("~/"),
                  identityFile.count <= 1024,
                  !identityFile.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw TunnelValidationError("私钥路径必须是绝对路径或以 ~/ 开头")
            }
        }
    }

    /// Validates a whole set: each entry, plus unique names and unique local listeners.
    public static func validate(all configs: [TunnelConfig]) throws {
        var names = Set<String>()
        var listeners = Set<String>()
        for config in configs {
            try config.validate()
            guard names.insert(config.name.lowercased()).inserted else {
                throw TunnelValidationError("名称重复：\(config.name)")
            }
            if config.kind.listensLocally {
                let key = "\(config.bindAddress.lowercased()):\(config.listenPort)"
                guard listeners.insert(key).inserted else {
                    throw TunnelValidationError("本地监听地址重复：\(key)")
                }
            }
        }
    }
}
