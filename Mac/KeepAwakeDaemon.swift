import Foundation
import Darwin
import IOKit
import IOKit.ps
import Security
import os

/// "<exe> --keep-awake-daemon": run by launchd as root from the root-owned copy
/// of this bundle. Owns SleepDisabled and only enables it on AC power for an
/// authenticated client (same code signature, console user) that keeps sending
/// heartbeats. Restores normal sleep on start, on battery, on watchdog timeout,
/// on DISABLE and on SIGTERM (launchctl bootout).
enum KeepAwakeDaemon {
    private static let log = Logger(subsystem: KeepAwakeConfig.bundleID, category: "keep-awake-daemon")
    private static var enabled = false
    private static var lastHeartbeat = Date()
    private static var listenFD: Int32 = -1
    private static var acceptSource: DispatchSourceRead?
    private static var watchdog: DispatchSourceTimer?
    private static var powerLoopSource: CFRunLoopSource?
    private static var clientRequirement: SecRequirement?
    private static var signalSources: [DispatchSourceSignal] = []

    static func run() -> Never {
        guard getuid() == 0 else {
            FileHandle.standardError.write(Data("\(KeepAwakeConfig.daemonFlag) must run as root (launchd).\n".utf8))
            exit(1)
        }
        guard SystemSleepSetting.symbolsAvailable else {
            log.error("IOPM symbols unavailable")
            exit(1)
        }

        // Boot / restart safety: never leave SleepDisabled stuck on.
        restore(reason: "daemon start")

        clientRequirement = loadOwnRequirement()
        installSignalHandlers()
        startPowerMonitor()
        startWatchdog()
        startListening()
        log.info("daemon ready, protocol \(KeepAwakeConfig.protocolVersion)")
        CFRunLoopRun()
        restore(reason: "run loop exit")
        exit(0)
    }

    // MARK: - State

    private static func setEnabled(_ want: Bool) -> Bool {
        let result = SystemSleepSetting.setSleepDisabled(want)
        let actual = SystemSleepSetting.isSleepDisabled() ?? !want
        enabled = actual
        if result != kIOReturnSuccess || actual != want {
            log.error("set SleepDisabled=\(want) failed ret=\(result) actual=\(actual)")
            return false
        }
        log.info("SleepDisabled=\(want)")
        return true
    }

    private static func restore(reason: String) {
        _ = SystemSleepSetting.setSleepDisabled(false)
        enabled = SystemSleepSetting.isSleepDisabled() ?? false
        log.info("restore sleep (\(reason, privacy: .public)) now=\(enabled)")
    }

    // MARK: - Power / watchdog

    private static func startPowerMonitor() {
        let callback: IOPowerSourceCallbackType = { _ in
            KeepAwakeDaemon.checkPower()
        }
        if let src = IOPSNotificationCreateRunLoopSource(callback, nil)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
            powerLoopSource = src
        } else {
            log.error("power-source notification unavailable; relying on timer")
        }
    }

    private static func checkPower() {
        if enabled && !ACPower.isOnAC() {
            restore(reason: "on battery")
        }
    }

    private static func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler {
            checkPower()
            if enabled && Date().timeIntervalSince(lastHeartbeat) > KeepAwakeConfig.watchdogSeconds {
                restore(reason: "watchdog: no heartbeat")
            }
        }
        timer.resume()
        watchdog = timer
    }

    private static func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler {
                restore(reason: "signal \(sig)")
                unlink(KeepAwakeConfig.socketPath)
                exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
    }

    // MARK: - Socket

    private static func startListening() {
        unlink(KeepAwakeConfig.socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { log.error("socket failed"); exit(1) }
        var addr = KeepAwakeSocket.makeAddress(KeepAwakeConfig.socketPath)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard ok, listen(fd, 8) == 0 else { log.error("bind/listen failed errno=\(errno)"); exit(1) }
        // Anyone may connect; every request is authenticated per connection below.
        chmod(KeepAwakeConfig.socketPath, 0o666)
        listenFD = fd

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        src.setEventHandler {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            handle(client)
            close(client)
        }
        src.resume()
        acceptSource = src
    }

    private static func handle(_ fd: Int32) {
        KeepAwakeSocket.setTimeouts(fd, seconds: 2)
        if let denial = authenticate(fd) {
            log.error("rejected client: \(denial, privacy: .public)")
            KeepAwakeSocket.writeLine(fd, "ERR auth \(denial)")
            return
        }
        guard let line = KeepAwakeSocket.readLine(fd)?
            .trimmingCharacters(in: .whitespacesAndNewlines).uppercased(), !line.isEmpty
        else { return }

        lastHeartbeat = Date()
        let ac = ACPower.isOnAC()
        switch line {
        case "HELLO", "STATUS", "PING":
            KeepAwakeSocket.writeLine(fd, "OK \(KeepAwakeConfig.protocolVersion) \(enabled ? 1 : 0) \(ac ? 1 : 0) \(KeepAwakeConfig.appVersion)")
        case "ENABLE":
            if !ac {
                if enabled { restore(reason: "enable refused on battery") }
                KeepAwakeSocket.writeLine(fd, "ERR battery")
            } else {
                KeepAwakeSocket.writeLine(fd, setEnabled(true) ? "OK" : "ERR set")
            }
        case "DISABLE":
            restore(reason: "client disable")
            KeepAwakeSocket.writeLine(fd, enabled ? "ERR set" : "OK")
        default:
            KeepAwakeSocket.writeLine(fd, "ERR unknown")
        }
    }

    // MARK: - Client authentication

    /// Returns nil when the peer is allowed, otherwise a short reason.
    private static func authenticate(_ fd: Int32) -> String? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else { return "peereid" }

        // Only the user logged in at the console (or root) may control the setting.
        var st = stat()
        let consoleUID: uid_t? = stat("/dev/console", &st) == 0 ? st.st_uid : nil
        guard uid == 0 || (consoleUID != nil && uid == consoleUID!) else { return "uid \(uid)" }

        // The peer process must satisfy this daemon's own designated requirement
        // (same bundle id + same signing certificate).
        var token = audit_token_t()
        var len = socklen_t(MemoryLayout<audit_token_t>.size)
        let SOL_LOCAL_: Int32 = 0
        let LOCAL_PEERTOKEN_: Int32 = 0x006
        guard getsockopt(fd, SOL_LOCAL_, LOCAL_PEERTOKEN_, &token, &len) == 0 else { return "token" }

        let tokenData = withUnsafeBytes(of: &token) { Data($0) }
        let attrs = [kSecGuestAttributeAudit: tokenData] as CFDictionary
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess, let code else {
            return "code"
        }
        guard let req = clientRequirement else { return "no requirement" }
        let status = SecCodeCheckValidity(code, [], req)
        return status == errSecSuccess ? nil : "signature \(status)"
    }

    private static func loadOwnRequirement() -> SecRequirement? {
        var selfCode: SecCode?
        var staticCode: SecStaticCode?
        var req: SecRequirement?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode,
              SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyDesignatedRequirement(staticCode, [], &req) == errSecSuccess
        else {
            log.error("cannot read own designated requirement; all clients will be rejected")
            return nil
        }
        return req
    }
}
