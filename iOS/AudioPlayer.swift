// AudioPlayer — low-latency AVAudioEngine playback for PCM16LE AudioFrames
// received from the Mac sender.

import AVFoundation
import Foundation

final class AudioPlayer {
    private let queue = DispatchQueue(label: "com.opensidecar.audioplayer", qos: .userInteractive)
    private var engine = AVAudioEngine()
    private var playerNode = AVAudioPlayerNode()
    private var activeFormat: AVAudioFormat?
    private var engineStarted = false
    private var sessionConfigured = false
    private var scheduledBuffers = 0
    private var droppedBuffers = 0
    private let maxQueuedBuffers = 6
    private var observers: [NSObjectProtocol] = []

    init() {
        registerNotifications()
    }

    deinit {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
        engine.stop()
    }

    func enqueue(_ frame: AudioFrame) {
        queue.async { [weak self] in
            self?.enqueueOnQueue(frame)
        }
    }

    func reset() {
        queue.async { [weak self] in
            self?.resetOnQueue()
        }
    }

    private func enqueueOnQueue(_ frame: AudioFrame) {
        let frameCount = frame.frameCount
        guard frameCount > 0 else { return }

        if scheduledBuffers >= maxQueuedBuffers {
            droppedBuffers += 1
            if droppedBuffers == 1 || droppedBuffers % 50 == 0 {
                Log.info("audio player: dropped \(droppedBuffers) excess buffer(s) (queued=\(scheduledBuffers))")
            }
            return
        }

        guard ensureEngineRunning(sampleRate: Double(frame.sampleRate),
                                  channels: AVAudioChannelCount(frame.channels)),
              let format = activeFormat,
              let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format,
                                               frameCapacity: AVAudioFrameCount(frameCount))
        else { return }

        pcmBuffer.frameLength = AVAudioFrameCount(frameCount)
        guard let channelData = pcmBuffer.floatChannelData else { return }

        let chCount = Int(frame.channels)
        let scale: Float = 1.0 / 32768.0
        frame.pcm16Data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            guard samples.count >= frameCount * chCount else { return }
            if chCount == 2 {
                let left = channelData[0]
                let right = channelData[1]
                for i in 0..<frameCount {
                    left[i] = Float(Int16(littleEndian: samples[i * 2])) * scale
                    right[i] = Float(Int16(littleEndian: samples[i * 2 + 1])) * scale
                }
            } else {
                let mono = channelData[0]
                for i in 0..<frameCount {
                    mono[i] = Float(Int16(littleEndian: samples[i])) * scale
                }
            }
        }

        scheduledBuffers += 1
        playerNode.scheduleBuffer(pcmBuffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.queue.async {
                guard let self else { return }
                if self.scheduledBuffers > 0 { self.scheduledBuffers -= 1 }
            }
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }
    }

    private func ensureEngineRunning(sampleRate: Double, channels: AVAudioChannelCount) -> Bool {
        if !sessionConfigured {
            configureAudioSession(sampleRate: sampleRate)
        }

        let formatChanged = activeFormat == nil
            || activeFormat?.sampleRate != sampleRate
            || activeFormat?.channelCount != channels

        if formatChanged || !engineStarted {
            rebuildEngine(sampleRate: sampleRate, channels: channels)
        }

        if !engine.isRunning {
            do {
                try engine.start()
                engineStarted = true
            } catch {
                Log.info("audio player: engine start failed: \(error.localizedDescription)")
                engineStarted = false
                return false
            }
        }
        return true
    }

    private func configureAudioSession(sampleRate: Double) {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [])
            try? session.setPreferredSampleRate(sampleRate)
            try? session.setPreferredIOBufferDuration(0.01)
            try session.setActive(true)
            sessionConfigured = true
            Log.info("audio player: AVAudioSession active (sr=\(Int(session.sampleRate)) io=\(String(format: "%.1f", session.ioBufferDuration * 1000))ms)")
        } catch {
            Log.info("audio player: AVAudioSession setup failed: \(error.localizedDescription)")
        }
    }

    private func rebuildEngine(sampleRate: Double, channels: AVAudioChannelCount) {
        playerNode.stop()
        engine.stop()
        engine.reset()
        scheduledBuffers = 0

        let newEngine = AVAudioEngine()
        let newPlayer = AVAudioPlayerNode()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels) else {
            Log.info("audio player: invalid format sr=\(sampleRate) ch=\(channels)")
            return
        }
        newEngine.attach(newPlayer)
        newEngine.connect(newPlayer, to: newEngine.mainMixerNode, format: format)
        newEngine.prepare()

        engine = newEngine
        playerNode = newPlayer
        activeFormat = format
        engineStarted = false
    }

    private func resetOnQueue() {
        playerNode.stop()
        playerNode.reset()
        scheduledBuffers = 0
        droppedBuffers = 0
        if engine.isRunning {
            engine.pause()
        }
        engineStarted = false
    }

    private func registerNotifications() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] note in
            guard let self,
                  let info = note.userInfo,
                  let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeRaw)
            else { return }
            self.queue.async {
                switch type {
                case .began:
                    Log.info("audio player: session interruption began")
                    self.resetOnQueue()
                case .ended:
                    Log.info("audio player: session interruption ended")
                    self.sessionConfigured = false
                    self.engineStarted = false
                @unknown default:
                    break
                }
            }
        })

        observers.append(nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] note in
            guard let self,
                  let info = note.userInfo,
                  let reasonRaw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw)
            else { return }
            if reason == .oldDeviceUnavailable || reason == .newDeviceAvailable {
                self.queue.async {
                    Log.info("audio player: audio route changed (\(reason.rawValue)), resetting engine")
                    self.resetOnQueue()
                }
            }
        })

        observers.append(nc.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.queue.async {
                guard let self else { return }
                Log.info("audio player: engine configuration changed")
                self.resetOnQueue()
            }
        })
    }
}
