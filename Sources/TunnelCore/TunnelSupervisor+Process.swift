import Foundation
import Darwin

extension TunnelSupervisor {
    // MARK: Transitions (queue-confined)

    func startLocked(_ entry: Entry) {
        entry.passwordRequestID = nil
        entry.hostKeyRequest = nil
        entry.desired = true
        if entry.process != nil {
            if entry.stopping { entry.relaunchNow = true }
            return
        }
        cancelTimers(entry)
        entry.attempts = 0
        launch(entry)
    }

    func stopLocked(_ entry: Entry) {
        entry.outage = false
        entry.outageStartedAt = nil
        if entry.state == .failed {
            entry.state = .stopped
            entry.message = nil
        }
        entry.desired = false
        entry.oneTimePassword = nil
        // The P2P key remains session-only and is reused across stop/start in this daemon process.
        entry.sshReady = false
        entry.p2pReady = false
        entry.p2pPeers.removeAll()
        entry.activeP2PPeer = nil
        entry.passwordRequestID = nil
        entry.sshTarget = nil
        entry.hostKeyRequest = nil
        entry.hostKeyEvent = nil
        entry.acceptedHostKeys.removeAll()
        entry.relaunchNow = false
        entry.retryTimer?.cancel()
        entry.retryTimer = nil
        entry.retryAt = nil
        terminateP2P(entry)
        if entry.process != nil {
            terminate(entry)
        } else {
            entry.state = .stopped
            entry.message = nil
        }
    }

    func restartLocked(_ entry: Entry) {
        guard entry.process != nil else { return startLocked(entry) }
        entry.desired = true
        entry.relaunchNow = true
        terminateP2P(entry)
        terminate(entry)
    }

