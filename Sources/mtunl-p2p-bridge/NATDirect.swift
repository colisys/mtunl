#if os(macOS)
import CryptoKit
import Darwin
import Foundation
import Security

struct NATIPv4Endpoint: Equatable {
    let address: Data
    let port: UInt16

    init?(address: Data, port: UInt16) {
        guard NATIPv4Endpoint.isValidAddress(address), port != 0 else { return nil }
        self.address = address
        self.port = port
    }

    init?(address: String, port: UInt16) {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(4)
        for part in parts {
            guard let value = UInt8(part) else { return nil }
            bytes.append(value)
        }
        self.init(address: Data(bytes), port: port)
    }

    static func isValidAddress(_ address: Data) -> Bool {
        guard address.count == 4 else { return false }
        let bytes = Array(address)
        // Reject unspecified, loopback, multicast, broadcast, link-local, and documentation ranges.
        if bytes[0] == 0 || bytes[0] == 127 || bytes[0] >= 224 { return false }
        if bytes[0] == 169 && bytes[1] == 254 { return false }
        if bytes[0] == 100 && (64...127).contains(Int(bytes[1])) { return false }
        if bytes == [192, 0, 2, 0] || bytes == [198, 51, 100, 0] || bytes == [203, 0, 113, 0] { return false }
        if bytes[0] == 192 && bytes[1] == 0 && bytes[2] == 2 { return false }
        if bytes[0] == 198 && bytes[1] == 51 && bytes[2] == 100 { return false }
        if bytes[0] == 203 && bytes[1] == 0 && bytes[2] == 113 { return false }
        if bytes == [255, 255, 255, 255] { return false }
        return true
    }

    static func isPrivate(_ address: Data) -> Bool {
        guard address.count == 4 else { return false }
        let bytes = Array(address)
        return bytes[0] == 10
            || (bytes[0] == 172 && (16...31).contains(Int(bytes[1])))
            || (bytes[0] == 192 && bytes[1] == 168)
    }

    static func isPublic(_ address: Data) -> Bool {
        isValidAddress(address) && !isPrivate(address)
    }

    var string: String {
        Array(address).map(String.init).joined(separator: ".")
    }

    var socketAddress: sockaddr_in {
        var result = sockaddr_in()
        result.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        result.sin_family = sa_family_t(AF_INET)
        result.sin_port = port.bigEndian
        address.withUnsafeBytes { source in
            withUnsafeMutableBytes(of: &result.sin_addr) { destination in
                destination.copyBytes(from: source)
            }
        }
        return result
    }
}

struct STUNResult: Equatable {
    let transaction: Data
    let endpoint: NATIPv4Endpoint
}

enum NATSTUN {
    static let bindingRequest: UInt16 = 0x0001
    static let bindingSuccessResponse: UInt16 = 0x0101
    static let magicCookie: UInt32 = 0x2112A442
    static let xorMappedAddress: UInt16 = 0x0020
    static let mappedAddress: UInt16 = 0x0001

    static func transaction() -> Data? {
        var bytes = [UInt8](repeating: 0, count: 12)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        return Data(bytes)
    }

    static func bindingRequest(transaction: Data) -> Data? {
        guard transaction.count == 12 else { return nil }
        var result = Data([0, 1, 0, 0])
        var cookie = magicCookie.bigEndian
        withUnsafeBytes(of: &cookie) { result.append(contentsOf: $0) }
        result.append(transaction)
        return result
    }

