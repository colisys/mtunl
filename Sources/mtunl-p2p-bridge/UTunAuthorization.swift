#if os(macOS)
import Darwin
import Foundation

private func endpoint(_ token: String) -> String { "/private/tmp/mtunl-\(token)/fd" }

private func unixAddress(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else { return -1 }
    withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }
    return withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
}

private func peerIs(_ fd: Int32, _ expected: uid_t) -> Bool {
    var uid: uid_t = 0, gid: gid_t = 0
    return getpeereid(fd, &uid, &gid) == 0 && uid == expected
}

// Darwin CMSG_SPACE(sizeof(int)) and CMSG_LEN(sizeof(int)) coincide: both
// cmsghdr and the single descriptor are already multiples of four bytes.
private func transfer(_ socket: Int32, sending: Int32? = nil) -> Int32? {
    let header = MemoryLayout<cmsghdr>.size
    let size = header + MemoryLayout<Int32>.size
    return withUnsafeTemporaryAllocation(byteCount: size, alignment: MemoryLayout<cmsghdr>.alignment) { control in
        var byte: UInt8 = 1
        return withUnsafeMutablePointer(to: &byte) { data in
            var io = iovec(iov_base: data, iov_len: 1)
            return withUnsafeMutablePointer(to: &io) { iov in
                var msg = msghdr()
                msg.msg_iov = iov; msg.msg_iovlen = 1
                msg.msg_control = control.baseAddress; msg.msg_controllen = socklen_t(size)
                if let fd = sending {
                    control.storeBytes(of: cmsghdr(cmsg_len: socklen_t(size), cmsg_level: SOL_SOCKET, cmsg_type: SCM_RIGHTS), as: cmsghdr.self)
                    control.storeBytes(of: fd, toByteOffset: header, as: Int32.self)
                    return sendmsg(socket, &msg, 0) == 1 ? fd : nil
                }
                guard recvmsg(socket, &msg, 0) == 1, msg.msg_controllen == size else { return nil }
                let cmsg = control.load(as: cmsghdr.self)
                guard cmsg.cmsg_level == SOL_SOCKET, cmsg.cmsg_type == SCM_RIGHTS, cmsg.cmsg_len == size else { return nil }
                let fd = control.load(fromByteOffset: header, as: Int32.self)
                guard msg.msg_flags & MSG_CTRUNC == 0, data.pointee == 1, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
                    close(fd); return nil
                }
                return fd
            }
        }
    }
}

func runUTunWorker(_ args: [String]) -> Bool {
    guard geteuid() == 0, args.count == 6, let uuid = UUID(uuidString: args[2]), uuid.uuidString == args[2],
          let uid = uid_t(args[3]), uid != 0, uid != uid_t.max, String(uid) == args[3],
          isAddressInTen(args[4]), isAddressInTen(args[5]), args[4] != args[5] else { return false }
    alarm(10) // Includes connect and handoff even if the requester disappears.
    let sock = socket(AF_UNIX, SOCK_STREAM, 0)
    guard sock >= 0 else { return false }; defer { close(sock) }
    guard unixAddress(endpoint(args[2]), { Darwin.connect(sock, $0, $1) }) == 0, peerIs(sock, uid),
          let (fd, name) = openUTun() else { return false }; defer { close(fd) }
    // macOS installs a host route to the point-to-point destination, not to our own IP.
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
    p.arguments = [name, "inet", args[4], args[5], "netmask", "0xffffffff", "up"]
    p.environment = [:]
    do { try p.run() } catch { return false }
    let limit = ProcessInfo.processInfo.systemUptime + 4
    while p.isRunning && ProcessInfo.processInfo.systemUptime < limit { usleep(20_000) }
    if p.isRunning { kill(p.processIdentifier, SIGKILL); return false }
    return p.terminationStatus == 0 && transfer(sock, sending: fd) != nil
}

private func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

private var interrupted: sig_atomic_t = 0

func authorizedUTun(ip: String, remoteIP: String) -> Int32? {
    // Let shutdown unwind the prompt and remove the rendezvous directory.
    let oldTerm = signal(SIGTERM) { _ in interrupted = 1 }
    let oldInt = signal(SIGINT) { _ in interrupted = 1 }
    defer {
        signal(SIGTERM, oldTerm); signal(SIGINT, oldInt)
        if interrupted != 0 { exit(1) }
    }
    guard let binary = Bundle.main.executableURL?.resolvingSymlinksInPath().path,
          !binary.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
    let token = UUID().uuidString, path = endpoint(token)
    let directory = (path as NSString).deletingLastPathComponent
    guard mkdir(directory, 0o700) == 0 else { return nil }; defer { rmdir(directory) }
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    guard listener >= 0 else { return nil }; defer { close(listener) }
    guard unixAddress(path, { Darwin.bind(listener, $0, $1) }) == 0 else { return nil }; defer { unlink(path) }
    guard listen(listener, 1) == 0, fcntl(listener, F_SETFL, O_NONBLOCK) == 0 else { return nil }

    let command = "exec /usr/bin/env -i " + [binary, "--utun-worker", token, String(getuid()), ip, remoteIP].map(shellQuote).joined(separator: " ") + " </dev/null >/dev/null 2>&1"
    let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", "with timeout of 60 seconds\ndo shell script \"\(escaped)\" with administrator privileges\nend timeout"]
    p.environment = [:]; p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return nil }
    defer { if p.isRunning { p.terminate() } }
    var pollFD = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
    let limit = ProcessInfo.processInfo.systemUptime + 65
    while interrupted == 0 && ProcessInfo.processInfo.systemUptime < limit {
        let ready = poll(&pollFD, 1, 100)
        if ready < 0 && errno == EINTR { continue }
        if ready < 0 { return nil }
        if ready == 0 { if !p.isRunning { return nil }; continue }
        let sock = accept(listener, nil, nil)
        guard sock >= 0 else { continue }; defer { close(sock) }
        guard peerIs(sock, 0) else { continue }
        var wait = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
        let handoffLimit = ProcessInfo.processInfo.systemUptime + 10
        while interrupted == 0 && ProcessInfo.processInfo.systemUptime < handoffLimit {
            let n = poll(&wait, 1, 100)
            if n > 0 { return transfer(sock) }
            if n < 0 && errno != EINTR { break }
        }
        return nil
    }
    return nil
}
#endif
