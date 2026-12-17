import SwiftUI
import TunnelCore

struct SymbolTile: View {
    let symbol: String
    var tint: Color = .accentColor
    var size: CGFloat = 34

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.46, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct StatusBadge: View {
    let text: String
    let color: Color
    var compact = false

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.caption.weight(.medium)).foregroundStyle(compact ? Color.secondary : .primary)
        }
        .padding(.horizontal, compact ? 0 : 9)
        .padding(.vertical, compact ? 0 : 5)
        .background(color.opacity(compact ? 0 : 0.12), in: Capsule())
        .fixedSize()
    }
}

struct DaemonStatus: View {
    let running: Bool
    var body: some View {
        StatusBadge(text: running ? "守护进程运行中" : "守护进程未运行", color: running ? .green : .red, compact: true)
    }
}

struct Heading: View {
    let title: String
    let detail: String
    var prominent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(prominent ? .title2.bold() : .body.weight(.medium))
            Text(detail).font(prominent ? .callout : .caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SettingsCard<Content: View>: View {
    let title: String
    let icon: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 7) {
                Image(systemName: icon).foregroundStyle(Color.accentColor).frame(width: 18)
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            }
            content()
        }
        .textFieldStyle(.roundedBorder)
        .cardSurface()
    }
}

extension View {
    func cardSurface(inset: CGFloat = 16) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return padding(inset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.68), in: shape)
            .overlay(shape.strokeBorder(.quaternary, lineWidth: 1).allowsHitTesting(false))
    }
}

struct FieldRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(label).font(.callout).foregroundStyle(.secondary)
                .frame(width: 84, alignment: .trailing).padding(.top, 4)
            VStack(alignment: .leading, spacing: 5) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct Notice: View {
    let message: String
    var warning = false

    var body: some View {
        Label(message, systemImage: warning ? "exclamationmark.triangle.fill" : "exclamationmark.circle.fill")
            .font(.callout).foregroundStyle(warning ? Color.orange : .red)
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            .padding(9).frame(maxWidth: .infinity, alignment: .leading)
            .background((warning ? Color.orange : .red).opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
            .help(message)
    }
}

extension TunnelConfig {
    var kindTile: SymbolTile {
        switch kind {
        case .dynamic: return SymbolTile(symbol: "globe", tint: .indigo)
        case .local: return SymbolTile(symbol: "arrow.down.left", tint: .blue)
        case .remote: return SymbolTile(symbol: "arrow.up.right", tint: .teal)
        case .relay: return SymbolTile(symbol: "arrow.triangle.swap", tint: .purple)
        case .p2p: return SymbolTile(symbol: "person.2", tint: .cyan)
        }
    }

    var quickEndpoint: String {
        switch kind {
        case .dynamic: return "SOCKS5 · \(bindAddress):\(listenPort)"
        case .p2p: return "P2P \(p2pRole.rawValue) · \(p2pVirtualIP)"
        case .relay: return "中转 · \(listenPort) → \(targetHost):\(targetPort)"
        case .local, .remote:
            let side = kind == .local ? "本地" : "远程"
            return "\(side) · \(targetHost):\(targetPort) → \(listenPort)"
        }
    }
}