    static func parseBindingResponse(_ response: Data, transaction: Data? = nil) -> NATIPv4Endpoint? {
        guard response.count >= 20 else { return nil }
        let bytes = Array(response)
        let type = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
        let length = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        guard type == bindingSuccessResponse,
              Int(length) <= response.count - 20,
              bytes[4...7] == [0x21, 0x12, 0xa4, 0x42] else { return nil }
        if let transaction {
            guard Data(bytes[8..<20]) == transaction else { return nil }
        }
        var cursor = 20
        let end = 20 + Int(length)
        while cursor + 4 <= end {
            let attributeType = UInt16(bytes[cursor]) << 8 | UInt16(bytes[cursor + 1])
            let attributeLength = Int(UInt16(bytes[cursor + 2]) << 8 | UInt16(bytes[cursor + 3]))
            cursor += 4
            guard cursor + attributeLength <= end else { return nil }
            let value = Data(bytes[cursor..<(cursor + attributeLength)])
            cursor += (attributeLength + 3) & ~3

            if attributeType == xorMappedAddress, value.count >= 8 {
                let family = value[1]
                guard family == 0x01 else { continue }
                let port = (UInt16(value[2]) << 8 | UInt16(value[3])) ^ UInt16(magicCookie >> 16)
                let xorBytes = Array(value[4..<8])
                let cookieBytes = withUnsafeBytes(of: magicCookie.bigEndian) { Array($0) }
                let address = Data((0..<4).map { xorBytes[$0] ^ cookieBytes[$0] })
                if let endpoint = NATIPv4Endpoint(address: address, port: port) {
                    return endpoint
                }
            } else if attributeType == mappedAddress, value.count >= 8 {
                let family = value[1]
                guard family == 0x01 else { continue }
                let port = UInt16(value[2]) << 8 | UInt16(value[3])
                if let endpoint = NATIPv4Endpoint(address: Data(value[4..<8]), port: port) {
                    return endpoint
                }
            }
        }
        return nil
    }
}

final class NATDirect: @unchecked Sendable {
    static let maxPacket = 1180

    private enum CandidateKind: UInt8 {
        case udpPrivate = 0
        case udpPublic = 1
        case tcpPrivate = 2
        case tcpPublic = 3
    }

    private struct Candidate: Equatable {
        let endpoint: NATIPv4Endpoint
        let kind: CandidateKind
        var encoded: Data {
            endpoint.address + Data([UInt8(endpoint.port >> 8), UInt8(endpoint.port & 0xff), kind.rawValue])
        }
    }

    private let udpFD: Int32
    private let udpPort: UInt16
    private let tcpListenerFD: Int32
    private let tcpPort: UInt16
    private let keys: DirectKeys
    private let lock = NSLock()
    private var localPrivate: [Candidate] = []
    private var mappedPublic: NATIPv4Endpoint?
    private var remoteUDP: [NATIPv4Endpoint] = []
    private var remoteTCP: [NATIPv4Endpoint] = []
    private var udpActive: NATIPv4Endpoint?
    private var tcpActiveFD: Int32?
    private var tcpVerifiedAt: TimeInterval = 0
    private var tcpReadBuffer = Data()
    private var tcpReplay = ReplayWindow()
    private var tcpSequence: UInt64 = 0
    private var tcpChallengeNonce = Data()
    private var tcpChallengeAt: TimeInterval = 0
    private var udpVerifiedAt: TimeInterval = 0
    private var udpChallenge = Data()
    private var udpChallengeAt: TimeInterval = 0
    private var udpSequence: UInt64 = 0
    private var udpReplay = ReplayWindow()
    private var updateSequence: UInt64 = 0
    private var lastUpdateReceived: UInt64 = 0
    private var tcpPending: [Int32: TimeInterval] = [:]
    private var pendingTCPAttempts: TimeInterval = 0
    private var stunTransactions: [Data: TimeInterval] = [:]

    init?(keys: DirectKeys) {
        let udp = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard udp >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(udp, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var udpAddress = sockaddr_in()
        udpAddress.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        udpAddress.sin_family = sa_family_t(AF_INET)
        udpAddress.sin_port = 0
        guard withUnsafePointer(to: &udpAddress, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(udp, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }) == 0 else { close(udp); return nil }
        var udpLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard withUnsafeMutablePointer(to: &udpAddress, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(udp, $0, &udpLength)
            }
        }) == 0, fcntl(udp, F_SETFL, O_NONBLOCK) == 0 else { close(udp); return nil }

