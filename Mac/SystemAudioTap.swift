// SystemAudioTap — captures all Mac system audio (including system UI sound
// effects played by systemsoundserverd, such as emptying Trash) via macOS 14.2+
// CoreAudio Process Tap (AudioHardwareCreateProcessTap + CATapDescription).
//
// Using CATapDescription.muteBehavior = .mutedWhenTapped mutes the tapped audio
// on the Mac's local speakers at the CoreAudio HAL level without setting
// kAudioDevicePropertyMute = 1 on the hardware output device. Keeping hardware
// unmuted ensures systemsoundserverd does not suppress system alert/UI sounds,
// while local speakers remain silent during forwarding.

import AVFoundation
import CoreAudio
import Foundation

@available(macOS 14.2, *)
final class SystemAudioTap {
    static let shared = SystemAudioTap()

    private let listenersLock = NSLock()
    private var listeners: [String: (Data) -> Void] = [:]

    private let lifecycleQueue = DispatchQueue(label: "com.opensidecar.system-audio-tap.lifecycle")
    private let ioQueue = DispatchQueue(label: "com.opensidecar.system-audio-tap.io", qos: .userInteractive)

    // Owned exclusively by lifecycleQueue
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var isRunning = false

    // Owned by ioQueue while running (reset on lifecycleQueue when stopped)
    private var loggedFirstAudio = false

    private init() {}

    func setSession(_ sessionID: String, active: Bool, onPayload: ((Data) -> Void)?) {
        listenersLock.lock()
        if active, let onPayload {
            listeners[sessionID] = onPayload
        } else {
            listeners.removeValue(forKey: sessionID)
        }
        listenersLock.unlock()

        lifecycleQueue.async { [weak self] in
            self?.reconcileRunningState()
        }
    }

    /// Synchronously stop and destroy the process tap and aggregate device when
    /// the app terminates so the Mac's local audio output is never left muted.
    func stopForQuit() {
        listenersLock.lock()
        listeners.removeAll()
        listenersLock.unlock()

        lifecycleQueue.sync {
            stopTapOnLifecycleQueue(reason: "app terminating")
        }
    }

    private func hasListeners() -> Bool {
        listenersLock.lock()
        defer { listenersLock.unlock() }
        return !listeners.isEmpty
    }

    private func snapshotListeners() -> [(Data) -> Void] {
        listenersLock.lock()
        defer { listenersLock.unlock() }
        return Array(listeners.values)
    }

    private func reconcileRunningState() {
        let shouldRun = hasListeners()
        if shouldRun && !isRunning {
            startTapOnLifecycleQueue()
        } else if !shouldRun && isRunning {
            stopTapOnLifecycleQueue(reason: "no active audio forwarding sessions")
        }
    }

