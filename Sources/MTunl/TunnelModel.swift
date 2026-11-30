import AppKit
import Foundation
import SwiftUI
import TunnelCore

/// Bridges the UI to the daemon. Tunnels run in `mtunlctl serve`, so they keep
/// running if this app quits.
@MainActor
final class TunnelModel: ObservableObject {
    @Published private(set) var configs: [TunnelConfig] = []
    @Published private(set) var statuses: [UUID: TunnelStatus] = [:] {
        didSet {
            for id in passwordErrors.keys.filter({ statuses[$0]?.state == .running }) {
                passwordErrors.removeValue(forKey: id)
            }
        }
    }
    @Published private(set) var daemonRunning = false
    @Published private(set) var agentInstalled = LaunchAgent.isInstalled
    @Published private(set) var mihomoSettings = (try? MihomoConfigStore().load()) ?? MihomoSettings()
    @Published private(set) var mihomoStatus = MihomoStatus()
    @Published var errorMessage: String?
    @Published private var passwordErrors: [UUID: String] = [:]

    var menuErrorMessage: String? {
        errorMessage ?? configs.lazy.compactMap { config in
            guard self.statuses[config.id]?.state != .running else { return nil as String? }
            return self.passwordErrors[config.id]
        }.first
    }

    private var store = ConfigStore()
    private let client = ControlClient()
    private var pollTask: Task<Void, Never>?
    private var launching = false
    /// P2P pre-shared keys exist only in this app process memory.
    private var p2pKeys: [UUID: String] = [:]
    /// SSH passwords are read only by the desktop app, never by mtunlctl/daemon.
    /// Cache in memory so repeated tunnel restarts do not re-trigger Keychain access.
    private var sshPasswords: [UUID: String] = [:]
    private var sshKeychainAttempted: Set<UUID> = []
    /// Keeps SFTP browser windows alive for the lifetime of the app.
    private var sftpWindows: [UUID: NSWindow] = [:]
    private static let statusPollInterval: UInt64 = 500_000_000