        let tcp = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard tcp >= 0 else { close(udp); return nil }
        setsockopt(tcp, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var tcpAddress = sockaddr_in()
        tcpAddress.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        tcpAddress.sin_family = sa_family_t(AF_INET)
        tcpAddress.sin_port = 0
        guard withUnsafePointer(to: &tcpAddress, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(tcp, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }) == 0, Darwin.listen(tcp, 8) == 0,
              fcntl(tcp, F_SETFL, O_NONBLOCK) == 0 else { close(tcp); close(udp); return nil }
        var tcpLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard withUnsafeMutablePointer(to: &tcpAddress, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(tcp, $0, &tcpLength)
            }
        }) == 0 else { close(tcp); close(udp); return nil }

        udpFD = udp
        udpPort = UInt16(bigEndian: udpAddress.sin_port)
        tcpListenerFD = tcp
        tcpPort = UInt16(bigEndian: tcpAddress.sin_port)
        self.keys = keys
    }

    deinit {
        close(udpFD)
        close(tcpListenerFD)
        lock.lock()
        if let fd = tcpActiveFD { close(fd) }
        for fd in tcpPending.keys { close(fd) }
        lock.unlock()
    }

    private func reportDirect4() {
        FileHandle.standardError.write(Data("MTUNL_P2P_DIRECT4\n".utf8))
    }

    private func reportRelay() {
        FileHandle.standardError.write(Data("MTUNL_P2P_RELAY\n".utf8))
    }

    private func counter(_ value: UInt64) -> Data {
        var network = value.bigEndian
        return withUnsafeBytes(of: &network) { Data($0) }
    }

    private func privateCandidates() -> [Candidate] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var result: [Candidate] = []
        var cursor = list
        while let node = cursor {
            let item = node.pointee
            cursor = item.ifa_next
            guard item.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  item.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let address = item.ifa_addr,
                  address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let inet = UnsafeRawPointer(address).load(as: sockaddr_in.self)
            let data = withUnsafeBytes(of: inet.sin_addr) { Data($0) }
            if NATIPv4Endpoint.isPrivate(data),
               !result.contains(where: { $0.endpoint.address == data }) {
                let udp = NATIPv4Endpoint(address: data, port: udpPort)
                let tcp = NATIPv4Endpoint(address: data, port: tcpPort)
                if let udp { result.append(Candidate(endpoint: udp, kind: .udpPrivate)) }
                if let tcp { result.append(Candidate(endpoint: tcp, kind: .tcpPrivate)) }
            }
        }
        return Array(result.prefix(16))
    }

    private func refreshLocalCandidates() -> [Candidate] {
        var candidates = privateCandidates()
        lock.lock()
        if let publicUDP = mappedPublic {
            if NATIPv4Endpoint.isPublic(publicUDP.address) {
                candidates.append(Candidate(endpoint: publicUDP, kind: .udpPublic))
                if let tcpPublic = NATIPv4Endpoint(address: publicUDP.address, port: tcpPort) {
                    candidates.append(Candidate(endpoint: tcpPublic, kind: .tcpPublic))
                }
            }
        }
        candidates = candidates.enumerated().filter { (index, candidate) in
            !candidates.prefix(index).contains(candidate)
        }.map { $0.element }
        localPrivate = candidates
        lock.unlock()
        return candidates
    }

    private func sendSTUNRequests() {
        let servers = [("stun.l.google.com", "19302"),
                       ("stun.cloudflare.com", "3478")]
        for (host, service) in servers {
            var hints = addrinfo()
            hints.ai_family = AF_INET
            hints.ai_socktype = SOCK_DGRAM
            hints.ai_protocol = IPPROTO_UDP
            var result: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, service, &hints, &result) == 0, let result else { continue }
            defer { freeaddrinfo(result) }
            var cursor: UnsafeMutablePointer<addrinfo>? = result
            while let info = cursor {
                cursor = info.pointee.ai_next
                guard info.pointee.ai_addrlen >= socklen_t(MemoryLayout<sockaddr_in>.size) else { continue }
                guard let transaction = NATSTUN.transaction(),
                      let request = NATSTUN.bindingRequest(transaction: transaction) else { continue }
                let sent = request.withUnsafeBytes { bytes in
                    sendto(udpFD, bytes.baseAddress, request.count, 0,
                           info.pointee.ai_addr, info.pointee.ai_addrlen)
                }
                if sent == request.count {
                    lock.lock()
                    stunTransactions[transaction] = ProcessInfo.processInfo.systemUptime
                    lock.unlock()
                }
                break
            }
        }
    }

    func advertise(using send: (Data) -> Bool) {
        var last: [Candidate]?
        var discoveredAt: TimeInterval = 0
        var lastSendAt: TimeInterval = 0
        while true {
            let now = ProcessInfo.processInfo.systemUptime
            if now - discoveredAt >= 10 {
                discoveredAt = now
                sendSTUNRequests()
            }
            let candidates = refreshLocalCandidates()
            if now - lastSendAt >= 2, last != candidates {
                lock.lock()
                updateSequence &+= 1
                let revision = updateSequence
                var payload = counter(revision) + Data("MNAT".utf8)
                payload.append(UInt8(min(candidates.count, 64)))
                for candidate in candidates.prefix(64) { payload.append(candidate.encoded) }
                _ = udpActive == nil && tcpActiveFD == nil
                lock.unlock()
                if let sealed = try? ChaChaPoly.seal(payload, using: keys.updateOutbound) {
                    if send(sealed.combined) {
                        last = candidates
                        lastSendAt = now
                    } else {
                        return
                    }
                }
            }
            Thread.sleep(forTimeInterval: 1)
        }
    }

    func update(_ body: Data) {
        guard (37...2048).contains(body.count),
              let box = try? ChaChaPoly.SealedBox(combined: body),
              let payload = try? ChaChaPoly.open(box, using: keys.updateInbound),
              payload.count >= 13 else { return }

        // Existing IPv6Direct updates deliberately do not match the MNAT discriminator.
        guard payload.count >= 12, Data(payload[8..<12]) == Data("MNAT".utf8) else { return }
        let revision = payload.prefix(8).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
        let count = Int(payload[12])
        guard count <= 64, payload.count == 13 + count * 7 else { return }
        var udp: [NATIPv4Endpoint] = []
        var tcp: [NATIPv4Endpoint] = []
        for index in stride(from: 13, to: payload.count, by: 7) {
            let address = Data(payload[index..<(index + 4)])
            let port = UInt16(payload[index + 4]) << 8 | UInt16(payload[index + 5])
            guard let endpoint = NATIPv4Endpoint(address: address, port: port),
                  let kind = CandidateKind(rawValue: payload[index + 6]) else { return }
            switch kind {
            case .udpPrivate, .udpPublic: if !udp.contains(endpoint) { udp.append(endpoint) }
            case .tcpPrivate, .tcpPublic: if !tcp.contains(endpoint) { tcp.append(endpoint) }
            }
        }
        lock.lock(); defer { lock.unlock() }
        guard revision > lastUpdateReceived else { return }
        lastUpdateReceived = revision
        remoteUDP = udp
        remoteTCP = tcp
        udpChallenge = Data()
        udpChallengeAt = 0
    }

    private func sendUDPEndpoints(_ type: UInt8, _ body: Data, to endpoints: [NATIPv4Endpoint]) {
        guard !endpoints.isEmpty, udpSequence < UInt64.max else { return }
        udpSequence &+= 1
        guard let box = try? ChaChaPoly.seal(counter(udpSequence) + Data([type]) + body, using: keys.outbound) else { return }
        let data = box.combined
        for endpoint in endpoints {
            var destination = endpoint.socketAddress
            _ = withUnsafePointer(to: &destination) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    data.withUnsafeBytes { bytes in
                        sendto(udpFD, bytes.baseAddress, data.count, 0, address,
                               socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
    }

    func sendPacket(_ packet: Data) -> Bool {
        guard packet.count >= 20, packet.count <= Self.maxPacket else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock(); defer { lock.unlock() }
        if let active = udpActive, now - udpVerifiedAt < 6 {
            sendUDPEndpoints(3, packet, to: [active])
            return true
        }
        if udpActive != nil { udpActive = nil }
        if let fd = tcpActiveFD, now - tcpVerifiedAt < 6 {
            if sendTCPPacket(fd, packet) { return true }
        }
        if tcpActiveFD != nil { closeTCPActiveLocked() }
        return false
    }

    private func consumeUDP(_ data: Data, from endpoint: NATIPv4Endpoint) -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard !remoteUDP.isEmpty,
              remoteUDP.contains(endpoint),
              let box = try? ChaChaPoly.SealedBox(combined: data),
              let payload = try? ChaChaPoly.open(box, using: keys.inbound),
              payload.count >= 9 else { return nil }
        let sequence = payload.prefix(8).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
        guard udpReplay.accept(sequence) else { return nil }
        let body = Data(payload.dropFirst(9))
        switch payload[8] {
        case 1 where body.count == 16:
            sendUDPEndpoints(2, body, to: [endpoint])
        case 2 where body.count == 16 && body == udpChallenge:
            udpVerifiedAt = ProcessInfo.processInfo.systemUptime
            udpChallenge = Data()
            let wasInactive = udpActive == nil
            udpActive = endpoint
            if wasInactive { reportDirect4() }
        case 3 where body.count >= 20:
            udpVerifiedAt = ProcessInfo.processInfo.systemUptime
            return body
        default:
            break
        }
        return nil
    }

    private func randomNonce() -> Data? {
        var nonce = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, nonce.count, &nonce) == errSecSuccess else { return nil }
        return Data(nonce)
    }

    private func sealTCP(_ type: UInt8, _ body: Data, sequence: inout UInt64) -> Data? {
        guard sequence < UInt64.max else { return nil }
        sequence &+= 1
        return try? ChaChaPoly.seal(counter(sequence) + Data([type]) + body, using: keys.outbound).combined
    }

    private func sendTCPFrame(_ fd: Int32, _ frame: Data) -> Bool {
        var length = UInt32(frame.count).bigEndian
        var bytes = Data()
        withUnsafeBytes(of: &length) { bytes.append(contentsOf: $0) }
        bytes.append(frame)
        var offset = 0
        while offset < bytes.count {
            let sent = bytes.withUnsafeBytes { ptr in
                send(fd, ptr.baseAddress!.advanced(by: offset), bytes.count - offset, MSG_NOSIGNAL)
            }
            if sent > 0 { offset += sent; continue }
            if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                Thread.sleep(forTimeInterval: 0.001)
                continue
            }
            return false
        }
        return true
    }

    private func sendTCPChallenge(_ fd: Int32) {
        guard let nonce = randomNonce() else { return }
        var seq = tcpSequence
        guard let frame = sealTCP(1, nonce, sequence: &seq) else { return }
        tcpSequence = seq
        if sendTCPFrame(fd, frame) {
            tcpChallengeNonce = nonce
            tcpChallengeAt = ProcessInfo.processInfo.systemUptime
        }
    }

    private func sendTCPPacket(_ fd: Int32, _ packet: Data) -> Bool {
        guard packet.count <= Self.maxPacket else { return false }
        var sequence = tcpSequence
        guard let frame = sealTCP(3, packet, sequence: &sequence) else { return false }
        tcpSequence = sequence
        return sendTCPFrame(fd, frame)
    }

    private func closeTCPActiveLocked() {
        if let fd = tcpActiveFD {
            close(fd)
            tcpActiveFD = nil
        }
        tcpReadBuffer = Data()
        tcpVerifiedAt = 0
    }

    private func startTCPConnectionsLocked(now: TimeInterval) {
        guard now - pendingTCPAttempts >= 2, !remoteTCP.isEmpty else { return }
        pendingTCPAttempts = now
        for endpoint in remoteTCP.prefix(8) {
            let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else { continue }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            var destination = endpoint.socketAddress
            let result = withUnsafePointer(to: &destination) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if result == 0 {
                tcpActiveFD = fd
                tcpVerifiedAt = 0
                tcpReadBuffer = Data()
                sendTCPChallenge(fd)
            } else if errno == EINPROGRESS {
                tcpPending[fd] = now
            } else {
                close(fd)
            }
        }
    }

    private func consumeTCPFrame(_ frame: Data) -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard let fd = tcpActiveFD,
              let box = try? ChaChaPoly.SealedBox(combined: frame),
              let payload = try? ChaChaPoly.open(box, using: keys.inbound),
              payload.count >= 9 else { return nil }
        let sequence = payload.prefix(8).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
        guard tcpReplay.accept(sequence) else { return nil }
        let body = Data(payload.dropFirst(9))
        switch payload[8] {
        case 1 where body.count == 16:
            var sequence = tcpSequence
            if let response = sealTCP(2, body, sequence: &sequence) {
                tcpSequence = sequence
                if sendTCPFrame(fd, response) {
                    tcpVerifiedAt = ProcessInfo.processInfo.systemUptime
                    reportDirect4()
                }
            }
        case 2 where body.count == 16 && body == tcpChallengeNonce:
            tcpVerifiedAt = ProcessInfo.processInfo.systemUptime
            tcpChallengeNonce = Data()
            tcpReadBuffer = Data()
            reportDirect4()
        case 3 where body.count >= 20:
            tcpVerifiedAt = ProcessInfo.processInfo.systemUptime
            return body
        default:
            break
        }
        return nil
    }

    private func pollAndAcceptTCP() {
        while true {
            var address = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let fd = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(tcpListenerFD, $0, &length)
                }
            }
            if fd < 0 { return }
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            lock.lock()
            if let old = tcpActiveFD { close(old) }
            tcpActiveFD = fd
            tcpVerifiedAt = 0
            tcpReadBuffer = Data()
            lock.unlock()
            sendTCPChallenge(fd)
        }
    }

    func receivePackets(_ deliver: (Data) -> Void) {
        let udpPoll = pollfd(fd: udpFD, events: Int16(POLLIN), revents: 0)
        let tcpPoll = pollfd(fd: tcpListenerFD, events: Int16(POLLIN), revents: 0)
        var udpBuffer = [UInt8](repeating: 0, count: 65535)

        while true {
            let now = ProcessInfo.processInfo.systemUptime
            lock.lock()
            if udpActive != nil, now - udpVerifiedAt >= 6 {
                udpActive = nil
                if tcpActiveFD == nil { reportRelay() }
            }
            if tcpActiveFD != nil, now - tcpVerifiedAt >= 6 {
                closeTCPActiveLocked()
                if udpActive == nil { reportRelay() }
            }
            lock.unlock()

            pollAndAcceptTCP()
            lock.lock()
            startTCPConnectionsLocked(now: now)
            lock.unlock()

            if now - udpChallengeAt >= 2,
               !remoteUDP.isEmpty {
                lock.lock()
                if let nonce = randomNonce(), udpChallenge != nonce {
                    udpChallenge = nonce
                    udpChallengeAt = now
                    sendUDPEndpoints(1, nonce, to: remoteUDP)
                }
                lock.unlock()
            }

            lock.lock()
            if let tcpFD = tcpActiveFD,
               now - tcpChallengeAt >= 2,
               now - tcpVerifiedAt < 6 {
                sendTCPChallenge(tcpFD)
            }
            lock.unlock()

            if !tcpPending.isEmpty {
                var pendingFDs = [pollfd]()
                lock.lock()
                let pendingSnapshot = tcpPending
                lock.unlock()
                for (fd, started) in pendingSnapshot {
                    pendingFDs.append(pollfd(fd: fd, events: Int16(POLLOUT), revents: 0))
                    if now - started >= 4 {
                        lock.lock(); tcpPending.removeValue(forKey: fd); lock.unlock(); close(fd)
                    }
                }
                if !pendingFDs.isEmpty {
                    _ = poll(&pendingFDs, nfds_t(pendingFDs.count), 20)
                    for descriptor in pendingFDs {
                        guard descriptor.revents != 0 else { continue }
                        var error: Int32 = 0
                        var length = socklen_t(MemoryLayout<Int32>.size)
                        let okay = getsockopt(descriptor.fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0 && error == 0
                        lock.lock(); tcpPending.removeValue(forKey: descriptor.fd); lock.unlock()
                        if okay {
                            lock.lock()
                            if tcpActiveFD == nil {
                                tcpActiveFD = descriptor.fd
                                tcpReadBuffer = Data()
                            } else {
                                close(descriptor.fd)
                            }
                            lock.unlock()
                            if tcpActiveFD == descriptor.fd { sendTCPChallenge(descriptor.fd) }
                        } else {
                            close(descriptor.fd)
                        }
                    }
                }
            }

            var descriptors = [udpPoll, tcpPoll]
            lock.lock()
            if let fd = tcpActiveFD { descriptors.append(pollfd(fd: fd, events: Int16(POLLIN), revents: 0)) }
            lock.unlock()
            let ready = poll(&descriptors, nfds_t(descriptors.count), 200)
            if ready > 0 {
                if descriptors[0].revents & Int16(POLLIN) != 0 {
                    while true {
                        var source = sockaddr_in()
                        var sourceLength = socklen_t(MemoryLayout<sockaddr_in>.size)
                        let capacity = udpBuffer.count
                        let count = withUnsafeMutablePointer(to: &source) { pointer in
                            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                                udpBuffer.withUnsafeMutableBytes { bytes in
                                    recvfrom(udpFD, bytes.baseAddress, capacity, 0, address, &sourceLength)
                                }
                            }
                        }
                        if count <= 0 { break }
                        let data = Data(udpBuffer.prefix(count))
                        if count >= 20 {
                            let bytes = Array(data)
                            if bytes.count >= 20,
                               bytes[0] == 0x1 && bytes[1] == 0x1 {
                                let transaction = Data(bytes[8..<20])
                                lock.lock()
                                let recent = stunTransactions[transaction].map { now - $0 < 6 } ?? false
                                lock.unlock()
                                if recent, let endpoint = NATSTUN.parseBindingResponse(data, transaction: transaction) {
                                    lock.lock()
                                    mappedPublic = endpoint
                                    stunTransactions.removeValue(forKey: transaction)
                                    lock.unlock()
                                }
                            } else if let endpoint = NATIPv4Endpoint(address: withUnsafeBytes(of: source.sin_addr) { Data($0) }, port: UInt16(bigEndian: source.sin_port)) {
                                if let packet = consumeUDP(data, from: endpoint) { deliver(packet) }
                            }
                        }
                    }
                }

                if descriptors[1].revents & Int16(POLLIN) != 0 { pollAndAcceptTCP() }

                if descriptors.count > 2 {
                    let descriptor = descriptors[2]
                    if descriptor.revents & Int16(POLLIN) != 0 {
                        var buffer = [UInt8](repeating: 0, count: 65535)
                        let capacity = buffer.count
                        let count = buffer.withUnsafeMutableBytes { recv(descriptor.fd, $0.baseAddress, capacity, 0) }
                        if count == 0 {
                            lock.lock(); closeTCPActiveLocked(); if udpActive == nil { reportRelay() }; lock.unlock()
                        } else if count > 0 {
                            lock.lock(); tcpReadBuffer.append(Data(buffer.prefix(count))); lock.unlock()
                            while true {
                                lock.lock()
                                guard tcpReadBuffer.count >= 4 else { lock.unlock(); break }
                                let length = tcpReadBuffer.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
                                guard length > 0, length <= 65535, tcpReadBuffer.count >= 4 + Int(length) else { lock.unlock(); break }
                                let frame = Data(tcpReadBuffer.prefix(4 + Int(length)).dropFirst(4))
                                tcpReadBuffer.removeFirst(4 + Int(length))
                                lock.unlock()
                                if let packet = consumeTCPFrame(frame) { deliver(packet) }
                            }
                        } else if errno != EAGAIN && errno != EWOULDBLOCK {
                            lock.lock(); closeTCPActiveLocked(); if udpActive == nil { reportRelay() }; lock.unlock()
                        }
                    }
                }
            }
        }
    }
}
#endif
