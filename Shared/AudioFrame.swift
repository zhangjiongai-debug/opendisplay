// AudioFrame — low-latency PCM audio packets from Mac to audio-capable receivers.
//
// Sent only to a receiver whose hello carries "audio": true.
// Rides the framed TCP channel as a length-prefixed payload starting with
// "ODAU" (never "{", never "OD4T", never Annex-B 00 00 00 01):
//   "ODAU" (4) | version=1 (1) | format=1 (PCM16LE interleaved) (1)
//   | channels (1) | reserved=0 (1) | sampleRate UInt32 BE (4)
//   | interleaved Int16 LE PCM bytes

import Foundation

struct AudioFrame: Equatable {
    static let magic: [UInt8] = [0x4F, 0x44, 0x41, 0x55] // "ODAU"
    static let version: UInt8 = 1
    static let formatPCM16LE: UInt8 = 1
    static let headerSize = 12
    static let defaultSampleRate: UInt32 = 48_000
    static let defaultChannels: UInt8 = 2

    let sampleRate: UInt32
    let channels: UInt8
    let pcm16Data: Data

    var frameCount: Int {
        let bytesPerFrame = Int(channels) * 2
        guard bytesPerFrame > 0 else { return 0 }
        return pcm16Data.count / bytesPerFrame
    }

    static func isAudioPayload(_ data: Data) -> Bool {
        data.count >= headerSize
            && data[data.startIndex] == magic[0]
            && data[data.startIndex + 1] == magic[1]
            && data[data.startIndex + 2] == magic[2]
            && data[data.startIndex + 3] == magic[3]
    }

    func encode() -> Data {
        var data = Data(capacity: Self.headerSize + pcm16Data.count)
        data.append(contentsOf: Self.magic)
        data.append(Self.version)
        data.append(Self.formatPCM16LE)
        data.append(channels)
        data.append(0)
        data.append(UInt8((sampleRate >> 24) & 0xFF))
        data.append(UInt8((sampleRate >> 16) & 0xFF))
        data.append(UInt8((sampleRate >> 8) & 0xFF))
        data.append(UInt8(sampleRate & 0xFF))
        data.append(pcm16Data)
        return data
    }

    static func decode(_ data: Data) -> AudioFrame? {
        guard isAudioPayload(data) else { return nil }
        let s = data.startIndex
        guard data[s + 4] == version,
              data[s + 5] == formatPCM16LE else { return nil }
        let channels = data[s + 6]
        guard channels == 1 || channels == 2 else { return nil }
        let sampleRate = (UInt32(data[s + 8]) << 24)
            | (UInt32(data[s + 9]) << 16)
            | (UInt32(data[s + 10]) << 8)
            | UInt32(data[s + 11])
        guard sampleRate >= 8_000, sampleRate <= 192_000 else { return nil }
        let pcmStart = s + headerSize
        let pcmByteCount = data.count - headerSize
        let bytesPerFrame = Int(channels) * 2
        guard pcmByteCount > 0, pcmByteCount % bytesPerFrame == 0 else { return nil }
        return AudioFrame(sampleRate: sampleRate, channels: channels,
                          pcm16Data: Data(data[pcmStart..<data.endIndex]))
    }
}
