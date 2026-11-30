import SwiftUI
import AppKit
import TunnelCore

struct TunnelMenuView: View {
    @ObservedObject var model: TunnelModel
    @State private var editing: TunnelConfig?

    @State private var showingNotifications = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showingNotifications {
                NotificationEditor { showingNotifications = false }
            } else if let config = editing {
                TunnelEditor(
                    initial: config,
                    isNew: !model.configs.contains(where: { $0.id == config.id }),
                    hasP2PKey: model.hasP2PKey(for: config),
                    save: { updated, p2pKey in
                        if model.upsert(updated, p2pPreSharedKey: p2pKey) { editing = nil }
                    },
                    cancel: { editing = nil }
                )
            } else {
                list
            }

            if let message = model.menuErrorMessage {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            footer
        }
        .padding(12)
        .frame(width: 340)
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("MTunl", systemImage: "arrow.left.arrow.right").font(.headline)
                Spacer()
                Circle()
                    .fill(model.daemonRunning ? Color.green : Color.red)
                    .frame(width: 8, height: 8)
                    .help(model.daemonRunning ? "守护进程运行中" : "守护进程未运行")
                    .accessibilityLabel(model.daemonRunning ? "守护进程运行中" : "守护进程未运行")
                Button {
                    editing = TunnelConfig(name: "")
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.plain)
                .help("新建隧道")
                .accessibilityLabel("新建隧道")
            }
            HStack {
                Button("通知设置…") { showingNotifications = true }
                Button("打开日志目录") {
                    let directory = FileManager.default.homeDirectoryForCurrentUser
                        .appendingPathComponent("Library/Logs", isDirectory: true)
                    NSWorkspace.shared.open(directory)
                }
            }
            .controlSize(.small).font(.caption)
            MihomoPanel(model: model)

            if model.configs.isEmpty {
                Text("还没有隧道，点右上角 + 新建。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(model.configs) { config in
                            TunnelRow(
                                config: config,
                                status: model.status(for: config),
                                active: model.isActive(config),
                                toggle: {
                                    model.toggle(config)
                                },
                                edit: { editing = config },
                                copy: { model.copyCommand(config) },
                                openTerminal: { model.openTerminalSession(config) },
                                openSFTP: { model.openSFTPBrowser(config) },
                                delete: { model.delete(config) },
                                banPeer: { ip in model.banP2PPeer(config, virtualIP: ip) }
                            )
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
        }
    }

    private var footer: some View {
        HStack {
            Toggle("登录时自启", isOn: Binding(
                get: { model.agentInstalled },
                set: { model.setLoginStart($0) }
            ))
            .toggleStyle(.checkbox)
            .controlSize(.small)
            Spacer()
            Button("退出界面") { NSApplication.shared.terminate(nil) }
                .controlSize(.small)
                .foregroundStyle(.white)
                .help("只关闭菜单栏界面，隧道继续由守护进程运行")
            Button("全部停止并退出") { model.quitDaemonAndApp() }
                .controlSize(.small)
                .foregroundStyle(.white)
        }
    }
    

}

private struct TunnelRow: View {
    let config: TunnelConfig
    let status: TunnelStatus?
    let active: Bool
    let toggle: () -> Void
    let edit: () -> Void
    let copy: () -> Void
    let openTerminal: () -> Void
    let openSFTP: () -> Void
    let delete: () -> Void
    let banPeer: (String) -> Void

    private var color: Color {
        switch status?.state {
        case .running: return .green
        case .starting, .awaitingPeer, .waiting: return .orange
        case .failed: return .red
        default: return .secondary
        }
    }

