import Foundation

public enum ControlProtocol {
    // Replace older daemons that do not forward NAT/IPv4/IPv6 direct transport.
    public static let version = 17
}

public enum TunnelState: String, Codable, Sendable {
    case stopped
    case starting
    case awaitingPeer
    case running
    /// Exited unexpectedly; a retry is scheduled.
    case waiting
    /// Cannot run until the user fixes something (config error, missing tool).
    case failed
}

public struct HostKeyChallenge: Codable, Equatable, Sendable {
    public var host: String
    public var fingerprint: String
    public var requestID: UUID

    public init(host: String, fingerprint: String, requestID: UUID) {
        self.host = host
        self.fingerprint = fingerprint
        self.requestID = requestID
    }
}

public enum P2PTransport: String, Codable, Sendable {
    case direct4, direct6, relay
}

public struct P2PPeerStatus: Codable, Equatable, Sendable, Identifiable {
    public var id: String { virtualIP }
    public var virtualIP: String
    public var transport: P2PTransport?
    public var connected: Bool

    public init(virtualIP: String, transport: P2PTransport? = nil, connected: Bool = true) {
        self.virtualIP = virtualIP
        self.transport = transport
        self.connected = connected
    }
}

public struct TunnelStatus: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var state: TunnelState
    public var p2pTransport: P2PTransport?
    public var pid: Int32?
    public var message: String?
    public var restarts: Int
    /// Seconds until the next retry while `waiting`.
    public var retryIn: Int?
    public var log: [String]
    /// Non-secret challenge issued only after actual final-target password fallback evidence.
    public var passwordRequestID: UUID?
    public var hostKey: HostKeyChallenge?
    public var p2pPeers: [P2PPeerStatus]

    public init(
        id: UUID, name: String, state: TunnelState, pid: Int32? = nil, message: String? = nil,
        restarts: Int = 0, retryIn: Int? = nil, log: [String] = [], passwordRequestID: UUID? = nil,
        hostKey: HostKeyChallenge? = nil, p2pTransport: P2PTransport? = nil,
        p2pPeers: [P2PPeerStatus] = []
    ) {
        self.id = id
        self.name = name
        self.state = state
        self.p2pTransport = p2pTransport
        self.pid = pid
        self.message = message
        self.restarts = restarts
        self.retryIn = retryIn
        self.log = log
        self.passwordRequestID = passwordRequestID
        self.hostKey = hostKey
        self.p2pPeers = p2pPeers
    }
}

public struct ControlRequest: Codable, Sendable {
    /// ping, status, start, stop, restart, trustHostKey, startAll, stopAll, reload, shutdown
    public var command: String
    /// A tunnel UUID or a unique name.
    public var target: String?
    /// Session-only credential, retained in daemon memory until stop/removal/auth failure.
    /// Password starts use a new command so old daemons cannot fall back to argv transport.
    public var oneTimePassword: String?
    public var passwordRequestID: UUID?
    public var hostKeyRequestID: UUID?
    /// P2P pre-shared key. Session-only; never persisted or included in argv/logs.
    public var p2pPreSharedKey: String?
    public var p2pVirtualIP: String?

    public init(command: String, target: String? = nil, oneTimePassword: String? = nil,
                passwordRequestID: UUID? = nil, hostKeyRequestID: UUID? = nil,
                p2pPreSharedKey: String? = nil,
                p2pVirtualIP: String? = nil) {
        self.command = command == "start" && (oneTimePassword != nil || p2pPreSharedKey != nil) ? "startSession" : command
        self.target = target
        self.oneTimePassword = oneTimePassword
        self.passwordRequestID = passwordRequestID
        self.hostKeyRequestID = hostKeyRequestID
        self.p2pPreSharedKey = p2pPreSharedKey
        self.p2pVirtualIP = p2pVirtualIP
    }
}

public struct ControlResponse: Codable, Sendable {
    public var protocolVersion: Int?
    public var success: Bool
    public var message: String?
    public var error: String?
    public var statuses: [TunnelStatus]?
    public var mihomo: MihomoStatus?

    public init(success: Bool, message: String? = nil, error: String? = nil,
                statuses: [TunnelStatus]? = nil, mihomo: MihomoStatus? = nil,
                protocolVersion: Int? = ControlProtocol.version) {
        self.protocolVersion = protocolVersion
        self.success = success
        self.message = message
        self.error = error
        self.statuses = statuses
        self.mihomo = mihomo
    }
}

public enum ControlPaths {
    /// Short, per-user path: sun_path is only ~104 bytes on macOS.
    public static var directory: String { "/tmp/mtunl-\(getuid())" }
    public static var socket: String { directory + "/ctl.sock" }
}
