import SwiftUI
import TunnelCore

/// Edits a copy of a tunnel. Ports are held as text so a half-typed value
/// never turns into a bogus number; `validate()` has the final say on save.
struct TunnelEditor: View {
    let isNew: Bool
    let hasP2PKey: Bool
    let save: (TunnelConfig, String?) -> Void
    let cancel: () -> Void

    @State private var config: TunnelConfig
    @State private var listenPort: String
    @State private var targetPort: String
    @State private var sshPort: String
    @State private var user: String
    @State private var identity: String
    @State private var jump: String
    @State private var p2pVirtualIP: String
    @State private var p2pMasterIP: String
    @State private var p2pPeerIP: String
    @State private var p2pKey: String
    @State private var error: String?

    init(initial: TunnelConfig, isNew: Bool, hasP2PKey: Bool = false, save: @escaping (TunnelConfig, String?) -> Void, cancel: @escaping () -> Void) {
        self.isNew = isNew
        self.hasP2PKey = hasP2PKey
        self.save = save
        self.cancel = cancel
        _config = State(initialValue: initial)
        _listenPort = State(initialValue: initial.listenPort > 0 ? String(initial.listenPort) : "")
        _targetPort = State(initialValue: initial.targetPort > 0 ? String(initial.targetPort) : "")
        _sshPort = State(initialValue: initial.sshPort.map(String.init) ?? "")
        _user = State(initialValue: initial.user ?? "")
        _identity = State(initialValue: initial.identityFile ?? "")
        _jump = State(initialValue: initial.jumpHost ?? "")
        _p2pVirtualIP = State(initialValue: initial.p2pVirtualIP)
        _p2pMasterIP = State(initialValue: initial.p2pMasterIP ?? "")
        _p2pPeerIP = State(initialValue: initial.p2pPeerIP ?? "")
        _p2pKey = State(initialValue: "")
    }

    private var listenLabel: String {
        switch config.kind {
        case .remote: return "远程监听（本地 → 远程）"
        case .local: return "本地监听（远程 → 本地）"
        case .dynamic: return "本地 SOCKS 监听（本地 → 远程）"
        case .relay: return "本地监听（本地 → 目标）"
        case .p2p: return "本地 P2P 桥接端口"
        }
    }

    private var targetPlaceholder: String {
        switch config.kind {
        case .remote: return "本地目标主机"
        case .local: return "远程目标主机"
        case .relay: return "目标主机"
        case .dynamic: return "目标主机"
        case .p2p: return "服务器中继端口"
        }
    }

