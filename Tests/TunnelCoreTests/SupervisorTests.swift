import XCTest
@testable import TunnelCore

final class SupervisorTests: XCTestCase {
    private func config(_ name: String, port: Int = 9000) -> TunnelConfig {
        TunnelConfig(name: name, kind: .local, host: "h", listenPort: port, targetHost: "t", targetPort: 1)
    }

    private func supervisor(
        executable: String, arguments: [String],
        backoff: Backoff = Backoff(base: 0.1, cap: 0.2, healthyUptime: 60),
        portInUse: @escaping @Sendable (String, Int) -> Bool = { _, _ in false }
    ) -> TunnelSupervisor {
        TunnelSupervisor(backoff: backoff, stableAfter: 0.2, portInUse: portInUse, resolver: { _ in
            ToolCommand(executable: executable, arguments: arguments)
        })
    }

    private func wait(_ timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(20_000)
        }
        return condition()
    }

    func testStartReachesRunningThenStops() {
        let sup = supervisor(executable: "/bin/sleep", arguments: ["30"])
        let item = config("a")
        sup.apply([item])
        sup.start(item.id)
        XCTAssertTrue(wait { sup.statuses().first?.state == .running })
        XCTAssertNotNil(sup.statuses().first?.pid)
        sup.stop(item.id)
        XCTAssertTrue(wait { sup.statuses().first?.state == .stopped })
        XCTAssertNil(sup.statuses().first?.pid)
    }

    private func withP2PMaster(_ script: String, ipv6Direct: Bool = false, test: (TunnelSupervisor, TunnelConfig) throws -> Void) throws {
        let sshBridge = FileManager.default.temporaryDirectory.appendingPathComponent("mtunl-p2p-ssh-\(UUID().uuidString)")
        let p2pBridge = FileManager.default.temporaryDirectory.appendingPathComponent("mtunl-p2p-native-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sshBridge); try? FileManager.default.removeItem(at: p2pBridge) }
        try Data("#!/bin/sh\nprintf 'MTUNL_AUTHENTICATED\\n' >&2\nexec /bin/sleep 30\n".utf8).write(to: sshBridge)
        try Data(("#!/bin/sh\n" + script).utf8).write(to: p2pBridge)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sshBridge.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: p2pBridge.path)

        var config = TunnelConfig(name: "p2p", kind: .p2p, host: "example.com",
                                  bindAddress: "127.0.0.1", listenPort: 6567,
                                  targetHost: "127.0.0.1", targetPort: 36272,
                                  p2pRole: .master, p2pVirtualIP: "10.0.0.2",
                                  p2pMasterIP: "10.0.0.2",
                                  p2pPeerIP: "10.0.0.3")
        config.p2pIPv6Direct = ipv6Direct
        config.autoStart = true // Previously saved P2P configurations could carry this flag.
        let sup = TunnelSupervisor(backoff: Backoff(base: 0.02, cap: 0.02), stableAfter: 0.02,
                                   portInUse: { _, _ in false }, bridgePath: sshBridge.path,
                                   p2pBridgePath: p2pBridge.path)
        defer { sup.shutdown() }
        sup.apply([config])
        try test(sup, config)
    }

    func testP2PStartUsesSessionKeyAndReachesRunning() throws {
        try withP2PMaster("""
            for arg do [ "$arg" != --ipv6-direct ] || exit 1; done
            printf 'MTUNL_P2P_LISTENING\\n' >&2
            /bin/sleep 1
            printf 'MTUNL_P2P_READY\\n' >&2
            exec /bin/sleep 30
            """) { sup, config in
            sup.startAutoStart()
            XCTAssertEqual(sup.statuses().first?.state, .stopped)
            sup.start(config.id, p2pPreSharedKey: "room-secret")
            XCTAssertTrue(wait {
                sup.statuses().first.map {
                    $0.state == .awaitingPeer && $0.message == "房间已启动，等待加入者…"
                } ?? false
            })
            XCTAssertTrue(wait { sup.statuses().first?.state == .running })
            XCTAssertEqual(sup.queue.sync { sup.entries[config.id]?.p2pPreSharedKey }, "room-secret")
            sup.stop(config.id)
            XCTAssertTrue(wait { sup.statuses().first?.state == .stopped })
            XCTAssertEqual(sup.queue.sync { sup.entries[config.id]?.p2pPreSharedKey }, "room-secret")
        }
    }

    func testP2PIPv6DirectFlagAndTransportEvents() throws {
        try withP2PMaster("""
            found=false
            for arg do if [ "$arg" = --ipv6-direct ]; then found=true; fi; done
            [ "$found" = true ] || exit 1
            printf 'MTUNL_P2P_DIRECT4\\nMTUNL_P2P_READY\\n' >&2
            /bin/sleep 1
            printf 'MTUNL_P2P_RELAY\\n' >&2
            exec /bin/sleep 30
            """, ipv6Direct: true) { sup, config in
            sup.start(config.id, p2pPreSharedKey: "room-secret")
            XCTAssertTrue(wait { sup.statuses().first?.p2pTransport == .direct4 })
            XCTAssertTrue(wait { sup.statuses().first?.p2pTransport == .relay })
            XCTAssertEqual(sup.statuses().first?.state, .running)
            sup.stop(config.id)
            XCTAssertTrue(wait { sup.statuses().first?.state == .stopped })
            XCTAssertNil(sup.statuses().first?.p2pTransport)
            XCTAssertEqual(sup.queue.sync { sup.entries[config.id]?.p2pPreSharedKey }, "room-secret")
        }
    }

    func testP2PMasterTracksPeerAndBanRemovesIt() throws {
        try withP2PMaster("""
            printf 'MTUNL_P2P_LISTENING\nMTUNL_P2P_PEER_ONLINE 10.0.0.3\nMTUNL_P2P_DIRECT4\nMTUNL_P2P_READY\n' >&2
            exec /bin/sleep 30
            """) { sup, config in
            sup.start(config.id, p2pPreSharedKey: "room-secret")
            XCTAssertTrue(wait { sup.statuses().first?.p2pPeers.first?.virtualIP == "10.0.0.3" })
            XCTAssertTrue(wait { sup.statuses().first?.p2pPeers.first?.transport == .direct4 })
            XCTAssertTrue(sup.banP2PPeer(config.id, virtualIP: "10.0.0.3"))
            XCTAssertTrue(wait { sup.statuses().first?.p2pPeers.isEmpty == true })
            XCTAssertTrue(sup.queue.sync { sup.entries[config.id]?.bannedP2PPeers.contains("10.0.0.3") == true })
            sup.stop(config.id)
        }
    }

    func testP2PBridgeFailureRemainsVisibleAfterSSHStops() throws {
        try withP2PMaster("""
            printf 'MTUNL_P2P_UTUN_' >&2
            /bin/sleep 0.05
            printf 'PERMISSION_DENIED\\n' >&2
            exit 1
            """) { sup, config in
            sup.start(config.id, p2pPreSharedKey: "room-secret")
            XCTAssertTrue(wait {
                sup.statuses().first.map { $0.state == .failed && $0.pid == nil } ?? false
            })
            XCTAssertTrue(sup.statuses().first?.message?.contains("管理员授权") == true)
            XCTAssertNil(sup.queue.sync { sup.entries[config.id]?.p2pPreSharedKey })
        }
    }

    func testCrashingProcessIsRetriedWithWaitingState() {
        let sup = supervisor(executable: "/usr/bin/false", arguments: [])
        let item = config("a")
        sup.apply([item])
        sup.start(item.id)
        XCTAssertTrue(wait { (sup.statuses().first?.restarts ?? 0) >= 2 })
        let state = sup.statuses().first?.state
        XCTAssertTrue(state == .waiting || state == .starting)
        sup.shutdown()
    }

    func testUnexpectedExitRecoversOnceAndStopIsSilent() throws {
        var events: [(TunnelEvent, TimeInterval)] = []
        let sup = TunnelSupervisor(backoff: Backoff(base: 0.02, cap: 0.02), stableAfter: 0.02,
                                   portInUse: { _, _ in false }, notify: { _, event, outage in events.append((event, outage)) }) { _ in
            ToolCommand(executable: "/bin/sleep", arguments: ["30"])
        }
        defer { sup.shutdown() }
        let item = config("a")
        sup.apply([item])
        sup.start(item.id)
        XCTAssertTrue(wait { sup.statuses().first?.state == .running })
        let pid = try XCTUnwrap(sup.statuses().first?.pid)
        XCTAssertEqual(kill(pid, SIGTERM), 0)
        XCTAssertTrue(wait { sup.queue.sync { events.contains { $0.0 == .recovered } } })
        sup.shutdown()
        let recorded = sup.queue.sync { events }
        XCTAssertEqual(recorded.map(\.0), [.disconnected, .recovered])
        XCTAssertEqual(recorded.first?.1, 0)
        XCTAssertGreaterThan(try XCTUnwrap(recorded.last?.1), 0)
    }

    func testRecoveryReportsRealOutageDuration() throws {
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var stored = false
            var value: Bool {
                get { lock.lock(); defer { lock.unlock() }; return stored }
                set { lock.lock(); stored = newValue; lock.unlock() }
            }
        }
        let blocked = Flag()
        var messages: [TunnelNotificationMessage] = []
        let sup = TunnelSupervisor(backoff: Backoff(base: 0.05, cap: 0.05), stableAfter: 0.02,
                                   portInUse: { _, _ in blocked.value },
                                   notify: { config, event, outage in
            messages.append(TunnelNotificationMessage(config, event, outage: outage))
        }) { _ in
            ToolCommand(executable: "/bin/sleep", arguments: ["30"])
        }
        defer { sup.shutdown() }
        let item = config("a")
        sup.apply([item])
        sup.start(item.id)
        XCTAssertTrue(wait { sup.statuses().first?.state == .running })
        blocked.value = true
        XCTAssertEqual(kill(try XCTUnwrap(sup.statuses().first?.pid), SIGTERM), 0)
        Thread.sleep(forTimeInterval: 1.5)
        blocked.value = false
        XCTAssertTrue(wait(8) { sup.statuses().first?.state == .running })
        let bodies = sup.queue.sync { messages.map(\.body) }
        XCTAssertEqual(bodies.count, 2)
        let recovered = try XCTUnwrap(bodies.last)
        XCTAssertTrue(recovered.hasPrefix("地址：h\n端口：22\n断开时长："), recovered)
        let seconds = try XCTUnwrap(Int(recovered.split(separator: "：" ).last?.split(separator: " ").first ?? ""))
        XCTAssertTrue((1...6).contains(seconds), recovered)
    }

    func testPortConflictWaitsWithoutLaunching() {
        let sup = supervisor(executable: "/bin/sleep", arguments: ["30"], portInUse: { _, _ in true })
        let item = config("a")
        sup.apply([item])
        sup.start(item.id)
        XCTAssertTrue(wait { sup.statuses().first?.state == .waiting })
        XCTAssertNil(sup.statuses().first?.pid)
        XCTAssertTrue(sup.statuses().first?.message?.contains("已被占用") ?? false)
        sup.shutdown()
    }

    func testResolverFailureIsFailedAndNotRetried() {
        let sup = TunnelSupervisor(backoff: Backoff(base: 0.1, cap: 0.2), resolver: { _ in
            throw CommandBuilderError.toolNotFound("socat")
        })
        let item = config("a")
        sup.apply([item])
        sup.start(item.id)
        XCTAssertTrue(wait { sup.statuses().first?.state == .failed })
        usleep(400_000)
        XCTAssertEqual(sup.statuses().first?.restarts, 0)
    }

    func testRestartReplacesProcess() {
        let sup = supervisor(executable: "/bin/sleep", arguments: ["30"])
        let item = config("a")
        sup.apply([item])
        sup.start(item.id)
        XCTAssertTrue(wait { sup.statuses().first?.state == .running })
        let first = sup.statuses().first?.pid
        sup.restart(item.id)
        XCTAssertTrue(wait {
            let status = sup.statuses().first
            return status?.pid != nil && status?.pid != first
        })
        sup.shutdown()
    }

    func testApplyRemovesTunnelAndStopsItsProcess() {
        let sup = supervisor(executable: "/bin/sleep", arguments: ["30"])
        let item = config("a")
        sup.apply([item])
        sup.start(item.id)
        XCTAssertTrue(wait { sup.statuses().first?.state == .running })
        sup.apply([])
        XCTAssertTrue(wait { sup.statuses().isEmpty })
    }

    func testApplyChangedConfigRestartsRunningTunnel() {
        let sup = supervisor(executable: "/bin/sleep", arguments: ["30"])
        var item = config("a")
        sup.apply([item])
        sup.start(item.id)
        XCTAssertTrue(wait { sup.statuses().first?.state == .running })
        let first = sup.statuses().first?.pid
        item.listenPort = 9001
        sup.apply([item])
        XCTAssertTrue(wait {
            let status = sup.statuses().first
            return status?.pid != nil && status?.pid != first
        })
        sup.shutdown()
    }

    func testAutoStartOnlyStartsFlaggedTunnels() {
        let sup = supervisor(executable: "/bin/sleep", arguments: ["30"])
        var auto = config("auto", port: 9000)
        auto.autoStart = true
        let manual = config("manual", port: 9001)
        sup.apply([auto, manual])
        sup.startAutoStart()
        XCTAssertTrue(wait { sup.statuses().first?.state == .running })
        XCTAssertEqual(sup.statuses().last?.state, .stopped)
        sup.shutdown()
    }

    func testShutdownLeavesNoChildren() {
        let sup = supervisor(executable: "/bin/sleep", arguments: ["30"])
        let item = config("a")
        sup.apply([item])
        sup.start(item.id)
        XCTAssertTrue(wait { sup.statuses().first?.pid != nil })
        sup.shutdown()
        XCTAssertNil(sup.statuses().first?.pid)
    }

    func testHandlerResolvesByNameAndRejectsUnknown() throws {
        let sup = supervisor(executable: "/bin/sleep", arguments: ["30"])
        let item = config("Web")
        sup.apply([item])
        let store = ConfigStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("x-\(UUID().uuidString).json"))
        let handler = ControlHandler(supervisor: sup, store: store) {}
        XCTAssertTrue(handler.handle(ControlRequest(command: "start", target: "web")).success)
        XCTAssertFalse(handler.handle(ControlRequest(command: "start", target: "nope")).success)
        XCTAssertFalse(handler.handle(ControlRequest(command: "start")).success)
        XCTAssertFalse(handler.handle(ControlRequest(command: "bogus")).success)
        sup.shutdown()
    }

    func testServerClientRoundTrip() throws {
        let sup = supervisor(executable: "/bin/sleep", arguments: ["30"])
        let directory = "/tmp/mtunl-test-\(UUID().uuidString.prefix(8))"
        let path = directory + "/ctl.sock"
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let store = ConfigStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("y-\(UUID().uuidString).json"))
        let server = ControlServer(handler: ControlHandler(supervisor: sup, store: store) {}, path: path)
        try server.start()
        defer { server.stop() }

        let client = ControlClient(path: path)
        XCTAssertTrue(client.isRunning())
        XCTAssertEqual(try client.send(ControlRequest(command: "status")).statuses?.count, 0)

        var attrs = stat()
        XCTAssertEqual(stat(path, &attrs), 0)
        XCTAssertEqual(attrs.st_mode & 0o777, 0o600)

        let second = ControlServer(handler: ControlHandler(supervisor: sup, store: store) {}, path: path)
        XCTAssertThrowsError(try second.start())
        server.stop()
        XCTAssertFalse(client.isRunning())
    }
}
