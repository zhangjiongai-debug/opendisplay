import AppKit
import Combine
import Foundation
import IOKit.ps

/// 「合盖保持唤醒」: while OpenDisplay is running, the preference is on and the
/// Mac is on AC power, the root daemon sets SleepDisabled so closing the lid
/// does not sleep the Mac (the iPad over WiFi keeps its display, and a dropped
/// WiFi session can reconnect). It is deliberately not tied to a session being
/// connected: if it were, a WiFi drop with the lid closed would let the Mac fall
/// asleep and the session could never come back.
///
/// Normal sleep is restored when the app quits, the preference is turned off,
/// the Mac switches to battery (the daemon enforces this on its own as well),
/// or the app stops sending heartbeats (crash / force quit, 45 s watchdog).
@MainActor
final class ClamshellKeepAwake: ObservableObject {
    static let shared = ClamshellKeepAwake()
    static let defaultsKey = "clamshellKeepAwakeEnabled"

    @Published private(set) var isDesired: Bool
    @Published private(set) var serviceUsable = false
    @Published private(set) var serviceInstalled = false
    @Published private(set) var isEffective = false
    @Published private(set) var onAC = true

    private var powerSourceLoop: CFRunLoopSource?
    private var heartbeatTimer: Timer?
    private var started = false

    private init() {
        UserDefaults.standard.register(defaults: [Self.defaultsKey: true])
        isDesired = UserDefaults.standard.bool(forKey: Self.defaultsKey)
    }

    /// Called once at launch. Prompts for authorization when the feature is on
    /// and the background service is missing, outdated or not accepting us.
    func start() {
        guard !started else { return }
        started = true
        startPowerSourceMonitor()
        reconcile(installIfNeeded: false)
        Log.info("keep-awake: start desired=\(isDesired) usable=\(serviceUsable) ac=\(onAC)")
        guard isDesired, !serviceUsable else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            let me = ClamshellKeepAwake.shared
            guard me.isDesired, !KeepAwakeDaemonClient.isUsable() else { return }
            me.requestAuthorization()
        }
    }

    func setDesired(_ want: Bool) {
        guard want != isDesired else { return }
        isDesired = want
        UserDefaults.standard.set(want, forKey: Self.defaultsKey)
        Log.info("keep-awake: preference -> \(want)")
        // Out of the SwiftUI binding: reconcile may show modal alerts.
        DispatchQueue.main.async {
            ClamshellKeepAwake.shared.reconcile(installIfNeeded: want)
        }
    }

    func requestAuthorization() {
        _ = KeepAwakeServiceInstaller.installInteractive(reinstall: KeepAwakeDaemonClient.isInstalled)
        reconcile(installIfNeeded: false)
    }

    func uninstallService() {
        stopHeartbeat()
        if KeepAwakeServiceInstaller.uninstallInteractive() {
            isDesired = false
            UserDefaults.standard.set(false, forKey: Self.defaultsKey)
        }
        reconcile(installIfNeeded: false)
    }

    /// App is quitting: give the setting back right away.
    func stopForQuit() {
        stopHeartbeat()
        if KeepAwakeDaemonClient.isInstalled { try? KeepAwakeDaemonClient.disable() }
        isEffective = false
        Log.info("keep-awake: restored normal sleep on quit")
    }

    var statusText: String {
        if !isDesired { return "已关闭：合盖时 Mac 按系统设置正常睡眠。" }
        if !serviceUsable {
            return serviceInstalled ? "后台服务需要重新授权。" : "尚未授权后台服务（需要一次管理员密码）。"
        }
        if !onAC { return "已暂停：正在使用电池，接上电源后自动恢复。" }
        return isEffective
            ? "生效中：接电源时合盖不睡眠；退出 OpenDisplay 或拔掉电源即恢复正常睡眠。"
            : "未生效：暂时连不上后台服务。"
    }

    func reconcile(installIfNeeded: Bool) {
        onAC = ACPower.isOnAC()
        serviceInstalled = KeepAwakeDaemonClient.isInstalled
        let want = isDesired && onAC
        guard want else {
            stopHeartbeat()
            if serviceInstalled { try? KeepAwakeDaemonClient.disable() }
            isEffective = false
            serviceUsable = KeepAwakeDaemonClient.isUsable()
            return
        }
        if !KeepAwakeDaemonClient.isUsable() {
            guard installIfNeeded,
                  KeepAwakeServiceInstaller.installInteractive(reinstall: serviceInstalled)
            else {
                serviceUsable = false
                stopHeartbeat()
                isEffective = false
                return
            }
            serviceInstalled = KeepAwakeDaemonClient.isInstalled
        }
        serviceUsable = true
        applyEnable()
        startHeartbeat()
    }

    private func applyEnable() {
        do {
            try KeepAwakeDaemonClient.enable()
            if !isEffective { Log.info("keep-awake: SleepDisabled on (AC)") }
            isEffective = true
        } catch {
            isEffective = false
            Log.info("keep-awake: enable failed: \(error)")
        }
    }

    private func startPowerSourceMonitor() {
        let callback: IOPowerSourceCallbackType = { _ in
            DispatchQueue.main.async {
                ClamshellKeepAwake.shared.reconcile(installIfNeeded: false)
            }
        }
        guard let src = IOPSNotificationCreateRunLoopSource(callback, nil)?.takeRetainedValue() else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        powerSourceLoop = src
    }

    private func startHeartbeat() {
        guard heartbeatTimer == nil else { return }
        let timer = Timer(timeInterval: 15, repeats: true) { _ in
            DispatchQueue.main.async { ClamshellKeepAwake.shared.heartbeat() }
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeatTimer = timer
    }

    private func stopHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
    }

    /// Keeps the daemon watchdog fed and re-asserts the setting if the daemon
    /// restored it (e.g. it restarted) while we still want it.
    private func heartbeat() {
        guard isDesired, ACPower.isOnAC() else {
            reconcile(installIfNeeded: false)
            return
        }
        do {
            let s = try KeepAwakeDaemonClient.status()
            if !s.sleepDisabled { try KeepAwakeDaemonClient.enable() }
            isEffective = true
            serviceUsable = true
        } catch {
            isEffective = false
            serviceUsable = KeepAwakeDaemonClient.isUsable()
            Log.info("keep-awake: heartbeat failed: \(error)")
        }
    }
}
