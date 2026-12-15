import Foundation

/// Fork (feature/clamshell-keep-awake): "stay connected while on AC power".
///
/// On AC power a session that ends without the user asking — the iPad locked
/// or slept, the receiver app went away, the USB link or WiFi dropped, capture
/// could not be restarted, the start failed — stays armed for reconnect,
/// whichever transport it was on. The controller retries over USB or WiFi,
/// whichever is available first, on discovery events and on a backoff timer
/// (3 s doubling to 30 s, never giving up while on AC). A Disconnect from the
/// menu, a stop from the system capture UI, or quitting the app disarms it.
/// On battery the upstream rules (plus the WiFi resume fix) apply unchanged.
///
/// The decisions live here, free of UI and networking, so they are unit-tested.
enum StayConnectedPolicy {
    enum EndReason: Equatable, CustomStringConvertible {
        case userDisconnect          // Disconnect in the menu
        case captureStoppedByUser    // "Stop" in the system capture UI
        case linkGone                // grace expired, refused, withdrawn, capture recovery gave up
        case receiverClosed          // receiver app said it is quitting
        case startFailed             // pipeline failed to start

        var description: String {
            switch self {
            case .userDisconnect: return "user disconnect"
            case .captureStoppedByUser: return "capture stopped by the user"
            case .linkGone: return "link gone"
            case .receiverClosed: return "receiver closed"
            case .startFailed: return "start failed"
            }
        }
    }

    enum Path: Equatable { case usb, wifi }

    static let firstRetryDelay: TimeInterval = 3
    static let maxRetryDelay: TimeInterval = 30
    /// A replacement session that has not heard a hello after this long while
    /// the other transport is available is abandoned for the other transport.
    static let inFlightPatience: TimeInterval = 10
    /// After a USB link died with the cable still attached, the cable is not
    /// re-tried (no automatic upgrade back to USB) for this long, doubling.
    static let usbHoldInitial: TimeInterval = 60
    static let usbHoldMax: TimeInterval = 600
    /// Waking a sleeping display to restart capture is only done this soon
    /// after the receiver (re)connected — the receiver coming back is the
    /// user wanting the display.
    static let displayWakeWindow: TimeInterval = 120
    static let displayWakeInterval: TimeInterval = 10

    static func shouldArm(reason: EndReason, onAC: Bool, autoConnectEnabled: Bool,
                          accessoryDevice: Bool, wiredMacReceiver: Bool) -> Bool {
        guard onAC, autoConnectEnabled else { return false }
        // Pulling a Mac receiver's direct cable is how people disconnect it.
        guard !wiredMacReceiver else { return false }
        switch reason {
        case .userDisconnect, .captureStoppedByUser:
            return false
        case .linkGone, .startFailed:
            return true
        case .receiverClosed:
            // Dialing an Android accessory-mode device reopens its app.
            return !accessoryDevice
        }
    }

    /// Delay before the next timer-driven attempt after attempts so far:
    /// 0 (immediately), then 3, 6, 12, 24, 30, 30, ...
    static func retryDelay(afterAttempts attempts: Int) -> TimeInterval {
        guard attempts > 0 else { return 0 }
        let delay = firstRetryDelay * pow(2, Double(min(attempts - 1, 10)))
        return min(delay, maxRetryDelay)
    }

    /// Which transport to dial next. The cable wins, but after a USB attempt
    /// that did not come up the next attempt alternates to WiFi.
    static func pathToTry(usbAvailable: Bool, usbHeld: Bool, wifiAvailable: Bool,
                          lastTried: Path?) -> Path? {
        let usb = usbAvailable && !usbHeld
        switch (usb, wifiAvailable) {
        case (true, true): return lastTried == .usb ? .wifi : .usb
        case (true, false): return .usb
        case (false, true): return .wifi
        default: return nil
        }
    }

    /// What to do when the receiver announces it is going to sleep (device
    /// lock). The replacement session normally redials the same target and
    /// waits patiently for the device to wake. A USB target whose cable is
    /// no longer attached (the session had failed over to WiFi) would wait
    /// forever for a USB device that is not there while the iPad comes back
    /// over WiFi, so then no wake-waiting session is created at all: the
    /// device is armed for reconnect over whichever transport shows up first
    /// and its WiFi service is remembered for the WiFi resume rule.
    enum SleepPlan: Equatable {
        case awaitWakeOnSameTarget
        case waitForAnyTransport
    }

    static func sleepPlan(targetIsUSB: Bool, hasUDID: Bool, cableAttached: Bool) -> SleepPlan {
        guard targetIsUSB, hasUDID, !cableAttached else { return .awaitWakeOnSameTarget }
        return .waitForAnyTransport
    }

    /// The service id (as in ConnectionTarget.sessionID) a lock-ended
    /// session should resume on when its WiFi service reappears.
    static func wifiResumeID(serviceName: String?) -> String? {
        guard let serviceName, !serviceName.isEmpty else { return nil }
        return "wifi:" + serviceName
    }

    static func shouldAbandonInFlight(connected: Bool, inFlightFor: TimeInterval,
                                      otherPathAvailable: Bool) -> Bool {
        !connected && otherPathAvailable && inFlightFor >= inFlightPatience
    }

    static func nextUSBHold(previous: TimeInterval?) -> TimeInterval {
        guard let previous else { return usbHoldInitial }
        return min(previous * 2, usbHoldMax)
    }

    /// A live USB session lost its link while the cable is still attached
    /// (usbmuxd sees no detach, so the upstream failover never runs).
    static func shouldFallBackToWiFi(onAC: Bool, onUSB: Bool, wifiAvailable: Bool) -> Bool {
        onAC && onUSB && wifiAvailable
    }

    static func shouldWakeDisplay(allowed: Bool, connectionReady: Bool,
                                  secondsSinceHello: TimeInterval?, screenLocked: Bool,
                                  displayAsleep: Bool, secondsSinceLastWake: TimeInterval) -> Bool {
        guard allowed, connectionReady, displayAsleep, !screenLocked,
              let sinceHello = secondsSinceHello else { return false }
        return sinceHello <= displayWakeWindow && secondsSinceLastWake >= displayWakeInterval
    }
}
