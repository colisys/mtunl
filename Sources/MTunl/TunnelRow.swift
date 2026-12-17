import SwiftUI
import AppKit
import TunnelCore

struct TunnelRow: View {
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

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                config.kindTile
                VStack(alignment: .leading, spacing: 4) {
                    Text(config.name).font(.headline).lineLimit(1)
                    Text(config.summary).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(config.name + "\n" + config.summary)
                TunnelStateLabel(config: config, status: status)
                Button(active ? "停止" : "启动", action: toggle)
                    .fixedSize()
                    .buttonStyle(.bordered)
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

            if config.kind == .p2p, config.p2pRole == .master,
               let peers = status?.p2pPeers, !peers.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    Text("房间成员 · \(peers.count)").font(.caption.weight(.semibold))
                    ForEach(peers) { peer in
                        HStack(spacing: 6) {
                            Circle().fill(peer.connected ? Color.green : Color.secondary)
                                .frame(width: 6, height: 6)
                            Text(peer.virtualIP).font(.callout.monospacedDigit())
                            Text(peer.transport.map {
                                switch $0 { case .direct4: return "IPv4直连"; case .direct6: return "IPv6直连"; case .relay: return "SSH中继" }
                            } ?? "等待模式协商").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("封禁", role: .destructive) { banPeer(peer.virtualIP) }.controlSize(.small)
                        }
                    }
                }
                .padding(10).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                .padding(.leading, 46)
            }
            if config.exposesToNetwork {
                Label("监听 \(config.bindAddress)，局域网可访问", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange).padding(.leading, 46)
            }
            if let message = status?.message, status?.state != .running {
                Text(message)
                    .font(.callout).foregroundStyle(status?.state == .failed ? Color.red : .secondary)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled).padding(.leading, 46)
            }
        }.padding(.horizontal, 15).padding(.vertical, 14)
    }
}

struct TunnelStateLabel: View {
    let config: TunnelConfig
    let status: TunnelStatus?

    var compact = false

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
        StatusBadge(text: compactText, color: color, compact: compact)
            .help(status?.message.map { stateText + "\n" + $0 } ?? stateText)
    }

    private var compactText: String {
        guard compact else { return stateText }
        switch status?.state {
        case .running: return "运行中"
        case .waiting: return "重试中"
        default: return stateText
        }
    }
}
