import Foundation
import CryptoKit
import Security

#if os(macOS)
import Darwin

private enum P2PBridgeError: LocalizedError {
    case usage(String)
    case authentication
    case socket(String)

    var errorDescription: String? {
        switch self {
        case .usage(let value): return value
        case .authentication: return "P2P 预共享密钥校验失败"
        case .socket(let value): return "P2P 网络错误：\(value)"
        }
    }
}

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("MTUNL_P2P_" + message + "\n").utf8))
    exit(1)
}

private func readExact(_ file: FileHandle, count: Int) -> Data? {
    var data = Data()
    while data.count < count {
        let part = file.readData(ofLength: count - data.count)
        if part.isEmpty { return nil }
        data.append(part)
    }
    return data
}

private func readFrame(_ fd: Int32) -> Data? {
    var lengthBytes = [UInt8](repeating: 0, count: 4)
    var received = 0
    while received < 4 {
        let n = lengthBytes.withUnsafeMutableBytes { ptr in
            recv(fd, ptr.baseAddress!.advanced(by: received), 4 - received, 0)
        }
        if n <= 0 { return nil }
        received += n
    }
    let length = lengthBytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
    guard length > 0, length <= 65535 else { return nil }
    var payload = [UInt8](repeating: 0, count: Int(length))
    received = 0
    while received < payload.count {
        let remaining = payload.count - received
        let n = payload.withUnsafeMutableBytes { ptr in
            recv(fd, ptr.baseAddress!.advanced(by: received), remaining, 0)
        }
        if n <= 0 { return nil }
        received += n
    }
    return Data(payload)
}

private func sendAll(_ fd: Int32, _ data: Data) -> Bool {
    var offset = 0
    while offset < data.count {
        let n = data.withUnsafeBytes { ptr in
            send(fd, ptr.baseAddress!.advanced(by: offset), data.count - offset, 0)
        }
        if n <= 0 { return false }
        offset += n
    }
    return true
}

private func sendFrame(_ fd: Int32, _ data: Data) -> Bool {
    var length = UInt32(data.count).bigEndian
    var frame = Data()
    withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
    frame.append(data)
    return sendAll(fd, frame)
}

private func receiveExact(_ fd: Int32, count: Int) -> Data? {
    var data = [UInt8](repeating: 0, count: count)
    var received = 0
    while received < count {
        let n = data.withUnsafeMutableBytes { ptr in
            recv(fd, ptr.baseAddress!.advanced(by: received), count - received, 0)
        }
        if n <= 0 { return nil }
        received += n
    }
    return Data(data)
}

private func ipv4Value(_ address: String) -> UInt32? {
    let parts = address.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 4 else { return nil }
    var value: UInt32 = 0
    for part in parts {
        guard let octet = UInt32(part), octet <= 255 else { return nil }
        value = (value << 8) | octet
    }
    return value
}

private func peerIPAllowed(_ peer: String, whitelist: String) -> Bool {
    guard let peerValue = ipv4Value(peer) else { return false }
    for item in whitelist.split(separator: ",", omittingEmptySubsequences: false) {
        let entry = item.trimmingCharacters(in: .whitespaces)
        if !entry.contains("/") {
            if ipv4Value(entry) == peerValue { return true }
            continue
        }
        let pieces = entry.split(separator: "/", omittingEmptySubsequences: false)
        guard pieces.count == 2,
              let base = ipv4Value(String(pieces[0])),
              let prefix = Int(pieces[1]), (8...32).contains(prefix) else { continue }
        let mask: UInt32 = UInt32.max << UInt32(32 - prefix)
        if peerValue & mask == base & mask && base >> 24 == 10 { return true }
    }
    return false
}

private func parseLocal(_ value: String) -> (host: String, port: UInt16)? {
    guard let colon = value.lastIndex(of: ":") else { return nil }
    let host = String(value[..<colon])
    let portText = String(value[value.index(after: colon)...])
    guard let port = UInt16(portText), port > 0, host == "127.0.0.1" else { return nil }
    return (host, port)
}

private let helloMagic = Data("MTUNLP4\n".utf8)
private let helloSize = 45 // magic (8), nonce (32), IPv4 (4), flags (1)
private let offersDirect = CommandLine.arguments.contains("--ipv6-direct") || CommandLine.arguments.contains("--direct")

private struct AuthenticatedPeer {
    let ip: String
    let directKeys: DirectKeys?
}

