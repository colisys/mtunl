import SwiftUI
import AppKit
import TunnelCore

struct NotificationEditor: View {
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
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 14) {
                    SettingsCard(title: "Bark", icon: "bell.badge") {
                        FieldRow(label: "推送地址") {
                            TextField("HTTPS 服务器或完整推送地址", text: $bark)
                        }
                        FieldRow(label: "设备 Key") {
                            SecureField("地址已含 Key 时留空", text: $deviceKey)
                        }
                        Divider()
                        FieldRow(label: "展示选项") {
                            HStack {
                                TextField("铃声（可选）", text: $sound)
                                TextField("分组（可选）", text: $group)
                            }
                        }
                        FieldRow(label: "提醒级别") {
                            Picker("提醒级别", selection: $level) {
                                Text("使用 Bark 默认值").tag("")
                                ForEach(["active", "timeSensitive", "passive", "critical"], id: \.self) { Text($0).tag($0) }
                            }.labelsHidden()
                        }
                        Divider()
                        encryption
                    }
                    SettingsCard(title: "ntfy", icon: "antenna.radiowaves.left.and.right") {
                        FieldRow(label: "主题地址") { TextField("ntfy 主题地址", text: $ntfy) }
                        FieldRow(label: "访问令牌") { SecureField("令牌（可选）", text: $token) }
                    }
                }.padding(22).disabled(!readable || saving)
            }
            Divider()
            VStack(spacing: 10) {
                if let error { Notice(message: error).lineLimit(5) }
                HStack {
                    Text("测试通过后保存两项服务的设置。 ").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("取消", action: close).keyboardShortcut(.cancelAction).disabled(saving)
                    Button(saving ? "正在测试…" : "测试并保存") { save() }
                        .disabled(!readable || saving).keyboardShortcut(.defaultAction)
                }
            }.padding(.horizontal, 22).padding(.vertical, 14)
        }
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

    @ViewBuilder private var encryption: some View {
        Toggle(isOn: $aesEnabled) {
            Label("AES 加密", systemImage: "lock").font(.body.weight(.medium))
        }.toggleStyle(.switch)
        if aesEnabled {
            FieldRow(label: "加密参数") {
                HStack {
                    Picker("AES", selection: $bits) {
                        ForEach([128, 192, 256], id: \.self) { Text(String($0)).tag($0) }
                    }
                    Picker("模式", selection: $mode) {
                        ForEach(TunnelNotifications.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                }
                Text("填充：\(mode.padding)").font(.caption).foregroundStyle(.secondary)
            }
            FieldRow(label: "密钥") { SecureField("\(bits / 8) 字节", text: $aesKey) }
            if mode == .CBC {
                FieldRow(label: "初始向量 IV") { SecureField("留空随机，或填 16 字节", text: $aesIV) }
            }
        }
    }
}