    init() {
        loadConfigs()
        ensureDaemon()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(nanoseconds: Self.statusPollInterval)
            }
        }
    }

    deinit { pollTask?.cancel() }

    private var daemonURL: URL? {
        let url = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("mtunlctl")
        guard let url, FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }

    /// Returns the path to the main executable inside MTunl.app for LaunchAgent.
    private var appExecutableURL: URL? {
        guard let executableURL = Bundle.main.executableURL,
              let bundleURL = Bundle.main.bundleURL as URL?,
              bundleURL.pathExtension == "app" else { return nil }
        return executableURL
    }

    private func loadConfigs() {
        do { configs = try store.load() } catch {
            errorMessage = "读取配置失败：\(error.localizedDescription)"
        }
    }

    /// Starts the daemon detached from this app when nothing answers on the socket.
    func ensureDaemon() {
        guard !launching else { return }
        launching = true
        let client = self.client
        let url = daemonURL
        Task { [weak self] in
            let probe = await Task.detached { () -> ControlResponse? in
                try? client.send(ControlRequest(command: "ping"), timeout: 2)
            }.value
            let compatible = probe?.protocolVersion == ControlProtocol.version
            if !compatible {
                if probe != nil {
                    _ = try? client.send(ControlRequest(command: "shutdown"), timeout: 2)
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
                if let url {
                    let process = Process()
                    process.executableURL = url
                    process.arguments = ["serve"]
                    process.standardInput = FileHandle.nullDevice
                    process.standardOutput = FileHandle.nullDevice
                    process.standardError = FileHandle.nullDevice
                    do { try process.run() } catch {
                        self?.errorMessage = "无法启动守护进程：\(error.localizedDescription)"
                    }
                } else {
                    self?.errorMessage = "找不到应用内的 mtunlctl，请使用打包脚本构建应用。"
                }
            }
            self?.launching = false
            await self?.refresh()
        }
    }

    func refresh() async {
        let client = self.client
        let response = await Task.detached { try? client.send(ControlRequest(command: "status"), timeout: 3) }.value
        guard let response, response.protocolVersion == ControlProtocol.version,
              response.success, let list = response.statuses else {
            if daemonRunning { daemonRunning = false }
            ensureDaemon()
            return
        }
        daemonRunning = true
        if let mihomo = response.mihomo { mihomoStatus = mihomo }
        let map = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
        if map != statuses { statuses = map }
        presentHostKeyRequest()
        presentPasswordRequest()
    }

    private var presentedPasswordRequests: Set<UUID> = []
    private var presentedHostKeyRequests: Set<UUID> = []
    private var requestAlertOpen = false

    private func presentHostKeyRequest() {
        guard !requestAlertOpen,
              let status = statuses.values.first(where: {
                  guard let request = $0.hostKey else { return false }
                  return !presentedHostKeyRequests.contains(request.requestID)
              }), let request = status.hostKey else { return }
        presentedHostKeyRequests.insert(request.requestID)
        requestAlertOpen = true
        defer { requestAlertOpen = false }
        let alert = NSAlert()
        alert.messageText = "首次连接 \(request.host)"
        alert.informativeText = "请核对服务器指纹 \(request.fingerprint) 与管理员提供的一致后再信任。"
        alert.addButton(withTitle: "信任并连接")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        guard statuses[status.id]?.hostKey?.requestID == request.requestID else { return }
        if response == .alertFirstButtonReturn {
            send("trustHostKey", target: status.id.uuidString, hostKeyRequestID: request.requestID)
        } else {
            send("stop", target: status.id.uuidString)
        }
    }

    private func presentPasswordRequest() {
        guard !requestAlertOpen,
              let status = statuses.values.first(where: {
                  guard let token = $0.passwordRequestID else { return false }
                  return !presentedPasswordRequests.contains(token)
              }), let token = status.passwordRequestID else { return }
        presentedPasswordRequests.insert(token)
        requestAlertOpen = true
        defer { requestAlertOpen = false }
        let alert = NSAlert()
        alert.messageText = "目标 SSH 需要登录密码"
        alert.informativeText = "\(status.name) 需要服务器的 SSH 登录密码。密钥串密码只由桌面界面读取一次并缓存到本次应用进程，不由 mtunlctl 后台进程重复访问。"
        if let config = config(for: status.id),
           !sshKeychainAttempted.contains(status.id),
           let password = sshPasswords[status.id] ?? MTunlKeychain.loadPassword(for: config) {
            sshPasswords[status.id] = password
            sshKeychainAttempted.insert(status.id)
            send("startSession", target: status.id.uuidString, oneTimePassword: password, passwordRequestID: token)
            return
        }
        if sshKeychainAttempted.contains(status.id) {
            sshPasswords[status.id] = nil
            sshKeychainAttempted.remove(status.id)
        }
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        let saveCheckbox = NSButton(
            checkboxWithTitle: "保存到钥匙串，以后自动认证",
            target: nil, action: nil
        )
        saveCheckbox.state = .off
        let stack = NSStackView(frame: NSRect(x: 0, y: 0, width: 280, height: 56))
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.addArrangedSubview(field)
        stack.addArrangedSubview(saveCheckbox)
        alert.accessoryView = stack
        alert.addButton(withTitle: "继续认证")
        alert.addButton(withTitle: "取消并停止")
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        let password = field.stringValue
        field.stringValue = ""
        guard statuses[status.id]?.passwordRequestID == token else { return }
        if response == .alertFirstButtonReturn && !password.isEmpty {
            if saveCheckbox.state == .on, let config = config(for: status.id) {
                if MTunlKeychain.savePassword(password, for: config) {
                    sshPasswords[status.id] = password
                    sshKeychainAttempted.remove(status.id)
                } else {
                    errorMessage = "无法保存 SSH 登录密码到钥匙串；本次连接仍会继续。"
                }
            } else {
                sshPasswords[status.id] = nil
                sshKeychainAttempted.remove(status.id)
            }
            send("startSession", target: status.id.uuidString, oneTimePassword: password, passwordRequestID: token)
        } else {
            send("stop", target: status.id.uuidString)
        }
    }

    /// Find the tunnel config for a status id (same UUID space).
    private func config(for id: UUID) -> TunnelConfig? {
        configs.first { $0.id == id }
    }

    func status(for config: TunnelConfig) -> TunnelStatus? { statuses[config.id] }
    func hasP2PKey(for config: TunnelConfig) -> Bool { p2pKeys[config.id]?.isEmpty == false }

    func isActive(_ config: TunnelConfig) -> Bool {
        guard let state = statuses[config.id]?.state else { return false }
        return state != .stopped && state != .failed
    }

    func toggle(_ config: TunnelConfig) {
        if config.kind == .p2p, !isActive(config) {
            guard daemonRunning else {
                errorMessage = "守护进程正在启动或升级，请稍后再试。"
                ensureDaemon()
                return
            }
            errorMessage = nil
            if let key = p2pKeys[config.id] {
                send("start", target: config.id.uuidString, p2pPreSharedKey: key)
            } else if let key = promptP2PKey(for: config) {
                p2pKeys[config.id] = key
                send("start", target: config.id.uuidString, p2pPreSharedKey: key)
            }
        } else if isActive(config) {
            send("stop", target: config.id.uuidString)
        } else {
            sshKeychainAttempted.remove(config.id)
            send("start", target: config.id.uuidString)
        }
    }

    private func promptP2PKey(for config: TunnelConfig) -> String? {
        let alert = NSAlert()
        alert.messageText = "建立 SSH P2P 房间"
        alert.informativeText = "请输入房间的预共享密钥。密钥不会写入配置文件或进程参数，只保存在当前进程内存中。"
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = "预共享密钥"
        alert.accessoryView = field
        alert.addButton(withTitle: "连接")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let key = field.stringValue
        field.stringValue = ""
        let bytes = Array(key.utf8)
        guard !bytes.isEmpty, bytes.count <= 1023,
              bytes.allSatisfy({ $0 >= 32 && $0 != 127 }) else {
            errorMessage = "P2P 预共享密钥必须为 1–1023 字节且不能含控制字符"
            return nil
        }
        return key
    }

    func banP2PPeer(_ config: TunnelConfig, virtualIP: String) {
        guard config.p2pRole == .master,
              !config.p2pBannedPeers.contains(virtualIP) else { return }
        var updated = config
        updated.p2pBannedPeers.append(virtualIP)
        var list = configs
        if let index = list.firstIndex(where: { $0.id == config.id }) { list[index] = updated }
        _ = save(list)
        send("banP2PPeer", target: config.id.uuidString, p2pVirtualIP: virtualIP)
    }

    func send(_ command: String, target: String? = nil, oneTimePassword: String? = nil,
              passwordRequestID: UUID? = nil, hostKeyRequestID: UUID? = nil,
              p2pPreSharedKey: String? = nil, p2pVirtualIP: String? = nil) {
        let client = self.client
        Task {
            let result = await Task.detached {
                Result { try client.send(ControlRequest(command: command, target: target, oneTimePassword: oneTimePassword,
                                                        passwordRequestID: passwordRequestID, hostKeyRequestID: hostKeyRequestID,
                                                        p2pPreSharedKey: p2pPreSharedKey,
                                                        p2pVirtualIP: p2pVirtualIP)) }
            }.value
            let passwordTunnel = passwordRequestID == nil ? nil : target.flatMap(UUID.init(uuidString:))
            @MainActor func reportFailure(_ message: String?) {
                if let id = passwordTunnel {
                    if statuses[id]?.state != .running { passwordErrors[id] = message }
                } else {
                    errorMessage = message
                }
            }
            switch result {
            case .success(let response):
                if !response.success { reportFailure(response.error) }
                else {
                    if let id = passwordTunnel { passwordErrors.removeValue(forKey: id) }
                    if let mihomo = response.mihomo { mihomoStatus = mihomo }
                    if let list = response.statuses {
                        statuses = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
                    }
                }
            case .failure(let error):
                reportFailure(error.localizedDescription)
            }
        }
    }

    /// Persists the edited list, then tells the daemon to re-read it.
    @discardableResult
    func save(_ updated: [TunnelConfig]) -> Bool {
        do {
            try store.save(updated)
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
        configs = updated
        errorMessage = nil
        send("reload")
        return true
    }

    func upsert(_ config: TunnelConfig, p2pPreSharedKey: String? = nil) -> Bool {
        if config.kind == .p2p, let p2pPreSharedKey, !p2pPreSharedKey.isEmpty {
            p2pKeys[config.id] = p2pPreSharedKey
        }
        var list = configs
        if let index = list.firstIndex(where: { $0.id == config.id }) { list[index] = config } else { list.append(config) }
        return save(list)
    }

    func delete(_ config: TunnelConfig) {
        p2pKeys[config.id] = nil
        sshPasswords[config.id] = nil
        sshKeychainAttempted.remove(config.id)
        save(configs.filter { $0.id != config.id })
    }

    func copyCommand(_ config: TunnelConfig) {
        do {
            try config.validate()
            let text = try CommandBuilder.command(for: config).shellString
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Opens an interactive SSH session in Terminal.app using the tunnel's
    /// connection settings; the running forward is not reused or affected.
    func openTerminalSession(_ config: TunnelConfig) {
        do {
            try config.validate()
            let command = try CommandBuilder.terminalSession(for: config)
            let script = "tell application \"Terminal\"\n"
                + "    activate\n"
                + "    do script \(Self.escapedAppleScriptString(command.shellString))\n"
                + "end tell"
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]
            try process.run()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
    
    /// Opens the SFTP file browser in a new window
    func openSFTPBrowser(_ config: TunnelConfig) {
        do {
            try config.validate()
            guard config.kind.usesSSH else {
                errorMessage = "SFTP 仅支持 SSH 隧道"
                return
            }
            
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                styleMask: [.titled, .closable, .resizable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            window.title = "SFTP - \(config.name)"
            window.center()
            window.contentView = NSHostingView(rootView: SFTPBrowserView(config: config))
            window.makeKeyAndOrderFront(nil)
            
            // Hold a strong reference so the window is not deallocated immediately.
            sftpWindows[config.id] = window
            
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static func escapedAppleScriptString(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    func saveMihomo(_ settings: MihomoSettings) {
        do {
            try MihomoConfigStore().save(settings)
            mihomoSettings = settings
            send("reload")
        } catch { errorMessage = error.localizedDescription }
    }

    func downloadMihomo() {
        guard mihomoStatus.downloadInProgress != true else { return }
        send("mihomo-download")
    }

    func toggleMihomo() {
        if mihomoStatus.state == .running && mihomoStatus.tunEnabled == false {
            send("mihomo-restart")
        } else {
            send(mihomoStatus.state == .stopped || mihomoStatus.state == .failed ? "mihomo-start" : "mihomo-stop")
        }
    }

    func setLoginStart(_ enabled: Bool) {
        do {
            if enabled {
                guard let url = appExecutableURL else { throw TunnelValidationError("找不到应用本身的可执行文件") }
                try LaunchAgent.install(executable: url.path)
            } else {
                try LaunchAgent.uninstall()
            }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        agentInstalled = LaunchAgent.isInstalled
    }

    func quitDaemonAndApp() {
        let client = self.client
        Task.detached { _ = try? client.send(ControlRequest(command: "shutdown"), timeout: 3) }
        Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            NSApplication.shared.terminate(nil)
        }
    }
}