private func authenticate(_ socket: Int32, master: Bool, key: Data, localIP: String,
                          initialHello: Data? = nil) -> AuthenticatedPeer? {
    var nonce = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, nonce.count, &nonce) == errSecSuccess else { return nil }
    let ours = helloMagic + Data(nonce) + Data(localIP.split(separator: ".").compactMap { UInt8($0) })
            + Data([offersDirect ? 1 : 0])
    guard ours.count == helloSize else { return nil }
    if master, !sendAll(socket, ours) { return nil }
    guard let theirs = master ? receiveExact(socket, count: helloSize) : initialHello,
          theirs.count == helloSize, theirs.starts(with: helloMagic) else { return nil }
    guard let flags = theirs.last, flags <= 1 else { return nil }
    let remoteIP = theirs.dropLast().suffix(4).map { String($0) }.joined(separator: ".")
    guard isAddressInTen(remoteIP), remoteIP != localIP else { return nil }
    let transcript = master ? ours + theirs : theirs + ours
    let secret = SymmetricKey(data: key)
    let outgoing = Data(HMAC<SHA256>.authenticationCode(for: Data([master ? 1 : 2]) + transcript, using: secret))
    if !master, !sendAll(socket, ours + outgoing) { return nil }
    guard let proof = receiveExact(socket, count: 32),
          HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: Data([master ? 2 : 1]) + transcript,
                                                  using: secret) else { return nil }
    if master, !sendAll(socket, outgoing) { return nil }
    let directKeys = offersDirect && flags == 1
        ? DirectKeys(secret: secret, transcript: transcript, master: master) : nil
    return AuthenticatedPeer(ip: remoteIP, directKeys: directKeys)
}

private func setReadTimeout(_ socket: Int32, seconds: Int) -> Bool {
    var timeout = timeval(tv_sec: seconds, tv_usec: 0)
    return setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
}

private func listenSocket(port: UInt16) -> Int32? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var yes: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr)
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bound == 0, Darwin.listen(fd, 4) == 0 else { close(fd); return nil }
    return fd
}

private func connectSocket(port: UInt16) -> Int32? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr)
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    if connected == 0 { return fd }
    close(fd)
    return nil
}

func openUTun() -> (fd: Int32, name: String)? {
    let fd = socket(PF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL)
    guard fd >= 0 else { return nil }

    var info = ctl_info()
    let name = "com.apple.net.utun_control"
    _ = name.withCString { source in
        withUnsafeMutablePointer(to: &info.ctl_name) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: 96) { dest in
                strlcpy(dest, source, 96)
            }
        }
    }
    guard ioctl(fd, UInt(0xc0644e03), &info) == 0 else { close(fd); return nil }

    var address = sockaddr_ctl()
    address.sc_len = UInt8(MemoryLayout<sockaddr_ctl>.size)
    address.sc_family = sa_family_t(AF_SYSTEM)
    address.ss_sysaddr = UInt16(AF_SYS_CONTROL)
    address.sc_id = info.ctl_id
    address.sc_unit = 0
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_ctl>.size))
        }
    }
    guard connected == 0 else { close(fd); return nil }

    var ifname = [CChar](repeating: 0, count: 256)
    var length = socklen_t(ifname.count)
    guard getsockopt(fd, SYSPROTO_CONTROL, 2, &ifname, &length) == 0 else { close(fd); return nil }
    let interfaceName = String(cString: ifname)
    guard interfaceName.hasPrefix("utun"), let unit = UInt32(interfaceName.dropFirst(4)),
              interfaceName == "utun\(unit)" else { close(fd); return nil }
    return (fd, interfaceName)
}

func isAddressInTen(_ address: String) -> Bool {
    let parts = address.split(separator: ".", omittingEmptySubsequences: false)
    return parts.count == 4 && parts.first == "10" && parts.allSatisfy {
        guard let octet = UInt8($0) else { return false }
        return String(octet) == $0
    }
}

