import AppKit
import SwiftUI
import TunnelCore

struct MihomoPanel: View {
    @ObservedObject var model: TunnelModel
    @State private var path: String
    @State private var mirror: String
    @State private var rulesText: String
    @State private var mixedPort: String
    @State private var selectedTunnel: UUID?

    init(model: TunnelModel) {
        self.model = model
        let settings = model.mihomoSettings
        _path = State(initialValue: settings.binaryPath)
        _mirror = State(initialValue: settings.mirrorURL)
        _rulesText = State(initialValue: settings.rules.joined(separator: "\n"))
        _mixedPort = State(initialValue: String(settings.mixedPort))
        _selectedTunnel = State(initialValue: settings.dynamicTunnelID)
    }

    private var dynamicTunnels: [TunnelConfig] {
        model.configs.filter { $0.kind == .dynamic }
    }

    private var statusText: String {
        switch model.mihomoStatus.state {
        case .stopped: return "已停止"
        case .starting: return "启动中"
        case .running: return model.mihomoStatus.captureStatusText
        case .failed: return "失败"
        }
    }

    private var status: MihomoStatus { model.mihomoStatus }
    private var active: Bool { status.state == .running || status.state == .starting }
    private var tint: Color {
        switch status.state {
        case .failed: return .red
        case .starting: return .orange
        case .running: return status.tunEnabled == true ? .green : .orange
        case .stopped: return .secondary
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                StatusBadge(text: statusText, color: tint)
                Spacer()
                Button("重置授权") { model.send("mihomo-helper-reset") }.disabled(active)
                Button(status.state == .running && status.tunEnabled == false ? "重新启动" : (active ? "停止" : "启动")) {
                    model.toggleMihomo()
                }
                .buttonStyle(.borderedProminent)
                .disabled(status.state == .failed && selectedTunnel == nil)
            }.padding(.horizontal, 22).padding(.vertical, 14)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let error = status.tunError { Notice(message: error, warning: true) }
                    if status.tunEnabled != true, let message = status.message {
                        if status.state == .failed { Notice(message: message) }
                        else { Text(message).font(.callout).foregroundStyle(.secondary) }
                    }
                    kernel
                    routing
                }.padding(.horizontal, 22).padding(.bottom, 20).padding(.top, 3)
            }
        }
        .onChange(of: path) { _ in save() }
        .onChange(of: mirror) { _ in save() }
        .onChange(of: rulesText) { _ in save() }
        .onChange(of: mixedPort) { _ in save() }
        .onChange(of: selectedTunnel) { _ in save() }
    }

    private var kernel: some View {
        SettingsCard(title: "内核与网络", icon: "cpu") {
            FieldRow(label: "内核路径") {
                HStack {
                    TextField("留空使用缓存内核", text: $path)
                    Button("选择…") { chooseBinary() }
                }
            }
            FieldRow(label: "镜像前缀") {
                TextField("HTTPS 地址（可选）", text: $mirror)
            }
            FieldRow(label: "混合端口") {
                HStack {
                    TextField("17890", text: $mixedPort).frame(width: 86)
                    Spacer()
                    if path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button(status.downloadButtonTitle) { model.downloadMihomo() }
                            .disabled(status.downloadInProgress == true)
                    }
                }
            }
            if status.actualVersion != nil || status.cachedKernel != nil {
                FieldRow(label: "内核版本") {
                    if let version = status.actualVersion { Text("运行中 · \(version)") }
                    if let kernel = status.cachedKernel { Text("缓存 · \(kernel.version)").foregroundStyle(.secondary) }
                }.font(.callout)
            }
            if let error = status.versionError { Notice(message: error, warning: true) }
            if let message = status.downloadMessage {
                Label(message, systemImage: "arrow.down.circle").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var routing: some View {
        SettingsCard(title: "SSH 出口与规则", icon: "point.3.connected.trianglepath.dotted") {
            FieldRow(label: "SOCKS 出口") {
                Picker("SSH SOCKS 出口", selection: $selectedTunnel) {
                    Text("选择动态隧道").tag(UUID?.none)
                    ForEach(dynamicTunnels) { tunnel in
                        Text(tunnel.name).tag(UUID?.some(tunnel.id))
                    }
                }.labelsHidden()
            }
            FieldRow(label: "匹配规则") {
                TextEditor(text: $rulesText)
                    .font(.system(.callout, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(6).frame(height: 106)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(alignment: .topLeading) {
                        if rulesText.isEmpty {
                            Text("DOMAIN-SUFFIX,example.com\nGEOSITE,geolocation-!cn")
                                .font(.system(.callout, design: .monospaced)).foregroundStyle(.tertiary)
                                .padding(10).allowsHitTesting(false)
                        }
                    }
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                    .accessibilityLabel("匹配规则")
                Text("每行一条，不写出口策略。匹配时走 SSH 出口，其余流量直连。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func chooseBinary() {
        let panel = NSOpenPanel()
        panel.title = "选择 Mihomo 可执行文件"
        panel.message = "选择本机已有的 Mihomo 内核；选择后不会自动下载。"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = true
        if panel.runModal() == .OK, let url = panel.url {
            path = url.path
        }
    }

    private func save() {
        let values = rulesText.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let settings = MihomoSettings(
            enabled: true,
            binaryPath: path.trimmingCharacters(in: .whitespacesAndNewlines),
            mirrorURL: mirror.trimmingCharacters(in: .whitespacesAndNewlines),
            dynamicTunnelID: selectedTunnel,
            rules: values,
            mixedPort: Int(mixedPort) ?? 17890,
            controllerPort: model.mihomoSettings.controllerPort,
            autoRoute: true
        )
        model.saveMihomo(settings)
    }
}