    private var preview: String? {
        guard let built = build(), (try? built.validate()) != nil else { return nil }
        return try? CommandBuilder.command(for: built).shellString
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(isNew ? "新建隧道" : "编辑隧道").font(.headline)
            TextField("名称", text: $config.name).textFieldStyle(.roundedBorder).controlSize(.small)
            Picker("类型", selection: $config.kind) {
                ForEach(TunnelKind.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .controlSize(.small)
            Text(config.kind.directionDescription)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if config.kind.usesSSH {
                TextField("SSH 主机或 ~/.ssh/config 别名", text: $config.host)
                    .textFieldStyle(.roundedBorder).controlSize(.small)
                HStack(spacing: 6) {
                    TextField("用户（可选）", text: $user).textFieldStyle(.roundedBorder)
                    TextField("端口", text: $sshPort).textFieldStyle(.roundedBorder).frame(width: 64)
                }
                .controlSize(.small)
                
                Picker("认证方式", selection: $config.sshAuthMethod) {
                    ForEach(SSHAuthMethod.allCases, id: \.self) { method in
                        Text(method == .password ? "密钥优先 + 密码回退" : "Agent / 密钥").tag(method)
                    }
                }
                .controlSize(.small)
                .pickerStyle(.segmented)
                
                if config.sshAuthMethod == .privateKey {
                    TextField("私钥路径（可选）", text: $identity)
                        .textFieldStyle(.roundedBorder).controlSize(.small)
                    Text("若私钥已加密，请提前运行 ssh-add 添加到 SSH agent")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("沿用 SSH config 与跳板配置。先尝试密钥/agent，失败且目标支持密码时才询问；跳板仅用密钥/agent。首次连接请先在终端核验主机指纹。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                
                TextField("跳板机（可选，如 user@bastion）", text: $jump)
                    .textFieldStyle(.roundedBorder).controlSize(.small)
            }

            if config.kind == .p2p {
                Picker("角色", selection: $config.p2pRole) {
                    ForEach(P2PRole.allCases, id: \.self) { role in
                        Text(role.rawValue).tag(role)
                    }
                }
                .controlSize(.small)
                .pickerStyle(.segmented)
                Toggle("尝试 IPv4/IPv6 打洞直连", isOn: $config.p2pIPv6Direct)
                    .toggleStyle(.checkbox).controlSize(.small)
                Text("优先尝试 IPv4 UDP 打洞和 TCP/NAT 直连；不通时尝试 IPv6；都失败才使用 SSH 中继。只有双方都开启时才交换公网地址或端口候选。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                SecureField(hasP2PKey ? "预共享密钥（留空继续使用）" : "预共享密钥（房主和加入者必须相同）", text: $p2pKey)
                    .textFieldStyle(.roundedBorder).controlSize(.small)
                Text(hasP2PKey ? "已在本次应用进程中保存密钥；留空表示继续使用，无需重新输入。" : "密钥仅保存在本次应用进程内存，不写入配置文件或命令行；关闭应用后需要重新输入。")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    TextField("我的虚拟 IP", text: $p2pVirtualIP)
                        .textFieldStyle(.roundedBorder)
                    if config.p2pRole == .peer {
                        TextField("房主 IP", text: $p2pMasterIP)
                            .textFieldStyle(.roundedBorder)
                    } else {
                        TextField("加入者 IP/CIDR（逗号分隔）", text: $p2pPeerIP)
                            .textFieldStyle(.roundedBorder)
                    }
                }
                .controlSize(.small)
                Text("服务器通常只兜底流量，不安装 MTunl 服务端软件。房主可填加入者 IP 或 CIDR（逗号分隔），加入者只填房主虚拟 IP。")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 6) {
                TextField("\(listenLabel)地址", text: $config.bindAddress).textFieldStyle(.roundedBorder)
                TextField("端口", text: $listenPort).textFieldStyle(.roundedBorder).frame(width: 64)
            }
            .controlSize(.small)

            if config.kind == .p2p {
                TextField("服务器中继端口", text: $targetPort)
                    .textFieldStyle(.roundedBorder).controlSize(.small).frame(width: 128)
            }

            if config.kind.needsTarget {
                HStack(spacing: 6) {
                    TextField(targetPlaceholder, text: $config.targetHost)
                        .textFieldStyle(.roundedBorder)
                    TextField("端口", text: $targetPort).textFieldStyle(.roundedBorder).frame(width: 64)
                }
                .controlSize(.small)
            }

            if config.kind != .p2p {
                Toggle("守护进程启动时自动开启", isOn: $config.autoStart)
                    .toggleStyle(.checkbox).controlSize(.small)
            }

            if config.exposesToNetwork {
                Label("非回环地址会让局域网其他设备访问这个端口", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2).foregroundStyle(.orange)
            }
            if let preview {
                Text(preview)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("取消", action: cancel)
                    .controlSize(.small)
                    .foregroundStyle(.white)
                Button("保存") { commit() }
                    .controlSize(.small)
                    .foregroundStyle(.white)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func port(_ text: String) -> Int {
        Int(text.trimmingCharacters(in: .whitespaces)) ?? 0
    }

    private func build() -> TunnelConfig? {
        var result = config
        result.name = config.name.trimmingCharacters(in: .whitespaces)
        result.listenPort = port(listenPort)
        result.targetPort = config.kind.needsTarget || config.kind == .p2p ? port(targetPort) : 0
        if config.kind == .p2p {
            result.autoStart = false
            result.bindAddress = TunnelConfig.loopback
            result.targetHost = TunnelConfig.loopback
            result.p2pVirtualIP = p2pVirtualIP.trimmingCharacters(in: .whitespaces)
            if config.p2pRole == .master {
                result.p2pMasterIP = result.p2pVirtualIP
                let peer = p2pPeerIP.trimmingCharacters(in: .whitespaces)
                result.p2pPeerIP = peer.isEmpty ? nil : peer
            } else {
                let master = p2pMasterIP.trimmingCharacters(in: .whitespaces)
                result.p2pMasterIP = master.isEmpty ? nil : master
                result.p2pPeerIP = nil
            }
        }
        if !config.kind.needsTarget { result.targetHost = "" }
        let trimmedPort = sshPort.trimmingCharacters(in: .whitespaces)
        result.sshPort = trimmedPort.isEmpty ? nil : Int(trimmedPort) ?? 0
        result.user = user.isEmpty ? nil : user.trimmingCharacters(in: .whitespaces)
        result.identityFile = identity.isEmpty ? nil : identity.trimmingCharacters(in: .whitespaces)
        result.jumpHost = jump.isEmpty ? nil : jump.trimmingCharacters(in: .whitespaces)
        if !config.kind.usesSSH {
            result.host = ""
            result.user = nil
            result.sshPort = nil
            result.identityFile = nil
            result.jumpHost = nil
        }
        return result
    }

    private func commit() {
        guard let built = build() else { return }
        do {
            try built.validate()
            if built.kind == .p2p {
                let bytes = Array(p2pKey.utf8)
                if p2pKey.isEmpty {
                    guard hasP2PKey else {
                        error = "首次保存或启动 P2P 时必须填写预共享密钥"
                        return
                    }
                } else {
                    guard bytes.count <= 1023,
                          bytes.allSatisfy({ $0 >= 32 && $0 != 127 }) else {
                        error = "P2P 预共享密钥必须为 1–1023 字节且不能含控制字符"
                        return
                    }
                }
            }
            error = nil
            save(built, built.kind == .p2p && !p2pKey.isEmpty ? p2pKey : nil)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