    private func startTapOnLifecycleQueue() {
        guard !isRunning else { return }

        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tapDesc.name = "OpenDisplay System Audio Tap"
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .mutedWhenTapped

        var newTapID: AudioObjectID = kAudioObjectUnknown
        var status = AudioHardwareCreateProcessTap(tapDesc, &newTapID)
        guard status == noErr, newTapID != kAudioObjectUnknown else {
            Log.info("system audio tap: AudioHardwareCreateProcessTap failed (status=\(status))")
            return
        }

        // Read tap UID
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uidRef: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let uidStatus = AudioObjectGetPropertyData(newTapID, &uidAddr, 0, nil, &uidSize, &uidRef)
        let tapUID: String
        if uidStatus == noErr, let cf = uidRef?.takeRetainedValue() {
            tapUID = cf as String
        } else {
            tapUID = tapDesc.uuid.uuidString
        }

        // Read tap format (ASBD)
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var tapASBD = AudioStreamBasicDescription()
        var fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = AudioObjectGetPropertyData(newTapID, &fmtAddr, 0, nil, &fmtSize, &tapASBD)
        guard status == noErr, tapASBD.mSampleRate > 0, tapASBD.mChannelsPerFrame > 0 else {
            Log.info("system audio tap: failed to read tap format (status=\(status))")
            _ = AudioHardwareDestroyProcessTap(newTapID)
            return
        }

        // Create private aggregate device attached to the tap
        let aggUID = "com.opensidecar.system-audio.\(UUID().uuidString)"
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "OpenDisplay System Audio",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true
                ]
            ]
        ]

        var newAggID: AudioObjectID = kAudioObjectUnknown
        status = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &newAggID)
        guard status == noErr, newAggID != kAudioObjectUnknown else {
            Log.info("system audio tap: AudioHardwareCreateAggregateDevice failed (status=\(status))")
            _ = AudioHardwareDestroyProcessTap(newTapID)
            return
        }

        // Prepare optional AVAudioConverter when the tap isn't already 48 kHz Float32
        let targetRate = Double(AudioFrame.defaultSampleRate)
        let targetChannels = AVAudioChannelCount(AudioFrame.defaultChannels)
        let isFloat32 = (tapASBD.mFormatFlags & kAudioFormatFlagIsFloat) != 0 && tapASBD.mBitsPerChannel == 32
        let isFastPath = isFloat32 && abs(tapASBD.mSampleRate - targetRate) < 1.0

        var srcFormatCopy = tapASBD
        let srcAVFormat = AVAudioFormat(streamDescription: &srcFormatCopy)
        let dstAVFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: targetRate,
            channels: targetChannels,
            interleaved: true
        )
        let converter: AVAudioConverter?
        if !isFastPath, let src = srcAVFormat, let dst = dstAVFormat {
            converter = AVAudioConverter(from: src, to: dst)
        } else {
            converter = nil
        }

        loggedFirstAudio = false

        var newProcID: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&newProcID, newAggID, ioQueue) {
            [weak self] _, inInputData, _, _, _ in
            guard let self else { return }
            let callbacks = self.snapshotListeners()
            guard !callbacks.isEmpty else { return }
            self.handleInputBufferList(
                inInputData,
                asbd: tapASBD,
                isFastPath: isFastPath,
                srcFormat: srcAVFormat,
                dstFormat: dstAVFormat,
                converter: converter,
                callbacks: callbacks
            )
        }
        guard status == noErr, let procID = newProcID else {
            Log.info("system audio tap: AudioDeviceCreateIOProcIDWithBlock failed (status=\(status))")
            _ = AudioHardwareDestroyAggregateDevice(newAggID)
            _ = AudioHardwareDestroyProcessTap(newTapID)
            return
        }

        status = AudioDeviceStart(newAggID, procID)
        guard status == noErr else {
            Log.info("system audio tap: AudioDeviceStart failed (status=\(status))")
            _ = AudioDeviceDestroyIOProcID(newAggID, procID)
            _ = AudioHardwareDestroyAggregateDevice(newAggID)
            _ = AudioHardwareDestroyProcessTap(newTapID)
            return
        }

        self.tapID = newTapID
        self.aggregateDeviceID = newAggID
        self.ioProcID = procID
        self.isRunning = true

        Log.info(
            "system audio tap: started (tapID=\(newTapID), aggID=\(newAggID), "
            + "rate=\(Int(tapASBD.mSampleRate.rounded()))Hz, ch=\(tapASBD.mChannelsPerFrame), "
            + "bits=\(tapASBD.mBitsPerChannel), fastPath=\(isFastPath), mute=mutedWhenTapped)"
        )
    }

    private func stopTapOnLifecycleQueue(reason: String) {
        guard isRunning || aggregateDeviceID != kAudioObjectUnknown || tapID != kAudioObjectUnknown else {
            return
        }
        let aggID = aggregateDeviceID
        let procID = ioProcID
        let tID = tapID

        isRunning = false
        ioProcID = nil
        aggregateDeviceID = kAudioObjectUnknown
        tapID = kAudioObjectUnknown

        if aggID != kAudioObjectUnknown, let procID {
            _ = AudioDeviceStop(aggID, procID)
            _ = AudioDeviceDestroyIOProcID(aggID, procID)
        }
        if aggID != kAudioObjectUnknown {
            _ = AudioHardwareDestroyAggregateDevice(aggID)
        }
        if tID != kAudioObjectUnknown {
            _ = AudioHardwareDestroyProcessTap(tID)
        }
        Log.info("system audio tap: stopped (reason=\(reason))")
    }

    private func handleInputBufferList(
        _ inputData: UnsafePointer<AudioBufferList>,
        asbd: AudioStreamBasicDescription,
        isFastPath: Bool,
        srcFormat: AVAudioFormat?,
        dstFormat: AVAudioFormat?,
        converter: AVAudioConverter?,
        callbacks: [(Data) -> Void]
    ) {
        let outChannels = Int(AudioFrame.defaultChannels)
        let outRate = AudioFrame.defaultSampleRate

        if isFastPath {
            let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
            guard !abl.isEmpty else { return }

            let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
            let srcChannels = max(1, Int(asbd.mChannelsPerFrame))

            @inline(__always)
            func floatToInt16LE(_ v: Float) -> Int16 {
                let clamped = max(-1.0, min(1.0, v))
                return Int16(clamping: Int32((clamped * 32767.0).rounded())).littleEndian
            }

            var interleaved: [Int16]
            let frameCount: Int
            var peak: Float = 0

            if isNonInterleaved {
                guard let leftRaw = abl[0].mData else { return }
                let leftCount = Int(abl[0].mDataByteSize) / MemoryLayout<Float>.size
                let rightBuf = abl.count > 1 ? abl[1] : abl[0]
                guard let rightRaw = rightBuf.mData else { return }
                let rightCount = Int(rightBuf.mDataByteSize) / MemoryLayout<Float>.size
                frameCount = min(leftCount, rightCount)
                guard frameCount > 0 else { return }
                interleaved = [Int16](repeating: 0, count: frameCount * outChannels)
                let left = leftRaw.assumingMemoryBound(to: Float.self)
                let right = rightRaw.assumingMemoryBound(to: Float.self)
                for i in 0..<frameCount {
                    let l = left[i]
                    let r = right[i]
                    if !loggedFirstAudio {
                        let a = max(abs(l), abs(r))
                        if a > peak { peak = a }
                    }
                    interleaved[i * 2] = floatToInt16LE(l)
                    interleaved[i * 2 + 1] = floatToInt16LE(r)
                }
            } else {
                guard let dataRaw = abl[0].mData else { return }
                let totalFloats = Int(abl[0].mDataByteSize) / MemoryLayout<Float>.size
                frameCount = totalFloats / srcChannels
                guard frameCount > 0 else { return }
                interleaved = [Int16](repeating: 0, count: frameCount * outChannels)
                let src = dataRaw.assumingMemoryBound(to: Float.self)
                let rightIdx = srcChannels > 1 ? 1 : 0
                for i in 0..<frameCount {
                    let base = i * srcChannels
                    let l = src[base]
                    let r = src[base + rightIdx]
                    if !loggedFirstAudio {
                        let a = max(abs(l), abs(r))
                        if a > peak { peak = a }
                    }
                    interleaved[i * 2] = floatToInt16LE(l)
                    interleaved[i * 2 + 1] = floatToInt16LE(r)
                }
            }

            if !loggedFirstAudio && peak > 0.0005 {
                loggedFirstAudio = true
                Log.info(String(format: "system audio tap: first non-zero audio captured (peak=%.4f)", peak))
            }

            emitPackets(from: interleaved, frameCount: frameCount, sampleRate: outRate, channels: outChannels, callbacks: callbacks)
            return
        }

        // Fallback path using AVAudioConverter for non-48kHz or non-Float32 formats
        guard let srcFormat, let dstFormat, let converter else { return }
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        guard let firstBuf = abl.first, firstBuf.mData != nil, asbd.mBytesPerFrame > 0 else { return }
        let srcFrames = AVAudioFrameCount(firstBuf.mDataByteSize / asbd.mBytesPerFrame)
        guard srcFrames > 0,
              let srcBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: srcFrames)
        else { return }
        srcBuffer.frameLength = srcFrames

        let dstList = UnsafeMutableAudioBufferListPointer(srcBuffer.mutableAudioBufferList)
        for idx in 0..<min(abl.count, dstList.count) {
            guard let srcPtr = abl[idx].mData, let dstPtr = dstList[idx].mData else { continue }
            let byteCount = min(Int(abl[idx].mDataByteSize), Int(dstList[idx].mDataByteSize))
            memcpy(dstPtr, srcPtr, byteCount)
            dstList[idx].mDataByteSize = UInt32(byteCount)
        }

        let ratio = dstFormat.sampleRate / srcFormat.sampleRate
        let outCap = AVAudioFrameCount(ceil(Double(srcFrames) * ratio)) + 32
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: outCap) else { return }

        var supplied = false
        var convError: NSError?
        let convStatus = converter.convert(to: outBuffer, error: &convError) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return srcBuffer
        }
        guard convStatus != .error, outBuffer.frameLength > 0,
              let int16Data = outBuffer.int16ChannelData
        else { return }

        let outFrames = Int(outBuffer.frameLength)
        let totalSamples = outFrames * outChannels
        let rawPtr = int16Data[0]
        var interleaved = [Int16](repeating: 0, count: totalSamples)
        var maxSample: Int32 = 0
        for i in 0..<totalSamples {
            let s = rawPtr[i]
            if !loggedFirstAudio {
                let a = abs(Int32(s))
                if a > maxSample { maxSample = a }
            }
            interleaved[i] = s.littleEndian
        }
        if !loggedFirstAudio && maxSample > 16 {
            loggedFirstAudio = true
            Log.info(String(format: "system audio tap: first non-zero audio captured (peak=%.4f)", Double(maxSample) / 32767.0))
        }

        emitPackets(from: interleaved, frameCount: outFrames, sampleRate: outRate, channels: outChannels, callbacks: callbacks)
    }

    private func emitPackets(
        from interleaved: [Int16],
        frameCount: Int,
        sampleRate: UInt32,
        channels: Int,
        callbacks: [(Data) -> Void]
    ) {
        // Chunk into <= 960 frames (~20 ms at 48 kHz) per packet for low latency.
        let maxChunkFrames = 960
        var offset = 0
        while offset < frameCount {
            let chunkFrames = min(maxChunkFrames, frameCount - offset)
            let startSample = offset * channels
            let sampleCount = chunkFrames * channels
            let pcmData = interleaved.withUnsafeBufferPointer { buf -> Data in
                let ptr = UnsafeRawBufferPointer(
                    start: buf.baseAddress! + startSample,
                    count: sampleCount * MemoryLayout<Int16>.size
                )
                return Data(ptr)
            }
            let payload = AudioFrame(
                sampleRate: sampleRate,
                channels: UInt8(channels),
                pcm16Data: pcmData
            ).encode()
            for cb in callbacks {
                cb(payload)
            }
            offset += chunkFrames
        }
    }
}

