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

private func parseLocal(_ value: String) -> (host: String, port: UInt16)? {
    guard let colon = value.lastIndex(of: ":") else { return nil }
    let host = String(value[..<colon])
    let portText = String(value[value.index(after: colon)...])
    guard let port = UInt16(portText), port > 0, host == "127.0.0.1" else { return nil }
    return (host, port)
}

private func psk(_ key: Data) -> SymmetricKey { SymmetricKey(data: key) }

private func hmacHex(_ key: Data, _ data: Data) -> Data {
    Data(HMAC<SHA256>.authenticationCode(for: data, using: psk(key)))
}

private func authenticate(_ socket: Int32, mode: String, key: Data, initialNonce: Data? = nil) -> Bool {
    if mode == "master" {
        var nonce = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, nonce.count, &nonce) == errSecSuccess else { return false }
        let nonceM = Data(nonce)
        guard sendAll(socket, nonceM),
              let nonceP = receiveExact(socket, count: 32),
              let proofP = receiveExact(socket, count: 32) else { return false }
        guard hmacHex(key, nonceM + nonceP) == proofP else { return false }
        let proofM = hmacHex(key, nonceP + nonceM)
        return sendAll(socket, proofM)
    } else {
        guard let nonceM = initialNonce else { return false }
        var nonce = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, nonce.count, &nonce) == errSecSuccess else { return false }
        let nonceP = Data(nonce)
        let proofP = hmacHex(key, nonceM + nonceP)
        guard sendAll(socket, nonceP), sendAll(socket, proofP),
              let proofM = receiveExact(socket, count: 32) else { return false }
        return hmacHex(key, nonceP + nonceM) == proofM
    }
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

private func relay(_ tcp: Int32, _ utun: Int32) {
    let utunToTCP = DispatchQueue(label: "mtunl.p2p.utun")
    let tcpToUTun = DispatchQueue(label: "mtunl.p2p.tcp")
    let finished = DispatchSemaphore(value: 0)

    utunToTCP.async {
        var buffer = [UInt8](repeating: 0, count: 65535)
        while true {
            let size = buffer.count
            let count = buffer.withUnsafeMutableBytes { ptr in
                recv(utun, ptr.baseAddress, size, 0)
            }
            if count <= 0 { break }
            let packet: Data
            if count >= 8,
               buffer[0] == 0, buffer[1] == 0, buffer[2] == 0,
               (buffer[3] == 2 || buffer[3] == 30) {
                packet = Data(buffer[4..<count])
            } else {
                packet = Data(bytes: buffer, count: count)
            }
            if !sendFrame(tcp, packet) { break }
        }
        finished.signal()
    }

    tcpToUTun.async {
        while let packet = readFrame(tcp) {
            var framed = Data([0, 0, 0, 2])
            framed.append(packet)
            framed.withUnsafeBytes { ptr in
                _ = send(utun, ptr.baseAddress, framed.count, 0)
            }
        }
        finished.signal()
    }

    finished.wait()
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
let keyFrame = readExact(.standardInput, count: 4)
guard let keyFrame,
      keyFrame.count == 4 else { fail("INVALID_PSK_FRAME") }
let keyLength = keyFrame.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
guard keyLength > 0, keyLength <= 1023,
      let key = readExact(.standardInput, count: Int(keyLength)) else { fail("INVALID_PSK") }

guard let utun = authorizedUTun(ip: virtualIP) else { fail("UTUN_PERMISSION_DENIED") }

if mode == "master" {
    guard let listener = listenSocket(port: localAddress.port) else {
        close(utun)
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
        if authenticate(tcp, mode: mode, key: key) {
            FileHandle.standardError.write(Data("MTUNL_P2P_READY\n".utf8))
            relay(tcp, utun)
        } else {
            FileHandle.standardError.write(Data("MTUNL_P2P_AUTH_FAILED\n".utf8))
            close(tcp)
            continue
        }
        close(tcp)
    }
} else {
    FileHandle.standardError.write(Data("MTUNL_P2P_AWAITING_MASTER\n".utf8))
    while true {
        if let tcp = connectSocket(port: localAddress.port) {
            // A local SSH forward can accept before its remote target exists.
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            let timeSize = socklen_t(MemoryLayout<timeval>.size)
            guard setsockopt(tcp, SOL_SOCKET, SO_RCVTIMEO, &timeout, timeSize) == 0,
                  let nonce = receiveExact(tcp, count: 32) else {
                close(tcp)
                Thread.sleep(forTimeInterval: 1)
                continue
            }
            if authenticate(tcp, mode: mode, key: key, initialNonce: nonce) {
                timeout.tv_sec = 0
                guard setsockopt(tcp, SOL_SOCKET, SO_RCVTIMEO, &timeout, timeSize) == 0 else {
                    close(tcp); fail("SOCKET_FAILED")
                }
                FileHandle.standardError.write(Data("MTUNL_P2P_READY\n".utf8))
                relay(tcp, utun)
            } else {
                FileHandle.standardError.write(Data("MTUNL_P2P_AUTH_FAILED\n".utf8))
                close(tcp)
                exit(1)
            }
            close(tcp)
        }
        Thread.sleep(forTimeInterval: 1)
    }
}
#else
FileHandle.standardError.write(Data("MTUNL_P2P_ONLY_MACOS".utf8))
exit(1)
#endif
