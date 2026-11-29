import XCTest
@testable import TunnelCore

final class CommandBuilderTests: XCTestCase {
    private func base(_ kind: TunnelKind) -> TunnelConfig {
        TunnelConfig(
            name: "t", kind: kind, host: "example.com", user: "me", sshPort: 2222,
            bindAddress: "127.0.0.1", listenPort: 8080, targetHost: "db.internal", targetPort: 5432
        )
    }

    func testLocalForward() throws {
        let command = try CommandBuilder.command(for: base(.local))
        XCTAssertEqual(command.executable, "/usr/bin/ssh")
        XCTAssertTrue(command.arguments.contains("-N"))
        XCTAssertTrue(command.arguments.contains("ExitOnForwardFailure=yes"))
        let index = try XCTUnwrap(command.arguments.firstIndex(of: "-L"))
        XCTAssertEqual(command.arguments[index + 1], "127.0.0.1:8080:db.internal:5432")
        XCTAssertEqual(Array(command.arguments.suffix(2)), ["--", "me@example.com"])
        XCTAssertEqual(command.arguments[command.arguments.firstIndex(of: "-p")! + 1], "2222")
    }

    func testRemoteForward() throws {
        let command = try CommandBuilder.command(for: base(.remote))
        let index = try XCTUnwrap(command.arguments.firstIndex(of: "-R"))
        XCTAssertEqual(command.arguments[index + 1], "127.0.0.1:8080:db.internal:5432")
    }

    func testDynamicForward() throws {
        let command = try CommandBuilder.command(for: base(.dynamic))
        let index = try XCTUnwrap(command.arguments.firstIndex(of: "-D"))
        XCTAssertEqual(command.arguments[index + 1], "127.0.0.1:8080")
        XCTAssertFalse(command.arguments.contains("-L"))
    }

    func testIPv6TargetIsBracketed() throws {
        var config = base(.local)
        config.targetHost = "::1"
        let command = try CommandBuilder.command(for: config)
        let index = try XCTUnwrap(command.arguments.firstIndex(of: "-L"))
        XCTAssertEqual(command.arguments[index + 1], "127.0.0.1:8080:[::1]:5432")
    }

    func testPasswordFallbackReplacesPasswordAuthOption() throws {
        let command = try CommandBuilder.command(for: base(.dynamic), passwordFallback: true)
        // Should contain PasswordAuthentication=yes from fallback
        XCTAssertTrue(command.arguments.contains("PasswordAuthentication=yes"))
        // Should NOT contain PasswordAuthentication=no anymore
        XCTAssertFalse(command.arguments.contains("PasswordAuthentication=no"))
        // Should NOT have an orphaned "-o" before "-p" (the bug)
        if let pIndex = command.arguments.firstIndex(of: "-p"), pIndex > 0 {
            XCTAssertNotEqual(command.arguments[pIndex - 1], "-o",
                              "Found orphaned -o before -p at index \(pIndex - 1)")
        }
        // Port argument should still be present and correct
        XCTAssertEqual(command.arguments[command.arguments.firstIndex(of: "-p")! + 1], "2222")
    }

    func testRelayUsesSocat() throws {
        let command = try CommandBuilder.command(for: base(.relay), socatPath: "/usr/local/bin/socat")
        XCTAssertEqual(command.executable, "/usr/local/bin/socat")
        XCTAssertEqual(command.arguments, [
            "TCP-LISTEN:8080,bind=127.0.0.1,reuseaddr,fork", "TCP:db.internal:5432",
        ])
    }

    func testP2PMasterAndPeerForwardSpecifications() throws {
        var master = base(.p2p)
        master.listenPort = 49001
        master.targetPort = 49002
        master.p2pRole = .master
        master.p2pVirtualIP = "10.0.0.1"
        let masterArgs = try CommandBuilder.command(for: master).arguments
        let masterIndex = try XCTUnwrap(masterArgs.firstIndex(of: "-R"))
        XCTAssertEqual(masterArgs[masterIndex + 1], "127.0.0.1:49002:127.0.0.1:49001")

        var peer = master
        peer.p2pRole = .peer
        peer.p2pVirtualIP = "10.0.0.2"
        peer.p2pMasterIP = "10.0.0.1"
        let peerArgs = try CommandBuilder.command(for: peer).arguments
        let peerIndex = try XCTUnwrap(peerArgs.firstIndex(of: "-L"))
        XCTAssertEqual(peerArgs[peerIndex + 1], "127.0.0.1:49001:127.0.0.1:49002")
    }

