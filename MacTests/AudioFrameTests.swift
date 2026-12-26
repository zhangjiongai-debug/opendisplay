import XCTest

final class AudioFrameTests: XCTestCase {
    func testEncodeDecodeRoundTrip() {
        var samples: [Int16] = [0, 1234, -1234, 32767, -32768, 42]
        let pcm = Data(bytes: &samples, count: samples.count * MemoryLayout<Int16>.size)
        let frame = AudioFrame(sampleRate: 48_000, channels: 2, pcm16Data: pcm)

        let encoded = frame.encode()
        XCTAssertTrue(AudioFrame.isAudioPayload(encoded))
        XCTAssertFalse(LosslessTiles.isTilePayload(encoded))
        XCTAssertNotEqual(encoded.first, UInt8(ascii: "{"))

        let decoded = AudioFrame.decode(encoded)
        XCTAssertEqual(decoded, frame)
        XCTAssertEqual(decoded?.frameCount, 3)
    }

    func testRejectsMalformedPayloads() {
        XCTAssertNil(AudioFrame.decode(Data()))
        XCTAssertNil(AudioFrame.decode(Data(#"{"type":"ping"}"#.utf8)))
        var badHeader = Data(AudioFrame.magic)
        badHeader.append(contentsOf: [1, 1, 2, 0, 0, 0, 0xBB, 0x80, 0x01]) // 1 byte (unaligned)
        XCTAssertNil(AudioFrame.decode(badHeader))
    }

    func testPhoneInfoAudioCapabilityBackwardCompatible() throws {
        let legacyJSON = Data(#"{"pixelsWide":2000,"pixelsHigh":1500,"scale":2}"#.utf8)
        let legacy = try JSONDecoder().decode(PhoneInfo.self, from: legacyJSON)
        XCTAssertFalse(legacy.supportsAudio)

        let audioJSON = Data(#"{"pixelsWide":2000,"pixelsHigh":1500,"scale":2,"audio":true}"#.utf8)
        let audioPeer = try JSONDecoder().decode(PhoneInfo.self, from: audioJSON)
        XCTAssertTrue(audioPeer.supportsAudio)
    }
}
