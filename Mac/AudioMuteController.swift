// AudioMuteController — automatically mutes the Mac's default output device
// while system audio is being forwarded to an iPad, and restores the original
// mute state whenever forwarding stops, disconnects, or the app quits.

import CoreAudio
import Foundation

final class AudioMuteController {
    static let shared = AudioMuteController()

    private struct SavedMuteState {
        let deviceID: AudioDeviceID
        let deviceName: String
        let originalMutes: [(element: AudioObjectPropertyElement, muted: UInt32)]
    }

    private let lock = NSLock()
    private var activeSessions = Set<String>()
    private var savedState: SavedMuteState?

    private init() {}

    func setActive(_ active: Bool, for sessionID: String) {
        lock.lock()
        defer { lock.unlock() }

        let wasEmpty = activeSessions.isEmpty
        if active {
            activeSessions.insert(sessionID)
        } else {
            activeSessions.remove(sessionID)
        }
        let isEmpty = activeSessions.isEmpty

        if wasEmpty && !isEmpty {
            muteDefaultOutputLocked()
        } else if !wasEmpty && isEmpty {
            restoreLocked(reason: "no active audio forwarding sessions")
        }
    }

    /// Synchronously restore the saved mute state on app termination.
    func restoreForQuit() {
        lock.lock()
        defer { lock.unlock() }
        activeSessions.removeAll()
        restoreLocked(reason: "app terminating")
    }

    private func muteDefaultOutputLocked() {
        guard savedState == nil else { return }
        guard let deviceID = Self.defaultOutputDeviceID() else {
            Log.info("audio auto-mute: no default output device found")
            return
        }
        let name = Self.deviceName(deviceID) ?? "device#\(deviceID)"
        let elements = Self.settableMuteElements(for: deviceID)
        guard !elements.isEmpty else {
            Log.info("audio auto-mute: \(name) does not expose a settable mute property")
            return
        }

        var originals: [(AudioObjectPropertyElement, UInt32)] = []
        var alreadyAllMuted = true
        for elem in elements {
            let current = Self.getMute(deviceID: deviceID, element: elem) ?? 0
            originals.append((elem, current))
            if current == 0 { alreadyAllMuted = false }
        }

        if alreadyAllMuted {
            // User already had speakers muted; record nothing so we never
            // unexpectedly unmute them later.
            Log.info("audio auto-mute: \(name) already muted by user; leaving as-is")
            return
        }

        var appliedAny = false
        for elem in elements {
            if Self.setMute(deviceID: deviceID, element: elem, muted: 1) {
                appliedAny = true
            }
        }
        if appliedAny {
            savedState = SavedMuteState(deviceID: deviceID, deviceName: name, originalMutes: originals)
            Log.info("audio auto-mute: muted \(name) (elements=\(elements))")
        } else {
            Log.info("audio auto-mute: failed to mute \(name)")
        }
    }

    private func restoreLocked(reason: String) {
        guard let state = savedState else { return }
        savedState = nil
        var restoredAny = false
        for entry in state.originalMutes {
            if Self.setMute(deviceID: state.deviceID, element: entry.element, muted: entry.muted) {
                restoredAny = true
            }
        }
        Log.info("audio auto-mute: restored \(state.deviceName) (ok=\(restoredAny), reason=\(reason))")
    }

    private static func defaultOutputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    private static func deviceName(_ deviceID: AudioDeviceID) -> String? {
        var nameRef: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &nameRef)
        guard status == noErr, let cf = nameRef?.takeUnretainedValue() else { return nil }
        return cf as String
    }

    private static func settableMuteElements(for deviceID: AudioDeviceID) -> [AudioObjectPropertyElement] {
        if isMuteSettable(deviceID: deviceID, element: kAudioObjectPropertyElementMain) {
            return [kAudioObjectPropertyElementMain]
        }
        var channels: [AudioObjectPropertyElement] = []
        for ch: AudioObjectPropertyElement in [1, 2] {
            if isMuteSettable(deviceID: deviceID, element: ch) {
                channels.append(ch)
            }
        }
        return channels
    }

    private static func isMuteSettable(deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: element
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return false }
        var settable: DarwinBoolean = false
        let status = AudioObjectIsPropertySettable(deviceID, &addr, &settable)
        return status == noErr && settable.boolValue
    }

    private static func getMute(deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: element
        )
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &muted)
        return status == noErr ? muted : nil
    }

    private static func setMute(deviceID: AudioDeviceID, element: AudioObjectPropertyElement, muted: UInt32) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: element
        )
        var value = muted
        let size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &value) == noErr
    }
}