    func testTerminalSessionIsInteractiveWithoutForwards() throws {
        let command = try CommandBuilder.terminalSession(for: base(.local))
        XCTAssertEqual(command.executable, "/usr/bin/ssh")
        XCTAssertFalse(command.arguments.contains("-N"))
        XCTAssertFalse(command.arguments.contains("-L"))
        XCTAssertFalse(command.arguments.contains("-D"))
        XCTAssertFalse(command.arguments.contains("PasswordAuthentication=no"))
        XCTAssertEqual(Array(command.arguments.suffix(2)), ["--", "me@example.com"])
        let index = try XCTUnwrap(command.arguments.firstIndex(of: "-p"))
        XCTAssertEqual(command.arguments[index + 1], "2222")
    }

    func testTerminalSessionRejectsRelay() {
        XCTAssertThrowsError(try CommandBuilder.terminalSession(for: base(.relay))) { error in
            XCTAssertEqual(error as? CommandBuilderError, .noTerminalSession)
        }
    }

    func testForwardRunsAsControlMasterAndTerminalSessionMultiplexes() throws {
        let config = base(.local)
        let forward = try CommandBuilder.command(for: config).arguments
        XCTAssertTrue(forward.contains("-o"))
        XCTAssertTrue(forward.contains("ControlMaster=yes"))
        let pathArgIndex = try XCTUnwrap(forward.firstIndex { $0.hasPrefix("ControlPath=") })
        let masterPath = forward[pathArgIndex].replacingOccurrences(of: "ControlPath=", with: "")
        XCTAssertTrue(masterPath.hasPrefix("/tmp/mtunl-"), masterPath)
        XCTAssertTrue(masterPath.hasSuffix("ssh-\(config.id.uuidString).sock"), masterPath)

        let terminal = try CommandBuilder.terminalSession(for: config).arguments
        XCTAssertTrue(terminal.contains("ControlMaster=no"))
        XCTAssertEqual(terminal.first { $0.hasPrefix("ControlPath=") }, "ControlPath=\(masterPath)")
    }

    func testIdentityAndJump() throws {
        var config = base(.local)
        config.identityFile = "~/.ssh/id_ed25519"
        config.jumpHost = "bastion"
        let args = try CommandBuilder.command(for: config).arguments
        XCTAssertEqual(args[args.firstIndex(of: "-i")! + 1], "~/.ssh/id_ed25519")
        XCTAssertEqual(args[args.firstIndex(of: "-J")! + 1], "bastion")
    }

    func testShellQuoting() {
        XCTAssertEqual(ToolCommand.quote("plain-1.2"), "plain-1.2")
        XCTAssertEqual(ToolCommand.quote("a b"), "'a b'")
        XCTAssertEqual(ToolCommand.quote("it's"), "'it'\\''s'")
    }

    func testPasswordFallbackIsSecretFreeAndKeyFirst() throws {
        let command = try CommandBuilder.command(for: base(.local), passwordFallback: true)
        XCTAssertEqual(command.executable, "/usr/bin/ssh")
        XCTAssertNil(command.environment)
        for forbidden in ["-F", "ProxyCommand=none", "ProxyJump=none", "PermitLocalCommand=no"] {
            XCTAssertFalse(command.arguments.contains(forbidden))
        }
        for option in ["PreferredAuthentications=publickey,password", "BatchMode=no",
                       "KbdInteractiveAuthentication=no", "NumberOfPasswordPrompts=1",
                       "StrictHostKeyChecking=ask", "PasswordAuthentication=yes"] {
            XCTAssertTrue(command.arguments.contains(option), option)
        }
        XCTAssertFalse(command.shellString.contains("sshpass"))
    }

    func testPasswordFallbackPreservesJumpAndAgentWithIdentity() throws {
        var config = base(.local)
        config.identityFile = "/tmp/key-path-only"
        let command = try CommandBuilder.command(for: config, passwordFallback: true)
        XCTAssertFalse(command.arguments.contains("IdentitiesOnly=yes"))
        config.jumpHost = "bastion"
        let args = try CommandBuilder.command(for: config, passwordFallback: true).arguments
        XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "-J")) + 1], "bastion")
    }

    func testKeyOnlyModeAllowsHostKeyPromptButNotPasswordAuthentication() throws {
        let command = try CommandBuilder.command(for: base(.local))
        XCTAssertEqual(command.executable, "/usr/bin/ssh")
        XCTAssertTrue(command.arguments.contains("StrictHostKeyChecking=ask"))
        XCTAssertTrue(command.arguments.contains("BatchMode=no"))
        XCTAssertTrue(command.arguments.contains("PasswordAuthentication=no"))
        XCTAssertFalse(command.arguments.contains("BatchMode=yes"))
    }
}
