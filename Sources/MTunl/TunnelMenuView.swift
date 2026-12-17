import AppKit
import SwiftUI
import TunnelCore

struct TunnelMenuView: View {
    @ObservedObject var model: TunnelModel
    let showControl: () -> Void
    @State private var hovered: UUID?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                SymbolTile(symbol: "arrow.left.arrow.right", size: 24)
                Text("快速连接").font(.headline)
                Spacer()
                DaemonStatus(running: model.daemonRunning)
            }
            .padding(.horizontal, 14).frame(height: 42)
            Divider()
            if model.configs.isEmpty {
                HStack {
                    SymbolTile(symbol: "plus.circle")
                    Heading(title: "尚未配置隧道", detail: "在控制中心新建第一条隧道。")
                }.padding(16)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.configs) { config in
                            quickRow(config)
                                .overlay(alignment: .bottom) {
                                    if config.id != model.configs.last?.id {
                                        Divider().padding(.leading, 46)
                                    }
                                }
                        }
                    }.padding(.horizontal, 6)
                }
                .scrollDisabled(model.configs.count <= 6)
                .frame(height: CGFloat(min(model.configs.count, 6)) * 48)
            }
            if let message = model.menuErrorMessage {
                Notice(message: message).lineLimit(3).padding(8)
            }
            Divider()
            HStack {
                Button(action: showControl) { Label("控制中心…", systemImage: "sidebar.left") }
                Spacer()
                Button("退出界面") { NSApp.terminate(nil) }.help("隧道继续由守护进程运行")
            }
            .buttonStyle(.borderless).padding(.horizontal, 14).frame(height: 36)
            .background(.primary.opacity(0.035))
        }
        .frame(width: 376)
    }

    private func quickRow(_ config: TunnelConfig) -> some View {
        let status = model.status(for: config)
        var tile = config.kindTile
        tile.size = 28
        return HStack(spacing: 9) {
            tile
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(config.name).font(.body.weight(.medium)).lineLimit(1)
                    if config.exposesToNetwork {
                        Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                            .help("监听 \(config.bindAddress)，局域网可访问")
                    }
                }
                Text(config.quickEndpoint).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(config.name + "\n" + config.summary)
            TunnelStateLabel(config: config, status: status, compact: true)
            Button(model.isActive(config) ? "停止" : "启动") { model.toggle(config) }
                .controlSize(.small).fixedSize()
        }
        .padding(.horizontal, 8).frame(height: 48)
        .background(Color.accentColor.opacity(hovered == config.id ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hovered = config.id } else if hovered == config.id { hovered = nil }
        }
    }
}