private func relay(_ tcp: Int32, _ utun: Int32, direct4: NATDirect? = nil, direct6: IPv6Direct? = nil) {
    let streamWriter = NSLock()
    let cancelled = DispatchSemaphore(value: 0)

    @Sendable func sshWrite(_ packet: Data) -> Bool {
        streamWriter.lock(); defer { streamWriter.unlock() }
        return sendFrame(tcp, packet)
    }

    @Sendable func deliver(_ packet: Data) {
        guard packet.count >= 20, let version = packet.first, version >> 4 == 4 else { return }
        let framed = Data([0, 0, 0, UInt8(AF_INET)]) + packet
        let written = framed.withUnsafeBytes { ptr in
            send(utun, ptr.baseAddress, framed.count, 0)
        }
        if written != framed.count { fail("PACKET_WRITE_FAILED") }
    }

    if let direct4 {
        DispatchQueue.global(qos: .utility).async {
            direct4.advertise { sshWrite(Data([1]) + $0) }
        }
        DispatchQueue.global(qos: .utility).async { direct4.receivePackets(deliver) }
    }
    if let direct6 {
        DispatchQueue.global(qos: .utility).async {
            direct6.advertise { sshWrite(Data([0]) + $0) }
        }
        DispatchQueue.global(qos: .utility).async { direct6.receivePackets(deliver) }
    }

    let tcpClosed = DispatchSemaphore(value: 0)

    DispatchQueue(label: "mtunl.p2p.utun").async {
        var buffer = [UInt8](repeating: 0, count: 65535)
        var pollFD = pollfd(fd: utun, events: Int16(POLLIN), revents: 0)
        while true {
            if cancelled.wait(timeout: .now()) == .success { return }
            guard poll(&pollFD, 1, 200) > 0 else {
                if pollFD.revents & Int16(POLLNVAL) != 0 { return }
                continue
            }
            let bufferSize = buffer.count
            let count = buffer.withUnsafeMutableBytes { ptr in
                recv(utun, ptr.baseAddress, bufferSize, 0)
            }
            if count <= 0 { return }
            guard count >= 24, buffer[0] == 0, buffer[1] == 0, buffer[2] == 0,
                  buffer[3] == UInt8(AF_INET), buffer[4] >> 4 == 4 else { continue }
            let packet = Data(buffer[4..<count])
            if direct4?.sendPacket(packet) != true,
               direct6?.sendPacket(packet) != true,
               !sshWrite(packet) { return }
        }
    }

    DispatchQueue(label: "mtunl.p2p.tcp").async {
        while let packet = readFrame(tcp) {
            switch packet.first {
            case 0:
                if let direct6 { direct6.update(Data(packet.dropFirst())) }
            case 1:
                if let direct4 { direct4.update(Data(packet.dropFirst())) }
            default:
                deliver(packet)
            }
        }
        tcpClosed.signal()
    }

    tcpClosed.wait()
    cancelled.signal()
}

let args = CommandLine.arguments
if args.dropFirst().first == "--utun-worker" { exit(runUTunWorker(args) ? 0 : 1) }
guard getuid() != 0, geteuid() == getuid() else { fail("UNPRIVILEGED_BRIDGE_REQUIRED") }
signal(SIGPIPE, SIG_IGN)
func option(_ name: String) -> String? {
    guard let index = args.firstIndex(of: name), args.indices.contains(index + 1) else { return nil }
    return args[index + 1]
}
guard let mode = option("--mode"), (mode == "master" || mode == "peer"),
      let local = option("--local"), let localAddress = parseLocal(local),
      let virtualIP = option("--ip"), isAddressInTen(virtualIP) else {
    fail("INVALID_ARGUMENTS")
}
let expectedMasterIP = option("--master")
let expectedPeerIP = option("--peers")
let bannedPeerIP = option("--banned")
if mode == "peer" {
    guard let expectedMasterIP, isAddressInTen(expectedMasterIP), expectedMasterIP != virtualIP else {
        fail("INVALID_ARGUMENTS")
    }
}
if mode == "master" {
    guard let expectedPeerIP, !expectedPeerIP.isEmpty,
          !expectedPeerIP.split(separator: ",").isEmpty else { fail("INVALID_ARGUMENTS") }
}
let keyFrame = readExact(.standardInput, count: 4)
guard let keyFrame,
      keyFrame.count == 4 else { fail("INVALID_PSK_FRAME") }
let keyLength = keyFrame.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
guard keyLength > 0, keyLength <= 1023,
      let key = readExact(.standardInput, count: Int(keyLength)) else { fail("INVALID_PSK") }

