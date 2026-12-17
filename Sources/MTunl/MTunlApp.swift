import AppKit
import SwiftUI
import TunnelCore

@main
struct MTunlApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra("MTunl", systemImage: "arrow.left.arrow.right") {
            TunnelMenuView(model: delegate.model, showControl: { delegate.showControl() })
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = TunnelModel()
    private var window: NSWindow?
    private let shownKey = "hasShownControlCenter"

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let path = Bundle.main.executablePath {
            do { try LaunchAgent.migrateLegacyLogin(executable: path) }
            catch { model.errorMessage = "更新登录项失败：\(error.localizedDescription)" }
        }
        if LaunchAgent.shouldShowControl(arguments: CommandLine.arguments,
                                         hasShown: UserDefaults.standard.bool(forKey: shownKey)) {
            showControl()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func showControl() {
        if window == nil {
            let control = NSWindow(contentViewController: NSHostingController(rootView: TunnelControlView(model: model)))
            control.title = "MTunl · 控制中心"
            control.isReleasedWhenClosed = false
            control.isRestorable = false
            control.contentMinSize = NSSize(width: 780, height: 540)
            control.setContentSize(NSSize(width: 920, height: 660))
            control.center()
            window = control
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        UserDefaults.standard.set(true, forKey: shownKey)
    }
}