    private func terminate(_ entry: Entry) {
        guard let process = entry.process, !entry.stopping else { return }
        entry.stopping = true
        process.terminate()
        let generation = entry.generation
        queue.asyncAfter(deadline: .now() + 3) {
            if entry.generation == generation, entry.process === process, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }

    func terminateP2P(_ entry: Entry) {
        guard let process = entry.p2pProcess else { return }
        entry.p2pGeneration += 1
        process.terminate()
        entry.p2pProcess = nil
        let generation = entry.p2pGeneration
        queue.asyncAfter(deadline: .now() + 3) {
            if entry.p2pGeneration == generation, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }

    func launchP2PBridge(_ entry: Entry) {
        guard entry.config.kind == .p2p,
              let key = entry.p2pPreSharedKey,
              entry.p2pProcess == nil else { return }
        let config = entry.config
        let process = Process()
        process.executableURL = URL(fileURLWithPath: p2pBridgePath)
        process.arguments = [
            "--mode", config.p2pRole == .master ? "master" : "peer",
            "--local", "127.0.0.1:\(config.listenPort)",
            "--ip", config.p2pVirtualIP,
        ]
        if config.p2pRole == .peer, let masterIP = config.p2pMasterIP {
            process.arguments! += ["--master", masterIP]
        }
        if config.p2pRole == .master, let peerIP = config.p2pPeerIP {
            process.arguments! += ["--peers", peerIP]
        }
        if config.p2pRole == .master, !entry.bannedP2PPeers.isEmpty {
            process.arguments! += ["--banned", entry.bannedP2PPeers.sorted().joined(separator: ",")]
        }
        if config.p2pIPv6Direct { process.arguments! += ["--ipv6-direct"] }
        let keyPipe = Pipe()
        process.standardInput = keyPipe
        var frame = Data()
        var size = UInt32(key.utf8.count).bigEndian
        withUnsafeBytes(of: &size) { frame.append(contentsOf: $0) }
        frame.append(contentsOf: key.utf8)
        keyPipe.fileHandleForWriting.write(frame)
        keyPipe.fileHandleForWriting.closeFile()
        frame.resetBytes(in: 0..<frame.count)
        process.standardOutput = FileHandle.nullDevice
        let errorPipe = Pipe()
        process.standardError = errorPipe
        entry.p2pGeneration += 1
        let generation = entry.p2pGeneration
        entry.p2pProcess = process
        let handle = errorPipe.fileHandleForReading
        // Serialize reading and enqueueing events, including the final drain on exit.
        let reader = DispatchQueue(label: "mtunl.p2p.events")
        handle.readabilityHandler = { [weak self, weak entry] handle in
            reader.sync {
                let data = Self.drainStderr(handle)
                guard !data.isEmpty else { return }
                self?.queue.async {
                    guard let entry, entry.p2pGeneration == generation,
                          entry.desired, !entry.stopping else { return }
                    Self.appendP2P(data, to: entry)
                }
            }
        }
        process.terminationHandler = { [weak self, weak entry] finished in
            handle.readabilityHandler = nil
            reader.sync {
                let data = Self.drainStderr(handle)
                self?.queue.async {
                    guard let self, let entry, entry.p2pGeneration == generation else { return }
                    entry.p2pProcess = nil
                    guard entry.desired, !entry.stopping else { return }
                    Self.appendP2P(data, to: entry)
                    self.failP2P(entry, reason: entry.p2pFailure
                        ?? "P2P 网桥意外退出（代码 \(finished.terminationStatus)）")
                }
            }
        }
        do {
            try process.run()
            keyPipe.fileHandleForReading.closeFile()
        } catch {
            handle.readabilityHandler = nil
            entry.p2pProcess = nil
            failP2P(entry, reason: "无法启动 P2P 虚拟网卡：\(error.localizedDescription)")
        }
    }

    private func failP2P(_ entry: Entry, reason: String) {
        entry.desired = false
        entry.relaunchNow = false
        entry.p2pPreSharedKey = nil
        entry.oneTimePassword = nil
        entry.state = .failed
        entry.message = reason
        terminate(entry)
    }

    private static func appendP2P(_ data: Data, to entry: Entry) {
        entry.p2pEventBuffer.append(data)
        while let newline = entry.p2pEventBuffer.firstIndex(of: 10) {
            let event = String(decoding: entry.p2pEventBuffer.prefix(upTo: newline), as: UTF8.self)
            entry.p2pEventBuffer.removeSubrange(...newline)
            if event.hasPrefix("MTUNL_P2P_PEER_ONLINE ") {
                let ip = event.dropFirst("MTUNL_P2P_PEER_ONLINE ".count).trimmingCharacters(in: .whitespaces)
                if !ip.isEmpty {
                    entry.activeP2PPeer = ip
                    entry.p2pPeers.removeAll { $0.virtualIP == ip }
                    entry.p2pPeers.append(P2PPeerStatus(virtualIP: ip, connected: true))
                }
                continue
            }
            if event.hasPrefix("MTUNL_P2P_PEER_OFFLINE ") {
                let ip = event.dropFirst("MTUNL_P2P_PEER_OFFLINE ".count).trimmingCharacters(in: .whitespaces)
                entry.activeP2PPeer = nil
                entry.p2pPeers.removeAll { $0.virtualIP == ip }
                continue
            }
            switch event {
            case "MTUNL_P2P_LISTENING":
                guard entry.sshReady, !entry.p2pReady else { continue }
                entry.state = .awaitingPeer
                entry.message = "房间已启动，等待加入者…"
            case "MTUNL_P2P_AWAITING_PEER":
                guard entry.sshReady, entry.p2pReady else { continue }
                entry.state = .awaitingPeer
                entry.message = "加入者已断开，房间仍运行并等待加入者重新连接…"
            case "MTUNL_P2P_AWAITING_MASTER":
                guard entry.sshReady, !entry.p2pReady else { continue }
                entry.state = .awaitingPeer
                entry.message = "尚未收到房主响应，请确认房间已启动，且 SSH 服务器与中继端口一致。"
            case "MTUNL_P2P_CONFIGURING_ROUTE":
                entry.state = .starting
                entry.message = "正在配置对端路由，请允许 macOS 管理员授权。"
            case "MTUNL_P2P_DIRECT4":
                entry.p2pTransport = .direct4
                if let ip = entry.activeP2PPeer,
                   let index = entry.p2pPeers.firstIndex(where: { $0.virtualIP == ip }) {
                    entry.p2pPeers[index].transport = .direct4
                    entry.p2pPeers[index].connected = true
                }
            case "MTUNL_P2P_DIRECT6":
                entry.p2pTransport = .direct6
                if let ip = entry.activeP2PPeer,
                   let index = entry.p2pPeers.firstIndex(where: { $0.virtualIP == ip }) {
                    entry.p2pPeers[index].transport = .direct6
                    entry.p2pPeers[index].connected = true
                }
            case "MTUNL_P2P_DIRECT": entry.p2pTransport = .direct4
            case "MTUNL_P2P_RELAY":
                entry.p2pTransport = .relay
                if let ip = entry.activeP2PPeer,
                   let index = entry.p2pPeers.firstIndex(where: { $0.virtualIP == ip }) {
                    entry.p2pPeers[index].transport = .relay
                    entry.p2pPeers[index].connected = true
                }

            case "MTUNL_P2P_READY":
                entry.p2pReady = true
                entry.message = nil
                if entry.sshReady { entry.running() }
            case "MTUNL_P2P_AUTH_FAILED":
                if entry.config.p2pRole == .master {
                    entry.message = "加入者未通过身份校验，请核对预共享密钥后重试。"
                } else {
                    entry.p2pFailure = "P2P 预共享密钥校验失败"
                }
            case "MTUNL_P2P_UTUN_PERMISSION_DENIED":
                entry.p2pFailure = "无法创建或配置虚拟网卡，请确认已允许 macOS 管理员授权"
            case "MTUNL_P2P_PEER_IP_MISMATCH":
                entry.p2pFailure = "加入者虚拟 IP 与房主配置不一致，已拒绝此错隧道或同 IP 顶号。"
            case "MTUNL_P2P_MASTER_IP_MISMATCH":
                entry.p2pFailure = "房主实际虚拟 IP 与配置不一致，请核对「房主 IP」。"
            case "MTUNL_P2P_INCOMPATIBLE_PEER":
                entry.p2pFailure = "P2P 协议不兼容，请将两台 Mac 都更新到同一版本。"
            case "MTUNL_P2P_REMOTE_ROUTE_NOT_READY":
                entry.p2pFailure = "对端未完成路由配置，请检查对端的管理员授权及错误提示。"
            case "MTUNL_P2P_PACKET_WRITE_FAILED":
                entry.p2pFailure = "无法将数据写入 P2P 虚拟网卡。"
            case "MTUNL_P2P_DISCONNECTED":
                entry.p2pFailure = "对端已断开，请重新启动房间和加入者隧道。"
            case "MTUNL_P2P_UTUN_UNAVAILABLE": entry.p2pFailure = "无法创建 macOS 虚拟网卡"
            case "MTUNL_P2P_LISTEN_FAILED": entry.p2pFailure = "无法监听 P2P 本地桥接端口，请检查端口占用"
            case "MTUNL_P2P_INVALID_ARGUMENTS": entry.p2pFailure = "P2P 网桥配置无效，请检查虚拟 IP 和端口"
            case "MTUNL_P2P_INVALID_PSK", "MTUNL_P2P_INVALID_PSK_FRAME":
                entry.p2pFailure = "P2P 网桥没有收到有效的预共享密钥，请重试"
            default: break // Do not expose arbitrary helper output.
            }
        }
        if entry.p2pEventBuffer.count > 4096 { entry.p2pEventBuffer.removeAll() }
    }

    private func cancelTimers(_ entry: Entry) {
        entry.retryTimer?.cancel()
        entry.retryTimer = nil
        entry.runningTimer?.cancel()
        entry.runningTimer = nil
        entry.retryAt = nil
    }

    private func makeTimer(after delay: TimeInterval, _ fire: @escaping () -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + delay)
        timer.setEventHandler(handler: fire)
        timer.resume()
        return timer
    }

    // MARK: Launch / exit

    func launch(_ entry: Entry) {
        guard entry.desired, entry.process == nil else { return }
        
        let passwordFallback = entry.config.sshAuthMethod == .password || entry.oneTimePassword != nil
        if entry.config.kind == .p2p {
            let bytes = Array((entry.p2pPreSharedKey ?? "").utf8)
            guard !bytes.isEmpty, bytes.count <= 1023,
                  bytes.allSatisfy({ $0 >= 32 && $0 != 127 }) else {
                entry.desired = false
                entry.state = .failed
                entry.message = "建立 P2P 连接必须提供预共享密钥"
                return
            }
        }
        let useBridge = entry.config.kind.usesSSH && (resolver == nil || entry.oneTimePassword != nil)
        entry.usesBridge = useBridge
        entry.eventBuffer.removeAll()
        entry.sshReady = false
        entry.p2pReady = false

        entry.p2pEventBuffer.removeAll()
        entry.p2pPeers.removeAll()
        entry.activeP2PPeer = nil
        entry.p2pTransport = nil
        entry.p2pFailure = nil
        entry.connectionError = nil
        entry.hostKeyEvent = nil
        let command: ToolCommand
        do {
            if let resolver {
                command = try resolver(entry.config)
            } else {
                try entry.config.validate()
                command = try CommandBuilder.command(for: entry.config, passwordFallback: passwordFallback)
            }
            if useBridge && !FileManager.default.isExecutableFile(atPath: bridgePath) {
                throw CommandBuilderError.toolNotFound("mtunl-ssh-bridge（请重新构建完整应用）")
            }
            if entry.config.kind == .p2p && !FileManager.default.isExecutableFile(atPath: p2pBridgePath) {
                throw CommandBuilderError.toolNotFound("mtunl-p2p-bridge（请重新构建完整应用）")
            }
            if let password = entry.oneTimePassword {
                let bytes = Array(password.utf8)
                guard !bytes.isEmpty, bytes.count <= 1023, bytes.allSatisfy({ $0 >= 32 && $0 != 127 }) else {
                    throw CommandBuilderError.invalidSessionPassword
                }
                // Without an observed identity the bridge would refuse the password anyway; fail here instead.
                guard entry.sshTarget != nil else { throw CommandBuilderError.unknownSSHTarget }
            }
        } catch {
            // Configuration or a missing tool: retrying cannot help.
            entry.desired = false
            entry.oneTimePassword = nil
            entry.p2pPreSharedKey = nil
            entry.state = .failed
            entry.message = error.localizedDescription
            return
        }
        let config = entry.config
        if config.kind.listensLocally, portInUse(config.bindAddress, config.listenPort) {
            return scheduleRetry(entry, reason: "本地端口 \(config.bindAddress):\(config.listenPort) 已被占用")
        }
        if config.kind.usesSSH {
            // A stale master socket from a killed process would otherwise be reused.
            // The master owning a live connection is still running, so we never get here.
            try? FileManager.default.removeItem(atPath: CommandBuilder.sshControlPath(for: config))
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: useBridge ? bridgePath : command.executable)
        var arguments = command.arguments
        if useBridge {
            var bridgeOptions: [String] = []
            for key in entry.acceptedHostKeys {
                bridgeOptions += ["--accept", key.host, key.fingerprint]
            }
            if entry.oneTimePassword != nil, let target = entry.sshTarget {
                // The bridge sends a password only when the identity ssh reports matches this exact target.
                bridgeOptions += ["--expect", target.user, target.host, target.port]
            }
            arguments = bridgeOptions + ["--"] + arguments
        }
        process.arguments = arguments
        let secretPipe = useBridge ? Pipe() : nil
        process.standardInput = secretPipe.map { $0 as Any } ?? FileHandle.nullDevice
        // Bounded frame fits before spawning: no post-spawn write/SIGPIPE race.
        if let secretPipe {
            let password = entry.oneTimePassword ?? ""
            var frame = Data()
            var size = UInt32(password.utf8.count).bigEndian
            withUnsafeBytes(of: &size) { frame.append(contentsOf: $0) }
            frame.append(contentsOf: password.utf8)
            secretPipe.fileHandleForWriting.write(frame)
            secretPipe.fileHandleForWriting.closeFile()
            frame.resetBytes(in: 0..<frame.count)
        }
        process.standardOutput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardError = pipe

        entry.generation += 1
        let generation = entry.generation
        pipe.fileHandleForReading.readabilityHandler = { [weak self, weak entry] handle in
            guard let entry else { return }
            entry.pendingEventReads.enter()
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                self?.queue.async {
                    guard entry.generation == generation else { return }
                    let hadAuthenticated = entry.sshReady
                    Self.append(data, to: entry)
                    if !hadAuthenticated, entry.sshReady {
                        self?.launchP2PBridge(entry)
                    }
                }
            }
            entry.pendingEventReads.leave()
        }
        process.terminationHandler = { [weak self] finished in
            self?.queue.async {
                self?.handleExit(entry, generation: generation, status: finished.terminationStatus,
                                 signaled: finished.terminationReason == .uncaughtSignal)
            }
        }
        do {
            try process.run()
            secretPipe?.fileHandleForReading.closeFile()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            return scheduleRetry(entry, reason: "无法启动：\(error.localizedDescription)")
        }
        entry.process = process
        entry.errorPipe = pipe
        entry.stopping = false
        entry.state = .starting
        entry.message = nil
        entry.startedAt = Date()
        entry.log.removeAll()
        if !useBridge && config.kind == .p2p {
            entry.sshReady = true
            launchP2PBridge(entry)
        } else if !useBridge {
            // Relay/test commands have no SSH authentication events.
            entry.runningTimer = makeTimer(after: stableAfter) { [weak entry] in
                guard let entry, entry.generation == generation, entry.process != nil, !entry.stopping else { return }
                entry.running()
            }
        }
    }

