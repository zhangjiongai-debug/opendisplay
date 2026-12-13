import XCTest

final class StayConnectedPolicyTests: XCTestCase {
    typealias P = StayConnectedPolicy

    func testArmsOnlyOnACAndNotForUserIntent() {
        for reason in [P.EndReason.linkGone, .startFailed, .receiverClosed] {
            XCTAssertTrue(P.shouldArm(reason: reason, onAC: true, autoConnectEnabled: true,
                                      accessoryDevice: false, wiredMacReceiver: false), "\(reason)")
            XCTAssertFalse(P.shouldArm(reason: reason, onAC: false, autoConnectEnabled: true,
                                       accessoryDevice: false, wiredMacReceiver: false), "battery \(reason)")
        }
        XCTAssertFalse(P.shouldArm(reason: .userDisconnect, onAC: true, autoConnectEnabled: true,
                                   accessoryDevice: false, wiredMacReceiver: false))
        XCTAssertFalse(P.shouldArm(reason: .captureStoppedByUser, onAC: true, autoConnectEnabled: true,
                                   accessoryDevice: false, wiredMacReceiver: false))
    }

    func testAutostartOffAndExceptions() {
        XCTAssertFalse(P.shouldArm(reason: .linkGone, onAC: true, autoConnectEnabled: false,
                                   accessoryDevice: false, wiredMacReceiver: false))
        XCTAssertFalse(P.shouldArm(reason: .linkGone, onAC: true, autoConnectEnabled: true,
                                   accessoryDevice: false, wiredMacReceiver: true))
        XCTAssertFalse(P.shouldArm(reason: .receiverClosed, onAC: true, autoConnectEnabled: true,
                                   accessoryDevice: true, wiredMacReceiver: false))
        XCTAssertTrue(P.shouldArm(reason: .linkGone, onAC: true, autoConnectEnabled: true,
                                  accessoryDevice: true, wiredMacReceiver: false))
    }

    func testBackoffIsImmediateThenDoublesAndCapsAt30() {
        XCTAssertEqual((0...7).map { P.retryDelay(afterAttempts: $0) },
                       [0, 3, 6, 12, 24, 30, 30, 30])
        XCTAssertEqual(P.retryDelay(afterAttempts: 10_000), 30)
    }

    func testPathPrefersCableThenAlternates() {
        XCTAssertEqual(P.pathToTry(usbAvailable: true, usbHeld: false, wifiAvailable: true, lastTried: nil), .usb)
        XCTAssertEqual(P.pathToTry(usbAvailable: true, usbHeld: false, wifiAvailable: true, lastTried: .usb), .wifi)
        XCTAssertEqual(P.pathToTry(usbAvailable: true, usbHeld: false, wifiAvailable: true, lastTried: .wifi), .usb)
        XCTAssertEqual(P.pathToTry(usbAvailable: true, usbHeld: true, wifiAvailable: true, lastTried: nil), .wifi)
        XCTAssertEqual(P.pathToTry(usbAvailable: true, usbHeld: false, wifiAvailable: false, lastTried: .usb), .usb)
        XCTAssertEqual(P.pathToTry(usbAvailable: false, usbHeld: false, wifiAvailable: true, lastTried: .wifi), .wifi)
        XCTAssertNil(P.pathToTry(usbAvailable: false, usbHeld: false, wifiAvailable: false, lastTried: nil))
        XCTAssertNil(P.pathToTry(usbAvailable: true, usbHeld: true, wifiAvailable: false, lastTried: nil))
    }

    func testInFlightAbandonment() {
        XCTAssertFalse(P.shouldAbandonInFlight(connected: false, inFlightFor: 5, otherPathAvailable: true))
        XCTAssertTrue(P.shouldAbandonInFlight(connected: false, inFlightFor: 10, otherPathAvailable: true))
        XCTAssertFalse(P.shouldAbandonInFlight(connected: false, inFlightFor: 100, otherPathAvailable: false))
        XCTAssertFalse(P.shouldAbandonInFlight(connected: true, inFlightFor: 100, otherPathAvailable: true))
    }

    func testUSBHoldDoublesToTenMinutes() {
        var hold: TimeInterval? = nil
        var seen: [TimeInterval] = []
        for _ in 0..<6 { hold = P.nextUSBHold(previous: hold); seen.append(hold!) }
        XCTAssertEqual(seen, [60, 120, 240, 480, 600, 600])
    }

    func testWiFiFallbackOnlyOnACFromUSBWithServiceVisible() {
        XCTAssertTrue(P.shouldFallBackToWiFi(onAC: true, onUSB: true, wifiAvailable: true))
        XCTAssertFalse(P.shouldFallBackToWiFi(onAC: false, onUSB: true, wifiAvailable: true))
        XCTAssertFalse(P.shouldFallBackToWiFi(onAC: true, onUSB: false, wifiAvailable: true))
        XCTAssertFalse(P.shouldFallBackToWiFi(onAC: true, onUSB: true, wifiAvailable: false))
    }

    func testDisplayWakeOnlyRightAfterReconnectAndNeverWhenLocked() {
        func wake(allowed: Bool = true, ready: Bool = true, sinceHello: TimeInterval? = 5,
                  locked: Bool = false, asleep: Bool = true, sinceWake: TimeInterval = 60) -> Bool {
            P.shouldWakeDisplay(allowed: allowed, connectionReady: ready, secondsSinceHello: sinceHello,
                                screenLocked: locked, displayAsleep: asleep, secondsSinceLastWake: sinceWake)
        }
        XCTAssertTrue(wake())
        XCTAssertFalse(wake(allowed: false))
        XCTAssertFalse(wake(ready: false))
        XCTAssertFalse(wake(sinceHello: nil))
        XCTAssertFalse(wake(sinceHello: 121))
        XCTAssertFalse(wake(locked: true))
        XCTAssertFalse(wake(asleep: false))
        XCTAssertFalse(wake(sinceWake: 3))
    }
}
