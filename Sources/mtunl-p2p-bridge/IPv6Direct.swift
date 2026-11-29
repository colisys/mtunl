#if os(macOS)
import CryptoKit
import Darwin
import Foundation

struct DirectKeys {
    let outbound: SymmetricKey
    let inbound: SymmetricKey
    let updateOutbound: SymmetricKey
    let updateInbound: SymmetricKey

    init(secret: SymmetricKey, transcript: Data, master: Bool) {
        func derive(_ label: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: transcript,
                                   info: Data(("MTunl P2P v3 " + label).utf8), outputByteCount: 32)
        }
        let tx = master ? "master" : "peer", rx = master ? "peer" : "master"
        outbound = derive("udp " + tx)
        inbound = derive("udp " + rx)
        updateOutbound = derive("update " + tx)
        updateInbound = derive("update " + rx)
    }
}

struct ReplayWindow {
    private var highest: UInt64 = 0
    private var seen: UInt64 = 0

    mutating func accept(_ sequence: UInt64) -> Bool {
        guard sequence != 0 else { return false }
        if sequence > highest {
            let gap = sequence - highest
            seen = (gap < 64 ? seen << gap : 0) | 1
            highest = sequence
            return true
        }
        let gap = highest - sequence
        guard gap < 64, (seen & (1 << gap)) == 0 else { return false }
        seen |= 1 << gap
        return true
    }
}

private struct Endpoint: Equatable {
    let address: Data
    let port: UInt16
    static let size = 18

    static func isPublic(_ address: Data) -> Bool {
        let bytes = Array(address)
        // Global unicast only; exclude the documentation prefix as well.
        return bytes.count == 16 && bytes[0] & 0xe0 == 0x20
            && Array(bytes.prefix(4)) != [0x20, 0x01, 0x0d, 0xb8]
    }

    var encoded: Data {
        address + Data([UInt8(port >> 8), UInt8(port & 0xff)])
    }

    var socketAddress: sockaddr_in6 {
        var result = sockaddr_in6()
        result.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        result.sin6_family = sa_family_t(AF_INET6)
        result.sin6_port = port.bigEndian
        _ = withUnsafeMutableBytes(of: &result.sin6_addr) { address.copyBytes(to: $0) }
        return result
    }

    init?(address: Data, port: UInt16) {
        guard Self.isPublic(address), port != 0 else { return nil }
        self.address = address
        self.port = port
    }

    init?(_ socket: sockaddr_in6) {
        self.init(address: withUnsafeBytes(of: socket.sin6_addr) { Data($0) }, port: UInt16(bigEndian: socket.sin6_port))
    }

    static func candidates(port: UInt16) -> [Endpoint]? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var endpoints: [Endpoint] = []
        var cursor = list
        while let node = cursor {
            let item = node.pointee
            cursor = item.ifa_next
            guard item.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  item.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let address = item.ifa_addr, address.pointee.sa_family == AF_INET6 else { continue }
            let ipv6 = UnsafeRawPointer(address).load(as: sockaddr_in6.self)
            if let endpoint = Endpoint(address: withUnsafeBytes(of: ipv6.sin6_addr) { Data($0) }, port: port),
               !endpoints.contains(endpoint) { endpoints.append(endpoint) }
        }
        return Array(endpoints.sorted { $0.address.lexicographicallyPrecedes($1.address) }.prefix(8))
    }
}

/// The SSH stream stays open for authenticated candidate updates and relay traffic.
/// UDP is used only after an authenticated probe has made a round trip.
final class IPv6Direct: @unchecked Sendable {
    static let maxPacket = 1180 // Payload plus 37 bytes of framing and 48 bytes of IPv6/UDP headers.
    private let fd: Int32
    private let port: UInt16
    private let keys: DirectKeys
    private let lock = NSLock()
    private var local: [Endpoint] = []
    private var remote: [Endpoint] = []
    private var active: Endpoint?
    private var verifiedAt: TimeInterval = 0
    private var challenge = Data()
    private var challengeAt: TimeInterval = 0
    private var sequence: UInt64 = 0
    private var replay = ReplayWindow()
    private var updateSequence: UInt64 = 0
    private var lastUpdateReceived: UInt64 = 0

