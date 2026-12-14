import XCTest

final class LosslessTilesTests: XCTestCase {
    func testGridCoversTheFrameWithEdgeTiles() {
        let grid = LosslessTiles.grid(width: 2732, height: 2048)
        XCTAssertEqual(grid.count, 11 * 8)
        XCTAssertEqual(grid.last, LosslessTiles.Tile(x: 2560, y: 1792, width: 172, height: 256))
        XCTAssertEqual(grid.reduce(0) { $0 + $1.width * $1.height }, 2732 * 2048)
        XCTAssertEqual(Set(grid.map(\.key)).count, grid.count)
    }

    private func image(width: Int, height: Int, noise: Bool) -> (bytes: [UInt8], bytesPerRow: Int) {
        let bytesPerRow = width * 4 + 64   // padded rows, like CVPixelBuffers
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        var seed: UInt32 = 12345
        for y in 0..<height {
            for x in 0..<width {
                let i = y * bytesPerRow + x * 4
                if noise {
                    for c in 0..<4 { seed = seed &* 1664525 &+ 1013904223; bytes[i + c] = UInt8(seed >> 24) }
                } else {
                    // Desktop-like: flat areas and hard edges.
                    let ink: UInt8 = (x / 8 + y / 8) % 2 == 0 ? 255 : UInt8(x % 7 * 30)
                    bytes[i] = ink; bytes[i + 1] = ink; bytes[i + 2] = 255; bytes[i + 3] = 255
                }
            }
        }
        return (bytes, bytesPerRow)
    }

    func testTilesRoundTripLosslesslyCompressedOrRaw() throws {
        for noise in [false, true] {
            let (bytes, bytesPerRow) = image(width: 300, height: 260, noise: noise)
            let tile = LosslessTiles.Tile(x: 256, y: 0, width: 44, height: 256)
            let payload = bytes.withUnsafeBytes {
                LosslessTiles.payload(tile, frameWidth: 300, frameHeight: 260,
                                      base: $0.baseAddress!, bytesPerRow: bytesPerRow)
            }
            XCTAssertTrue(LosslessTiles.isTilePayload(payload))
            XCTAssertNotEqual(payload.first, UInt8(ascii: "{"))   // never taken for JSON
            XCTAssertEqual(payload[5], noise ? LosslessTiles.codecRaw : LosslessTiles.codecLZ4)
            let decoded = try XCTUnwrap(LosslessTiles.decode(payload))
            XCTAssertEqual(decoded.tile, tile)
            XCTAssertEqual(decoded.frameWidth, 300)
            var expected: [UInt8] = []
            for row in 0..<256 {
                let start = row * bytesPerRow + 256 * 4
                expected += bytes[start..<(start + 44 * 4)]
            }
            XCTAssertEqual([UInt8](decoded.bgra), expected)
            XCTAssertNotNil(LosslessTiles.image(decoded))
        }
        XCTAssertNil(LosslessTiles.decode(Data(LosslessTiles.magic + [UInt8](repeating: 9, count: 30))))
    }

    func testDiffersSeesOnlyChangesInsideTheTile() {
        var (a, bytesPerRow) = image(width: 512, height: 256, noise: false)
        let b = a
        let left = LosslessTiles.Tile(x: 0, y: 0, width: 256, height: 256)
        let right = LosslessTiles.Tile(x: 256, y: 0, width: 256, height: 256)
        a[100 * bytesPerRow + 300 * 4] ^= 1
        a[10 * bytesPerRow + 512 * 4 + 3] ^= 1   // row padding: not pixels
        a.withUnsafeBytes { pa in
            b.withUnsafeBytes { pb in
                XCTAssertFalse(LosslessTiles.differs(left, pa.baseAddress!, bytesPerRowA: bytesPerRow,
                                                     pb.baseAddress!, bytesPerRowB: bytesPerRow))
                XCTAssertTrue(LosslessTiles.differs(right, pa.baseAddress!, bytesPerRowA: bytesPerRow,
                                                    pb.baseAddress!, bytesPerRowB: bytesPerRow))
            }
        }
    }
}
