import Foundation
import Darwin

/// Login-time autostart for the app through a per-user LaunchAgent.
/// Starts MTunl.app which will launch the daemon via ensureDaemon().
public enum LaunchAgent {
    public static let label = "local.mtunl.daemon"
    /// Passed by the login LaunchAgent so startup stays in the menu bar.
    public static let backgroundArgument = "--background"

    public static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    public static var logPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/mtunl.log").path
    }

    /// Launches MTunl.app at login. The app will start the daemon if needed.
    /// `executable` is the path to MTunl.app/Contents/MacOS/MTunl.
    public static func plist(executable: String) throws -> Data {
        guard let appPath = executable.components(separatedBy: "/Contents/MacOS/").first,
              appPath.hasSuffix(".app") else {
            throw TunnelValidationError("可执行文件路径必须在 .app bundle 中")
        }
        let dictionary: [String: Any] = [
            "Label": label,
            "ProgramArguments": ["/usr/bin/open", "-g", "-a", appPath, "--args", backgroundArgument],
            "RunAtLoad": true,
            "ProcessType": "Interactive",
        ]
        return try PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0)
    }

    /// True only on the first manually launched run. Login autostart and later
    /// manual starts stay in the menu bar until the user opens the control center.
    public static func shouldShowControl(arguments: [String], hasShown: Bool) -> Bool {
        !arguments.contains(backgroundArgument) && !hasShown
    }

    /// Rewrites an existing login agent plist with the current arguments without
    /// reloading launchd, so a running app is not spawned a second time.
    public static func migrateLegacyLogin(executable: String) throws {
        guard isInstalled else { return }
        let existing = try Data(contentsOf: plistURL)
        let updated = try plist(executable: executable)
        guard existing != updated else { return }
        try updated.write(to: plistURL, options: .atomic)
    }

    public static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    public static func install(executable: String) throws {
        guard executable.hasPrefix("/") else { throw TunnelValidationError("可执行文件路径必须是绝对路径") }
        let directory = plistURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try plist(executable: executable).write(to: plistURL, options: .atomic)
        _ = launchctl(["bootout", "gui/\(getuid())/\(label)"]) // reload if already loaded
        let result = launchctl(["bootstrap", "gui/\(getuid())", plistURL.path])
        guard result.status == 0 else {
            throw TunnelValidationError("launchctl 失败：\(result.output)")
        }
    }

    public static func uninstall() throws {
        _ = launchctl(["bootout", "gui/\(getuid())/\(label)"])
        if isInstalled { try FileManager.default.removeItem(at: plistURL) }
    }

    private static func launchctl(_ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return (-1, error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