    static func append(_ data: Data, to entry: Entry) {
        if entry.usesBridge {
            entry.eventBuffer.append(data)
            while let newline = entry.eventBuffer.firstIndex(of: 10) {
                let line = String(decoding: entry.eventBuffer.prefix(upTo: newline), as: UTF8.self)
                entry.eventBuffer.removeSubrange(...newline)
                if line == "MTUNL_AUTHENTICATED", entry.process != nil, !entry.stopping, entry.desired {
                    entry.sshReady = true
                    if entry.config.kind != .p2p || entry.p2pReady {
                        entry.running()
                    }
                }
                if line.hasPrefix("MTUNL_TARGET "), let target = SSHTarget(event: line) {
                    entry.sshTarget = target
                }
                var connectionError: String?
                if line.hasPrefix("MTUNL_ERROR ") {
                    let message = String(line.dropFirst("MTUNL_ERROR ".count)).trimmingCharacters(in: .whitespaces)
                    if !message.isEmpty, message.utf8.count <= 512 { connectionError = message }
                }
                if line.hasPrefix("MTUNL_HOSTKEY "), let key = SSHHostKey(event: line) {
                    entry.hostKeyEvent = key
                }
                // Never expose unrecognized helper output, even if a child echoes a secret.
                if let connectionError { entry.connectionError = connectionError }
            }
            if entry.eventBuffer.count > 4096 { entry.eventBuffer.removeAll() }
            return
        }
        let text = String(decoding: data, as: UTF8.self)
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            entry.log.append(String(trimmed.prefix(300)))
        }
        if entry.log.count > 30 { entry.log.removeFirst(entry.log.count - 30) }
    }

    private func handleExit(_ entry: Entry, generation: Int, status: Int32, signaled: Bool) {
        guard entry.generation == generation else { return }
        // A readability callback may already have drained bytes before enqueueing its append.
        entry.errorPipe?.fileHandleForReading.readabilityHandler = nil
        entry.pendingEventReads.wait()
        Self.finishStderr(entry)
        queue.async { [weak self, weak entry] in
            guard let self, let entry else { return }
            self.completeExit(entry, generation: generation, status: status, signaled: signaled)
        }
    }

    private func completeExit(_ entry: Entry, generation: Int, status: Int32, signaled: Bool) {
        guard entry.generation == generation else { return }
        let uptime = entry.startedAt.map { Date().timeIntervalSince($0) } ?? 0
        cancelTimers(entry)
        Self.finishStderr(entry)
        if entry.desired, !entry.stopping, entry.state == .running, !entry.outage {
            entry.outage = true
            entry.outageStartedAt = Date()
            entry.notify(entry.config, .disconnected, 0)
        }
        entry.errorPipe = nil
        entry.process = nil
        entry.stopping = false
        terminateP2P(entry)

        if entry.pendingRemoval {
            entries[entry.config.id] = nil
            return
        }
        guard entry.desired else {
            if entry.state == .failed { return }
            entry.state = .stopped
            entry.message = nil
            return
        }
        if entry.usesBridge && status == 80 && !signaled {
            entry.desired = false
            entry.relaunchNow = false
            if let key = entry.hostKeyEvent {
                entry.hostKeyRequest = HostKeyChallenge(host: key.host, fingerprint: key.fingerprint, requestID: UUID())
                entry.state = .failed
                entry.message = "等待确认 SSH 主机指纹"
            } else {
                entry.state = .failed
                entry.message = "无法读取 SSH 主机指纹，已停止连接"
            }
            return
        }
        if entry.usesBridge && status == 81 && !signaled {
            entry.oneTimePassword = nil
            entry.sshTarget = nil
            entry.hostKeyRequest = nil
            entry.desired = false
            entry.relaunchNow = false
            entry.state = .failed
            entry.message = "SSH 主机指纹已变化或连接被拒绝；请核实服务器后再处理 known_hosts"
            return
        }
        if entry.usesBridge && status == 79 && !signaled && entry.oneTimePassword == nil && entry.sshTarget != nil {
            // mtunlctl/daemon must never read Keychain items. It is not a desktop UI and
            // can outlive the app, so even a successful non-interactive read would create
            // unexpected cross-process authorization prompts. Request the password in the app.
            entry.desired = false
            entry.relaunchNow = false
            entry.state = .failed
            entry.passwordRequestID = UUID()
            entry.message = "密钥认证未通过，等待输入登录密码"
            return
        }
        // Check for authentication failure before honoring a pending restart.
        let isAuthFailure = status == 77 || status == 78 || status == 79 || entry.log.contains {
            $0.lowercased().contains("permission denied") || $0.lowercased().contains("authentication failed")
        }
        
        if isAuthFailure && (entry.usesBridge || entry.oneTimePassword != nil) {
            // Clear password on auth failure and stop retrying
            entry.oneTimePassword = nil
            entry.desired = false
            entry.state = .failed
            entry.message = status == 78 || status == 79 ? "无法识别 SSH 认证提示，已停止（若私钥已加密，请先运行 ssh-add）" : "认证失败，请重新输入密码"
            return
        }
        
        if entry.relaunchNow {
            entry.relaunchNow = false
            entry.attempts = 0
            return launch(entry)
        }
        if uptime >= backoff.healthyUptime { entry.attempts = 0 }
        let reason = entry.connectionError ?? entry.log.last
            ?? (signaled ? "进程被信号终止（\(status)）" : "进程退出（代码 \(status)）")
        scheduleRetry(entry, reason: reason)
    }

    // The bridge has exited, but its last stderr events may still be queued behind the readability
    // callback. Read them without blocking so a 79 always sees the target observed before its prompt.
    private static func finishStderr(_ entry: Entry) {
        guard let handle = entry.errorPipe?.fileHandleForReading else { return }
        handle.readabilityHandler = nil
        guard entry.usesBridge else { return }
        append(drainStderr(handle), to: entry)
    }

    private static func drainStderr(_ handle: FileHandle) -> Data {
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return Data() }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(fd, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return data }
            data.append(contentsOf: chunk.prefix(count))
        }
    }

    private func scheduleRetry(_ entry: Entry, reason: String) {
        entry.attempts += 1
        entry.restarts += 1
        let delay = backoff.delay(forAttempt: entry.attempts)
        entry.state = .waiting
        entry.message = reason
        entry.retryAt = Date().addingTimeInterval(delay)
        entry.retryTimer?.cancel()
        entry.retryTimer = makeTimer(after: delay) { [weak self, weak entry] in
            guard let self, let entry else { return }
            entry.retryTimer = nil
            entry.retryAt = nil
            self.launch(entry)
        }
    }
}