private func runSession(_ tcp: Int32, peer: AuthenticatedPeer, prepared: PreparedUTun,
                       routeInstalled: inout Bool) -> Bool {
    if !routeInstalled {
        FileHandle.standardError.write(Data("MTUNL_P2P_CONFIGURING_ROUTE\n".utf8))
        guard prepared.installRoute(to: peer.ip) else { return false }
        routeInstalled = true
    }
    // Do not report running until both sides have installed their peer route.
    guard setReadTimeout(tcp, seconds: 85), sendAll(tcp, Data([1])),
          receiveExact(tcp, count: 1) == Data([1]) else { return false }
    guard setReadTimeout(tcp, seconds: 0) else { return false }
    FileHandle.standardError.write(Data("MTUNL_P2P_READY\n".utf8))
    FileHandle.standardError.write(Data("MTUNL_P2P_RELAY\n".utf8))
    if mode == "master" {
        FileHandle.standardError.write(Data("MTUNL_P2P_PEER_ONLINE \(peer.ip)\n".utf8))
    }
    relay(tcp, prepared.fd,
          direct4: peer.directKeys.flatMap(NATDirect.init(keys:)),
          direct6: peer.directKeys.flatMap(IPv6Direct.init(keys:)))
    if mode == "master" {
        FileHandle.standardError.write(Data("MTUNL_P2P_PEER_OFFLINE \(peer.ip)\n".utf8))
    }
    close(tcp)
    return true
}

if mode == "master" {
    guard let prepared = prepareAuthorizedUTun(ip: virtualIP) else { fail("UTUN_PERMISSION_DENIED") }
    var routeInstalled = false
    guard let listener = listenSocket(port: localAddress.port) else {
        fail("LISTEN_FAILED")
    }
    FileHandle.standardError.write(Data("MTUNL_P2P_LISTENING\n".utf8))
    while true {
        var address = sockaddr()
        var length = socklen_t(MemoryLayout<sockaddr>.size)
        let tcp = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.accept(listener, $0, &length)
            }
        }
        if tcp < 0 { continue }
        if setReadTimeout(tcp, seconds: 5),
           let peer = authenticate(tcp, master: true, key: key, localIP: virtualIP) {
            guard let whitelist = expectedPeerIP,
                  peerIPAllowed(peer.ip, whitelist: whitelist),
                  !(bannedPeerIP?.split(separator: ",").map(String.init).contains(peer.ip) ?? false) else {
                close(tcp)
                FileHandle.standardError.write(Data("MTUNL_P2P_PEER_IP_MISMATCH\n".utf8))
                continue
            }
            guard runSession(tcp, peer: peer, prepared: prepared, routeInstalled: &routeInstalled) else {
                close(tcp)
                FileHandle.standardError.write(Data("MTUNL_P2P_REMOTE_ROUTE_NOT_READY\n".utf8))
                continue
            }
            routeInstalled = false
            FileHandle.standardError.write(Data("MTUNL_P2P_AWAITING_PEER\n".utf8))
        } else {
            FileHandle.standardError.write(Data("MTUNL_P2P_AUTH_FAILED\n".utf8))
            close(tcp)
        }
    }
} else {
    var peerPrepared: PreparedUTun?
    var routeInstalled = false
    FileHandle.standardError.write(Data("MTUNL_P2P_AWAITING_MASTER\n".utf8))
    while true {
        if let tcp = connectSocket(port: localAddress.port) {
            // A local SSH forward can accept before its remote target exists.
            guard setReadTimeout(tcp, seconds: 5),
                  let magic = receiveExact(tcp, count: helloMagic.count) else {
                close(tcp)
                Thread.sleep(forTimeInterval: 1)
                continue
            }
            guard magic == helloMagic else { fail("INCOMPATIBLE_PEER") }
            guard let rest = receiveExact(tcp, count: helloSize - magic.count),
                  let peer = authenticate(tcp, master: false, key: key, localIP: virtualIP,
                                              initialHello: magic + rest) else { fail("AUTH_FAILED") }
            guard peer.ip == expectedMasterIP else { fail("MASTER_IP_MISMATCH") }
            guard let prepared = peerPrepared ?? prepareAuthorizedUTun(ip: virtualIP) else { fail("UTUN_PERMISSION_DENIED") }
            peerPrepared = prepared
            if runSession(tcp, peer: peer, prepared: prepared, routeInstalled: &routeInstalled) {
                FileHandle.standardError.write(Data("MTUNL_P2P_AWAITING_MASTER\n".utf8))
            } else {
                close(tcp)
                continue
            }
        }
        Thread.sleep(forTimeInterval: 1)
    }
}
#else
FileHandle.standardError.write(Data("MTUNL_P2P_ONLY_MACOS".utf8))
exit(1)
#endif