    private var stateText: String {
        guard let status else { return "未知" }
        switch status.state {
        case .stopped: return "已停止"
        case .starting: return "连接中…"
        case .awaitingPeer: return config.p2pRole == .master ? "等待加入者" : "等待房主"
        case .running:
            switch status.p2pTransport {
            case .direct4: return "运行中 · IPv4 直连"
            case .direct6: return "运行中 · IPv6 直连"
            case .relay: return "运行中 · SSH 中继"
            case nil: return "运行中"
            }
        case .waiting: return "重试中" + (status.retryIn.map { "（\($0) 秒）" } ?? "")
        case .failed: return "失败"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
                Text(config.name).font(.subheadline.weight(.medium)).lineLimit(1)
                Text(stateText).font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button(active ? "停止" : "启动", action: toggle)
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .foregroundStyle(.white)
                Menu {
                    Button("编辑", action: edit)
                    Button("复制命令", action: copy)
                    if config.kind != .p2p {
                        Button("打开终端会话", action: openTerminal)
                        Button("SFTP 文件管理", action: openSFTP)
                    }
                    Divider()
                    Button("删除", role: .destructive, action: delete)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("更多操作")
            }
            Text(config.summary)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if config.kind == .p2p, config.p2pRole == .master,
               let peers = status?.p2pPeers, !peers.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(peers) { peer in
                        HStack(spacing: 6) {
                            Circle().fill(peer.connected ? Color.green : Color.secondary)
                                .frame(width: 6, height: 6)
                            Text(peer.virtualIP).font(.caption2.monospacedDigit())
                            Text(peer.transport.map {
                                switch $0 { case .direct4: return "IPv4直连"; case .direct6: return "IPv6直连"; case .relay: return "SSH中继" }
                            } ?? "等待模式协商").font(.caption2).foregroundStyle(.secondary)
                            Spacer()
                            Button("封禁") { banPeer(peer.virtualIP) }
                                .controlSize(.mini)
                                .foregroundStyle(.red)
                        }
                    }
                }
                .padding(.top, 2)
            }
            if config.exposesToNetwork {
                Label("监听 \(config.bindAddress)，局域网可访问", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            if let message = status?.message, status?.state != .running {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(status?.state == .failed ? .red : .secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct NotificationEditor: View {
    let close: () -> Void
    @State private var bark = ""
    @State private var deviceKey = ""
    @State private var sound = ""
    @State private var group = ""
    @State private var level = ""
    @State private var aesKey = ""
    @State private var aesIV = ""
    @State private var bits = 128
    @State private var mode = TunnelNotifications.Mode.CBC
    @State private var aesEnabled = false
    @State private var ntfy = ""
    @State private var token = ""
    @State private var error: String?
    @State private var readable = false
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("通知设置").font(.subheadline.bold())
            Text("断线与恢复时通知。留空关闭服务。")
                .font(.caption).foregroundStyle(.secondary)
            TabView {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        field("服务器 / 推送地址（HTTPS）", text: $bark, secure: false)
                        field("设备 Key（地址已含 Key 时留空）", text: $deviceKey)
                        TextField("铃声（可选）", text: $sound)
                        TextField("分组（可选）", text: $group)
                        Picker("提醒级别", selection: $level) {
                            Text("使用 Bark 默认值").tag("")
                            ForEach(["active", "timeSensitive", "passive", "critical"], id: \.self) { Text($0).tag($0) }
                        }
                        Toggle("AES 加密", isOn: $aesEnabled)
                        if aesEnabled {
                            HStack {
                                Picker("AES", selection: $bits) {
                                    ForEach([128, 192, 256], id: \.self) { Text(String($0)).tag($0) }
                                }
                                Picker("模式", selection: $mode) {
                                    ForEach(TunnelNotifications.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                                }
                            }
                            Text("填充：\(mode.padding)").foregroundStyle(.secondary)
                            field("密钥（\(bits / 8) 字节）", text: $aesKey)
                            if mode == .CBC { field("IV（留空随机，或填 16 字节）", text: $aesIV) }
                        }
                    }
                    .padding(4)
                }
                .padding(8)
                .frame(maxHeight: .infinity, alignment: .topLeading)
                .tabItem { Text("Bark") }

                VStack(alignment: .leading, spacing: 8) {
                    field("ntfy 主题地址", text: $ntfy, secure: false)
                    field("ntfy 令牌（可选）", text: $token)
                }
                .padding(8)
                .frame(maxHeight: .infinity, alignment: .topLeading)
                .tabItem { Text("ntfy") }
            }
            .frame(height: 278)
            .disabled(!readable || saving)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("取消", action: close).keyboardShortcut(.cancelAction).disabled(saving)
                Button(saving ? "正在测试…" : "测试并保存", action: save)
                    .disabled(!readable || saving).keyboardShortcut(.defaultAction)
            }
        }
        .controlSize(.small)
        .font(.caption)
        .onAppear {
            do {
                let settings = try TunnelNotifications.read()
                bark = settings?.barkURL ?? ""
                deviceKey = settings?.deviceKey ?? ""
                sound = settings?.sound ?? ""
                group = settings?.group ?? ""
                level = settings?.level ?? ""
                aesKey = settings?.aesKey ?? ""
                aesIV = settings?.aesIV ?? ""
                bits = settings?.aesBits ?? (settings?.aesKey.map { $0.utf8.count * 8 } ?? 128)
                mode = settings?.aesMode ?? .CBC
                aesEnabled = settings?.aesEnabled ?? false
                ntfy = settings?.ntfyURL ?? ""
                token = settings?.ntfyToken ?? ""
                readable = true
            } catch { self.error = "无法读取 notifications.json。请检查文件格式、所有者及权限（600）后重新打开。" }
        }
    }

    @MainActor
    private func save() {
        guard readable, !saving else { return }
        saving = true
        error = nil
        var settings = TunnelNotifications.Settings(barkURL: bark.isEmpty ? nil : bark,
            ntfyURL: ntfy.isEmpty ? nil : ntfy, ntfyToken: ntfy.isEmpty || token.isEmpty ? nil : token)
        settings.deviceKey = bark.isEmpty || deviceKey.isEmpty ? nil : deviceKey
        settings.sound = sound.isEmpty ? nil : sound
        settings.group = group.isEmpty ? nil : group
        settings.level = level.isEmpty ? nil : level
        settings.aesBits = bits
        settings.aesMode = mode
        settings.aesKey = aesKey.isEmpty ? nil : aesKey
        settings.aesIV = aesIV.isEmpty ? nil : aesIV
        settings.aesEnabled = aesEnabled
        Task {
            defer { saving = false }
            do {
                try await TunnelNotifications.testAndSave(settings)
                close()
            } catch {
                self.error = "保存失败：" + error.localizedDescription
            }
        }
    }

    private func field(_ label: String, text: Binding<String>, secure: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).accessibilityHidden(true)
            Group {
                if secure { SecureField("", text: text) } else { TextField("", text: text) }
            }
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(label)
        }
    }

}
