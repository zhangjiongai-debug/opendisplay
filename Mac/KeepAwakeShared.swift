import Foundation
import Darwin
import IOKit
import IOKit.ps

// Clamshell keep-awake (fork feature, ported from DisplayKeep 1.0.8).
//
// The same executable runs in two roles:
//   * the normal menu-bar app (client), and
//   * "<exe> --keep-awake-daemon", started by launchd as root from a root-owned
//     copy of this bundle in /Library/Application Support/<bundle id>/.
// The daemon owns the system "SleepDisabled" power setting through IOKit
// (no pmset, no separate helper tool) and only enables it on AC power for an
// authenticated client of the same code signature that keeps sending heartbeats.

/// Constants shared by the app and the daemon. Everything is derived from the
/// bundle identifier, so the fork (com.peetzweg.opensidecar.mac.fork) never
/// collides with DisplayKeep or with another OpenDisplay build.
enum KeepAwakeConfig {
    static let bundleID = Bundle.main.bundleIdentifier ?? "com.peetzweg.opensidecar.mac.fork"
    static let label = bundleID + ".daemon"
    /// Bump when the socket protocol changes; the app asks for a reinstall on mismatch.
    static let protocolVersion = 1
    static let socketPath = "/var/run/\(bundleID).daemon.sock"
    static let launchDaemonPath = "/Library/LaunchDaemons/\(label).plist"
    static let rootDirectory = "/Library/Application Support/\(bundleID)"
    static let rootAppPath = rootDirectory + "/OpenDisplay.app"
    static var executableName: String {
        Bundle.main.executableURL?.lastPathComponent ?? "OpenDisplay"
    }
    static var rootExecutablePath: String { rootAppPath + "/Contents/MacOS/" + executableName }
    static let daemonFlag = "--keep-awake-daemon"
    /// The daemon restores normal sleep if the app stops sending heartbeats
    /// (crash, force quit) for this long.
    static let watchdogSeconds: TimeInterval = 45

    static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }
}

/// Unix-socket helpers (no external processes).
enum KeepAwakeSocket {
    static func makeAddress(_ path: String) -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for i in 0..<min(bytes.count, maxLen) {
                raw[i] = UInt8(bitPattern: bytes[i])
            }
        }
        return addr
    }

    static func setTimeouts(_ fd: Int32, seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    static func writeLine(_ fd: Int32, _ text: String) {
        let data = Array((text + "\n").utf8)
        _ = data.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }
    }

    /// Reads one newline-terminated line (max 512 bytes).
    static func readLine(_ fd: Int32) -> String? {
        var collected: [UInt8] = []
        var byte: UInt8 = 0
        while collected.count < 512 {
            let n = read(fd, &byte, 1)
            if n <= 0 { break }
            if byte == 0x0A { return String(decoding: collected, as: UTF8.self) }
            collected.append(byte)
        }
        return collected.isEmpty ? nil : String(decoding: collected, as: UTF8.self)
    }
}

/// Native access to the system "SleepDisabled" power setting (what
/// "pmset disablesleep" toggles) through IOKit's IOPMSetSystemPowerSetting /
/// IOPMCopySystemPowerSettings. They are exported by IOKit but not in the public
/// headers, so they are resolved with dlsym.
enum SystemSleepSetting {
    static let key = "SleepDisabled"

    private typealias SetFn = @convention(c) (CFString, CFTypeRef) -> IOReturn
    private typealias CopyFn = @convention(c) () -> Unmanaged<CFDictionary>?

    private static let handle: UnsafeMutableRawPointer? =
        dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)

    private static let setFn: SetFn? = {
        guard let sym = dlsym(handle, "IOPMSetSystemPowerSetting") else { return nil }
        return unsafeBitCast(sym, to: SetFn.self)
    }()

    private static let copyFn: CopyFn? = {
        guard let sym = dlsym(handle, "IOPMCopySystemPowerSettings") else { return nil }
        return unsafeBitCast(sym, to: CopyFn.self)
    }()

    static var symbolsAvailable: Bool { setFn != nil && copyFn != nil }

    /// Current value; a missing key means sleep is allowed.
    static func isSleepDisabled() -> Bool? {
        guard let copyFn else { return nil }
        guard let dict = copyFn()?.takeRetainedValue() as NSDictionary? else { return false }
        if let value = dict[key] as? Bool { return value }
        if let value = dict[key] as? NSNumber { return value.boolValue }
        return false
    }

    /// Requires root. Returns the IOReturn code (kIOReturnSuccess == 0).
    @discardableResult
    static func setSleepDisabled(_ disabled: Bool) -> IOReturn {
        guard let setFn else { return kIOReturnUnsupported }
        let value: CFBoolean = disabled ? kCFBooleanTrue : kCFBooleanFalse
        return setFn(key as CFString, value)
    }
}

enum ACPower {
    static func isOnAC() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        else { return false }
        return type == kIOPMACPowerKey
    }
}
