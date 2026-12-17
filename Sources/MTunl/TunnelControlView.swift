import AppKit
import SwiftUI
import TunnelCore

private enum ControlPage: String, CaseIterable, Identifiable {
    case tunnels, mihomo, notifications, general
    var id: String { rawValue }

    var title: String {
        switch self {
        case .tunnels: return "隧道管理"
        case .mihomo: return "流量接管"
        case .notifications: return "通知设置"
        case .general: return "通用"
        }
    }

    var icon: String {
        switch self {
        case .tunnels: return "arrow.left.arrow.right"
        case .mihomo: return "network"
        case .notifications: return "bell"
        case .general: return "gearshape"
        }
    }
}

struct TunnelControlView: View {
    @ObservedObject var model: TunnelModel
    @State private var page: ControlPage = .tunnels
    @State private var editing: TunnelConfig?

    private var subtitle: String {
        switch page {
        case .tunnels: return "共 \(model.configs.count) 条隧道 · \(model.configs.filter { model.isActive($0) }.count) 条已启用"
        case .mihomo: return "通过 Mihomo TUN 按规则分流。设置自动保存。"
        case .notifications: return "隧道断线或恢复时推送通知。地址留空可关闭对应服务。"
        case .general: return "管理登录启动、诊断日志和后台进程。"
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 182).background(.thinMaterial)
            Divider()
            VStack(spacing: 0) {
                HStack {
                    Heading(title: page.title, detail: subtitle, prominent: true)
                    if page == .tunnels && !model.configs.isEmpty { newButton }
                }
                .padding(.horizontal, 24).padding(.vertical, 18)
                Divider()
                if let message = model.menuErrorMessage {
                    Notice(message: message).lineLimit(4).padding(.horizontal, 24).padding(.top, 12)
                }
                switch page {
                case .notifications: NotificationEditor { page = .tunnels }
                case .mihomo: MihomoPanel(model: model)
                case .tunnels:
                    if model.configs.isEmpty {
                        VStack(spacing: 12) {
                            SymbolTile(symbol: "arrow.left.arrow.right", size: 54)
                            Text("还没有隧道").font(.title3.weight(.semibold))
                            Text("创建端口转发、SOCKS 代理或 P2P 连接。 ").foregroundStyle(.secondary)
                            newButton.padding(.top, 4)
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScrollView { tunnels.padding(22) }
                    }
                case .general: ScrollView { generalPage.padding(22) }
                }
            }.background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 780, minHeight: 540)
        .sheet(item: $editing) { config in
            TunnelEditor(
                initial: config,
                isNew: !model.configs.contains(where: { $0.id == config.id }),
                hasP2PKey: model.hasP2PKey(for: config),
                operationError: model.menuErrorMessage,
                save: { updated, key in
                    if model.upsert(updated, p2pPreSharedKey: key) { editing = nil }
                },
                cancel: { editing = nil }
            )
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                SymbolTile(symbol: "arrow.left.arrow.right")
                Text("MTunl").font(.title2.bold())
            }.padding(.leading, 8).padding(.bottom, 12)
            ForEach(ControlPage.allCases) { item in
                if item == .tunnels || item == .notifications {
                    Text(item == .tunnels ? "连接" : "偏好设置")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .padding(.leading, 10).padding(.top, 14).padding(.bottom, 3)
                }
                Button { page = item } label: {
                    HStack(spacing: 9) {
                        Image(systemName: item.icon).foregroundStyle(Color.accentColor).frame(width: 19)
                        Text(item.title).fontWeight(page == item ? .semibold : .regular)
                        Spacer()
                        if item == .tunnels {
                            Text("\(model.configs.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 10).frame(height: 34)
                    .background(Color.accentColor.opacity(page == item ? 0.16 : 0), in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityAddTraits(page == item ? .isSelected : [])
            }
            Spacer()
            Divider()
            DaemonStatus(running: model.daemonRunning).padding(10)
        }.padding(12).padding(.top, 9)
    }

    private var newButton: some View {
        Button { editing = TunnelConfig(name: "") } label: {
            Label("新建隧道", systemImage: "plus")
        }.buttonStyle(.borderedProminent).keyboardShortcut("n").fixedSize()
    }

    private var tunnels: some View {
        VStack(spacing: 0) {
            ForEach(model.configs) { config in
                if config.id != model.configs.first?.id { Divider().padding(.leading, 60) }
                TunnelRow(
                    config: config, status: model.status(for: config), active: model.isActive(config),
                    toggle: { model.toggle(config) }, edit: { editing = config },
                    copy: { model.copyCommand(config) }, openTerminal: { model.openTerminalSession(config) },
                    openSFTP: { model.openSFTPBrowser(config) }, delete: { model.delete(config) },
                    banPeer: { model.banP2PPeer(config, virtualIP: $0) }
                )
            }
        }.cardSurface(inset: 0)
    }

    private var generalPage: some View {
        VStack(spacing: 16) {
            SettingsCard(title: "启动与诊断", icon: "macwindow") {
                HStack {
                    Heading(title: "登录时自启", detail: "在后台启动，仅显示菜单栏图标。")
                    Toggle("登录时自启", isOn: Binding(get: { model.agentInstalled }, set: { model.setLoginStart($0) }))
                        .labelsHidden().toggleStyle(.switch)
                }
                Divider()
                HStack {
                    Heading(title: "运行日志", detail: "~/Library/Logs")
                    Button("打开日志目录") {
                        let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs", isDirectory: true)
                        NSWorkspace.shared.open(directory)
                    }
                }
            }
            SettingsCard(title: "退出", icon: "power") {
                HStack {
                    Heading(title: "保留后台连接", detail: "关闭菜单栏和窗口，守护进程继续运行隧道。")
                    Button("退出界面") { NSApp.terminate(nil) }
                }
                Divider()
                HStack {
                    Heading(title: "结束所有连接", detail: "停止所有隧道，同时退出守护进程和界面。")
                    Button("全部停止并退出", role: .destructive) { model.quitDaemonAndApp() }
                }
            }
        }
    }
}