    init?(keys: DirectKeys) {
        let fd = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        var onlyIPv6: Int32 = 1
        guard setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &onlyIPv6, socklen_t(MemoryLayout<Int32>.size)) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              withUnsafeMutablePointer(to: &address, { ptr in
                  ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                      Darwin.bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
                  }
              }) else { close(fd); return nil }
        self.fd = fd
        self.port = UInt16(bigEndian: address.sin6_port)
        self.keys = keys
    }

    deinit { close(fd) }

    private func report(_ endpoint: Endpoint?) {
        if (active == nil) != (endpoint == nil) {
            let event = endpoint == nil ? "MTUNL_P2P_RELAY\n" : "MTUNL_P2P_DIRECT\n"
            FileHandle.standardError.write(Data(event.utf8))
        }
        active = endpoint
    }

    private func counter(_ value: UInt64) -> Data {
        var network = value.bigEndian
        return withUnsafeBytes(of: &network) { Data($0) }
    }

    func advertise(using send: (Data) -> Bool) {
        var last: [Endpoint]?
        while true {
            if let current = Endpoint.candidates(port: port), last != current {
                lock.lock()
                local = current
                challenge = Data()
                report(nil)
                lock.unlock()
                updateSequence += 1
                let payload = current.reduce(into: counter(updateSequence)) { $0.append($1.encoded) }
                guard let sealed = try? ChaChaPoly.seal(payload, using: keys.updateOutbound),
                      send(sealed.combined) else { return }
                last = current
            }
            Thread.sleep(forTimeInterval: 2)
        }
    }

    func update(_ body: Data) {
        guard (36...180).contains(body.count),
              let box = try? ChaChaPoly.SealedBox(combined: body),
              let payload = try? ChaChaPoly.open(box, using: keys.updateInbound),
              payload.count >= 8, (payload.count - 8) % Endpoint.size == 0 else { return }
        let revision = payload.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
        var candidates: [Endpoint] = []
        for index in stride(from: 8, to: payload.count, by: Endpoint.size) {
            let port = UInt16(payload[index + 16]) << 8 | UInt16(payload[index + 17])
            guard let endpoint = Endpoint(address: Data(payload[index..<(index + 16)]), port: port) else { return }
            candidates.append(endpoint)
        }
        lock.lock(); defer { lock.unlock() }
        guard revision > lastUpdateReceived else { return }
        lastUpdateReceived = revision
        remote = candidates
        challenge = Data()
        report(nil)
    }

    private func emit(_ type: UInt8, _ body: Data, to endpoints: [Endpoint]) -> [Endpoint] {
        guard !endpoints.isEmpty, sequence < UInt64.max else { return [] }
        sequence += 1
        guard let box = try? ChaChaPoly.seal(counter(sequence) + Data([type]) + body, using: keys.outbound) else { return [] }
        let data = box.combined
        return endpoints.filter { endpoint in
            var destination = endpoint.socketAddress
            return withUnsafePointer(to: &destination) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    data.withUnsafeBytes { bytes in
                        sendto(fd, bytes.baseAddress, data.count, 0, address,
                               socklen_t(MemoryLayout<sockaddr_in6>.size)) == data.count
                    }
                }
            }
        }
    }

    func sendPacket(_ packet: Data) -> Bool {
        guard packet.count <= Self.maxPacket else { return false }
        lock.lock(); defer { lock.unlock() }
        guard let active, ProcessInfo.processInfo.systemUptime - verifiedAt < 6 else {
            report(nil)
            return false
        }
        if !emit(3, packet, to: [active]).isEmpty { return true }
        report(nil)
        return false
    }

    private func tick(_ now: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        if active != nil, now - verifiedAt >= 6 { report(nil) }
        guard !local.isEmpty, !remote.isEmpty, now - challengeAt >= 2 else { return }
        challenge = withUnsafeBytes(of: UUID().uuid) { Data($0) }
        challengeAt = now
        _ = emit(1, challenge, to: remote)
    }

    func receivePackets(_ deliver: (Data) -> Void) {
        var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: Self.maxPacket + 38)
        while true {
            tick(ProcessInfo.processInfo.systemUptime)
            let ready = poll(&pollFD, 1, 200)
            if ready < 0 && errno != EINTR || pollFD.revents & Int16(POLLNVAL) != 0 {
                lock.lock(); report(nil); lock.unlock()
                return
            }
            guard ready > 0 else { continue }
            var source = sockaddr_in6()
            var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
            let count = withUnsafeMutablePointer(to: &source) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    let capacity = buffer.count
                    return buffer.withUnsafeMutableBytes { recvfrom(fd, $0.baseAddress, capacity, 0, address, &length) }
                }
            }
            guard (37...(Self.maxPacket + 37)).contains(count), let endpoint = Endpoint(source) else { continue }
            if let packet = consume(Data(buffer.prefix(count)), from: endpoint) { deliver(packet) }
        }
    }

    private func consume(_ data: Data, from endpoint: Endpoint) -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard !local.isEmpty, remote.contains(endpoint),
              let box = try? ChaChaPoly.SealedBox(combined: data),
              let payload = try? ChaChaPoly.open(box, using: keys.inbound), payload.count >= 9 else { return nil }
        let sequence = payload.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
        guard replay.accept(sequence) else { return nil }
        let body = Data(payload.dropFirst(9))
        switch payload[8] {
        case 1 where body.count == 16:
            _ = emit(2, body, to: [endpoint])
        case 2 where body.count == 16 && body == challenge:
            verifiedAt = ProcessInfo.processInfo.systemUptime
            report(endpoint)
            challenge = Data()

        case 3 where body.count >= 20:
            return body
        default: break
        }
        return nil
    }
}
#endif
