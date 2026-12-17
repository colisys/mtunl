import SwiftUI
import TunnelCore

/// Edits a copy of a tunnel. Ports are held as text so a half-typed value
/// never turns into a bogus number; `validate()` has the final say on save.
struct TunnelEditor: View {
    let isNew: Bool
    let hasP2PKey: Bool
    let operationError: String?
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

    init(initial: TunnelConfig, isNew: Bool, hasP2PKey: Bool = false, operationError: String? = nil, save: @escaping (TunnelConfig, String?) -> Void, cancel: @escaping () -> Void) {
        self.operationError = operationError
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
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                config.kindTile
                Heading(title: isNew ? "新建隧道" : "编辑隧道", detail: config.kind.directionDescription, prominent: true)
            }.padding(.horizontal, 22).padding(.vertical, 16)
            Divider()
            ScrollView {
                VStack(spacing: 14) {
                    SettingsCard(title: "基本信息", icon: "slider.horizontal.3") {
                        FieldRow(label: "名称") { TextField("隧道名称（必填）", text: $config.name) }
                        FieldRow(label: "类型") {
                            Picker("类型", selection: $config.kind) {
                                ForEach(TunnelKind.allCases, id: \.self) { Text($0.title).tag($0) }
                            }.labelsHidden()
                        }
                    }
                    if config.kind.usesSSH { sshFields }
                    if config.kind == .p2p { roomFields }
                    endpoints
                    if let preview {
                        DisclosureGroup("命令预览") {
                            ScrollView {
                                Text(preview).font(.system(.callout, design: .monospaced))
                                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true).padding(10)
                            }.frame(height: 88)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                        }.cardSurface(inset: 12)
                    }
                }.padding(18)
            }
            Divider()
            VStack(spacing: 10) {
                if let message = error ?? operationError { Notice(message: message).lineLimit(4) }
                HStack {
                    if config.kind != .p2p {
                        Toggle("守护进程启动时自动开启", isOn: $config.autoStart).toggleStyle(.checkbox)
                    }
                    Spacer()
                    Button("取消", action: cancel).keyboardShortcut(.cancelAction)
                    Button("保存") { commit() }.keyboardShortcut(.defaultAction)
                }
            }.padding(.horizontal, 20).padding(.vertical, 14)
        }
        .frame(width: 630, height: 620)
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var sshFields: some View {
        SettingsCard(title: "SSH 连接", icon: "terminal") {
            FieldRow(label: "主机") {
                HStack {
                    TextField("SSH 主机或 ~/.ssh/config 别名", text: $config.host)
                    TextField("端口", text: $sshPort).frame(width: 76)
                }
            }
            FieldRow(label: "用户") { TextField("用户名（可选）", text: $user) }
            FieldRow(label: "认证方式") {
                Picker("认证方式", selection: $config.sshAuthMethod) {
                    ForEach(SSHAuthMethod.allCases, id: \.self) { method in
                        Text(method == .password ? "密钥优先 + 密码回退" : "Agent / 密钥").tag(method)
                    }
                }.labelsHidden().pickerStyle(.segmented)
                if config.sshAuthMethod != .privateKey {
                    hint("沿用 SSH config，密钥或 Agent 失败且目标支持密码时才询问。跳板仅用密钥或 Agent。首次连接请先在终端核验主机指纹。")
                }
            }
            if config.sshAuthMethod == .privateKey {
                FieldRow(label: "私钥路径") {
                    TextField("私钥文件路径（可选）", text: $identity)
                    hint("若私钥已加密，请提前运行 ssh-add 添加到 SSH Agent。")
                }
            }
            FieldRow(label: "跳板机") { TextField("user@bastion（可选）", text: $jump) }
        }
    }

    private var roomFields: some View {
        SettingsCard(title: "P2P 房间", icon: "person.2") {
            FieldRow(label: "角色") {
                Picker("角色", selection: $config.p2pRole) {
                    ForEach(P2PRole.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented)
            }
            FieldRow(label: "预共享密钥") {
                SecureField(hasP2PKey ? "留空继续使用" : "房主和加入者必须相同", text: $p2pKey)
                hint(hasP2PKey ? "本次已保存密钥，留空即可继续使用。" : "密钥仅保存在应用内存，不写入配置文件或命令行。退出应用后需重新输入。")
            }
            FieldRow(label: "我的虚拟 IP") { TextField("虚拟 IP", text: $p2pVirtualIP) }
            if config.p2pRole == .peer {
                FieldRow(label: "房主 IP") { TextField("房主虚拟 IP", text: $p2pMasterIP) }
            } else {
                FieldRow(label: "加入者") { TextField("加入者 IP 或 CIDR，逗号分隔", text: $p2pPeerIP) }
            }
            FieldRow(label: "直连策略") {
                Toggle("尝试 IPv4/IPv6 打洞直连", isOn: $config.p2pIPv6Direct).toggleStyle(.checkbox)
                hint("双方开启后才交换公网地址或端口候选。优先尝试 IPv4 UDP 打洞和 TCP/NAT 直连，再尝试 IPv6，失败后使用 SSH 中继。服务器无需安装 MTunl。")
            }
        }
    }

    private var endpoints: some View {
        SettingsCard(title: listenLabel, icon: "network") {
            FieldRow(label: "监听地址") {
                HStack {
                    TextField("监听地址", text: $config.bindAddress)
                    TextField("端口", text: $listenPort).frame(width: 76).accessibilityLabel("监听端口")
                }
            }
            if config.kind == .p2p {
                FieldRow(label: "中继端口") { TextField("服务器中继端口", text: $targetPort) }
            }
            if config.kind.needsTarget {
                FieldRow(label: "目标地址") {
                    HStack {
                        TextField(targetPlaceholder, text: $config.targetHost)
                        TextField("端口", text: $targetPort).frame(width: 76).accessibilityLabel("目标端口")
                    }
                }
            }
            if config.exposesToNetwork {
                Notice(message: "非回环地址会让局域网其他设备访问这个端口", warning: true)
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
