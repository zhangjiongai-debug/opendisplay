import AppKit
import Foundation
import Darwin
import Security

/// App side of the daemon socket.
enum KeepAwakeDaemonClient {
    enum ClientError: Error {
        case notRunning
        case auth(String)
        case refused(String)
    }

    struct Status {
        let protocolVersion: Int
        let sleepDisabled: Bool
        let onAC: Bool
        let daemonVersion: String
    }

    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: KeepAwakeConfig.launchDaemonPath)
            && FileManager.default.isExecutableFile(atPath: KeepAwakeConfig.rootExecutablePath)
    }

    static func send(_ command: String) throws -> String {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ClientError.notRunning }
        defer { close(fd) }
        KeepAwakeSocket.setTimeouts(fd, seconds: 3)
        var addr = KeepAwakeSocket.makeAddress(KeepAwakeConfig.socketPath)
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard connected else { throw ClientError.notRunning }
        KeepAwakeSocket.writeLine(fd, command)
        guard let reply = KeepAwakeSocket.readLine(fd) else { throw ClientError.notRunning }
        if reply.hasPrefix("ERR auth") { throw ClientError.auth(reply) }
        guard reply.hasPrefix("OK") else { throw ClientError.refused(reply) }
        return reply
    }

    static func status() throws -> Status {
        let parts = try send("HELLO").split(separator: " ").map(String.init)
        guard parts.count >= 5, let proto = Int(parts[1]) else {
            throw ClientError.refused(parts.joined(separator: " "))
        }
        return Status(protocolVersion: proto, sleepDisabled: parts[2] == "1",
                      onAC: parts[3] == "1", daemonVersion: parts[4])
    }

    /// Installed, reachable, accepts us, and speaks our protocol.
    static func isUsable() -> Bool {
        guard isInstalled, let s = try? status() else { return false }
        return s.protocolVersion == KeepAwakeConfig.protocolVersion
    }

    static func enable() throws { _ = try send("ENABLE") }
    static func disable() throws { _ = try send("DISABLE") }
}

/// Installs / uninstalls the daemon as a LaunchDaemon with a single administrator
/// prompt (same flow as DisplayKeep 1.0.8). The daemon runs from a root-owned copy
/// of this app bundle so root never executes a file the user can modify.
@MainActor
enum KeepAwakeServiceInstaller {
    @discardableResult
    static func installInteractive(reinstall: Bool) -> Bool {
        let explain = NSAlert()
        explain.alertStyle = .informational
        explain.messageText = reinstall ? "需要重新授权「合盖保持唤醒」" : "需要授权「合盖保持唤醒」"
        explain.informativeText = """
OpenDisplay 会把自身安装为后台服务，仅用于在接电源时允许合盖不睡眠（退出 OpenDisplay 或改用电池时自动恢复正常睡眠）。
接下来请输入一次管理员密码。
"""
        explain.addButton(withTitle: "继续")
        explain.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard explain.runModal() == .alertFirstButtonReturn else { return false }

        guard let requirement = ownRequirementString() else {
            alert("无法读取 OpenDisplay 的代码签名", "请重新安装 OpenDisplay 后再试。")
            return false
        }

        do {
            try runAsAdmin(installScript(requirement: requirement))
        } catch {
            Log.info("keep-awake: install failed: \(error.localizedDescription)")
            alert("安装后台服务失败", error.localizedDescription)
            return false
        }

        for _ in 0..<30 {
            if KeepAwakeDaemonClient.isUsable() { return true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        alert("后台服务未响应", "已安装，但暂时连不上后台服务。请稍后再试，或重启 Mac 后再试。")
        return false
    }

    @discardableResult
    static func uninstallInteractive() -> Bool {
        let confirm = NSAlert()
        confirm.alertStyle = .informational
        confirm.messageText = "卸载「合盖保持唤醒」后台服务？"
        confirm.informativeText = "卸载后会恢复正常睡眠设置，需要输入一次管理员密码。"
        confirm.addButton(withTitle: "卸载")
        confirm.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard confirm.runModal() == .alertFirstButtonReturn else { return false }

        try? KeepAwakeDaemonClient.disable()
        do {
            try runAsAdmin(uninstallScript())
            return true
        } catch {
            alert("卸载后台服务失败", error.localizedDescription)
            return false
        }
    }

    // MARK: - Scripts (install infrastructure only; the feature itself uses IOKit)

    private static func q(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static var plistXML: String {
        """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
<key>Label</key><string>\(KeepAwakeConfig.label)</string>
<key>ProgramArguments</key><array><string>\(KeepAwakeConfig.rootExecutablePath)</string><string>\(KeepAwakeConfig.daemonFlag)</string></array>
<key>AssociatedBundleIdentifiers</key><array><string>\(KeepAwakeConfig.bundleID)</string></array>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><true/>
<key>ProcessType</key><string>Background</string>
</dict>
</plist>
"""
    }

    /// Stopping the daemon sends SIGTERM, on which it restores normal sleep.
    private static var removeLines: [String] {
        ["/bin/launchctl bootout system/\(KeepAwakeConfig.label) 2>/dev/null || true"]
    }

    static func installScript(requirement: String) -> String {
        let src = Bundle.main.bundleURL.path
        let dir = KeepAwakeConfig.rootDirectory
        let dst = KeepAwakeConfig.rootAppPath
        let tmp = dst + ".new"
        let plist = KeepAwakeConfig.launchDaemonPath
        return (["set -e"] + removeLines + [
            "mkdir -p \(q(dir))",
            "chown root:wheel \(q(dir))",
            "chmod 755 \(q(dir))",
            "rm -rf \(q(tmp))",
            "/usr/bin/ditto \(q(src)) \(q(tmp))",
            "chown -R root:wheel \(q(tmp))",
            "chmod -R go-w \(q(tmp))",
            // Refuse a copy that is not the same signed app that asked for it.
            "/usr/bin/codesign --verify --deep --strict -R=\(q(requirement)) \(q(tmp))",
            "rm -rf \(q(dst))",
            "mv \(q(tmp)) \(q(dst))",
            "printf '%s' \(q(plistXML)) > \(q(plist))",
            "chown root:wheel \(q(plist))",
            "chmod 644 \(q(plist))",
            "/bin/launchctl bootstrap system \(q(plist))",
            "/bin/launchctl enable system/\(KeepAwakeConfig.label)",
        ]).joined(separator: "\n")
    }

    static func uninstallScript() -> String {
        (removeLines + [
            "rm -f \(q(KeepAwakeConfig.launchDaemonPath))",
            "rm -rf \(q(KeepAwakeConfig.rootDirectory))",
            "rm -f \(q(KeepAwakeConfig.socketPath))",
        ]).joined(separator: "\n")
    }

    private static func runAsAdmin(_ script: String) throws {
        let escaped = script
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"\(escaped)\" with administrator privileges"
        var error: NSDictionary?
        guard let apple = NSAppleScript(source: source) else {
            throw NSError(domain: "OpenDisplayKeepAwake", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "无法创建授权脚本。"])
        }
        apple.executeAndReturnError(&error)
        if let error {
            let msg = error[NSAppleScript.errorMessage] as? String ?? "管理员授权失败或已取消。"
            throw NSError(domain: "OpenDisplayKeepAwake", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private static func ownRequirementString() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var req: SecRequirement?
        var text: CFString?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyDesignatedRequirement(staticCode, [], &req) == errSecSuccess, let req,
              SecRequirementCopyString(req, [], &text) == errSecSuccess, let text
        else { return nil }
        return text as String
    }

    private static func alert(_ title: String, _ message: String) {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = title
        a.informativeText = message
        a.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
}
