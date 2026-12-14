// LosslessTiles — the "4:4:4 (实验)" quality's static-screen refinement.
//
// VideoToolbox has no HEVC 4:4:4 encoder (and no 4:4:4 decoder on Apple
// platforms), so full-chroma text cannot come from the video stream. Instead
// the video stays on the hardware Max path for motion, and once the screen
// has been still for a moment the sender sends the captured BGRA pixels of
// each tile, LZ4-compressed and lossless; the receiver lays them over the
// video until that tile changes again (a tileClear) — so still text is exact
// 4:4:4 RGB and anything moving is ordinary video.
//
// Sent only to a receiver whose HEVC capability carries losslessTiles: true.
// The payload rides the video channel as a length-prefixed frame that starts
// with "OD4T" (never "{", so it is not mistaken for JSON):
//   "OD4T" | version 1 | codec (0 raw, 1 LZ4) | frameW frameH x y w h (UInt16 BE)
//   | raw byte count (UInt32 BE) | tile bytes (BGRA rows, w*4 each, packed)

import Compression
import CoreGraphics
import Foundation

enum LosslessTiles {
    static let magic: [UInt8] = [0x4F, 0x44, 0x34, 0x54]
    static let tileSize = 256
    static let headerSize = 22
    static let codecRaw: UInt8 = 0
    static let codecLZ4: UInt8 = 1

    struct Tile: Equatable, Hashable {
        let x: Int, y: Int, width: Int, height: Int
        /// Stable id within a frame size: what tileClear names.
        var key: Int { (x << 16) | y }
    }

    static func grid(width: Int, height: Int, tile: Int = tileSize) -> [Tile] {
        guard width > 0, height > 0 else { return [] }
        var tiles: [Tile] = []
        for y in stride(from: 0, to: height, by: tile) {
            for x in stride(from: 0, to: width, by: tile) {
                tiles.append(Tile(x: x, y: y, width: min(tile, width - x),
                                  height: min(tile, height - y)))
            }
        }
        return tiles
    }

    /// Whether the tile's pixels differ between two BGRA images of the
    /// same size.
    static func differs(_ tile: Tile,
                        _ a: UnsafeRawPointer, bytesPerRowA: Int,
                        _ b: UnsafeRawPointer, bytesPerRowB: Int) -> Bool {
        let rowBytes = tile.width * 4
        for row in tile.y..<(tile.y + tile.height) {
            if memcmp(a + row * bytesPerRowA + tile.x * 4,
                      b + row * bytesPerRowB + tile.x * 4, rowBytes) != 0 {
                return true
            }
        }
        return false
    }

    /// One tile of a BGRA image as a wire payload.
    static func payload(_ tile: Tile, frameWidth: Int, frameHeight: Int,
                        base: UnsafeRawPointer, bytesPerRow: Int) -> Data {
        let rowBytes = tile.width * 4
        let rawCount = rowBytes * tile.height
        var raw = [UInt8](repeating: 0, count: rawCount)
        raw.withUnsafeMutableBytes { dst in
            for row in 0..<tile.height {
                memcpy(dst.baseAddress! + row * rowBytes,
                       base + (tile.y + row) * bytesPerRow + tile.x * 4, rowBytes)
            }
        }
        var compressed = [UInt8](repeating: 0, count: rawCount + 4096)
        let compressedCount = compression_encode_buffer(
            &compressed, compressed.count, raw, rawCount, nil, COMPRESSION_LZ4)
        let lz4 = compressedCount > 0 && compressedCount < rawCount
        var data = Data(capacity: headerSize + (lz4 ? compressedCount : rawCount))
        data.append(contentsOf: magic)
        data.append(1)
        data.append(lz4 ? codecLZ4 : codecRaw)
        for value in [frameWidth, frameHeight, tile.x, tile.y, tile.width, tile.height] {
            data.append(UInt8((value >> 8) & 0xFF))
            data.append(UInt8(value & 0xFF))
        }
        for shift in [24, 16, 8, 0] { data.append(UInt8((rawCount >> shift) & 0xFF)) }
        if lz4 {
            data.append(contentsOf: compressed[0..<compressedCount])
        } else {
            data.append(contentsOf: raw)
        }
        return data
    }

    static func isTilePayload(_ data: Data) -> Bool {
        data.count >= headerSize && data.prefix(4).elementsEqual(magic)
    }

    struct Decoded {
        let frameWidth: Int, frameHeight: Int
        let tile: Tile
        let bgra: Data
    }

    static func decode(_ data: Data) -> Decoded? {
        guard isTilePayload(data) else { return nil }
        let bytes = [UInt8](data)
        guard bytes[4] == 1 else { return nil }
        func u16(_ i: Int) -> Int { Int(bytes[i]) << 8 | Int(bytes[i + 1]) }
        let frameWidth = u16(6), frameHeight = u16(8)
        let tile = Tile(x: u16(10), y: u16(12), width: u16(14), height: u16(16))
        let rawCount = Int(bytes[18]) << 24 | Int(bytes[19]) << 16 | Int(bytes[20]) << 8 | Int(bytes[21])
        guard tile.width > 0, tile.height > 0, rawCount == tile.width * tile.height * 4,
              tile.x + tile.width <= frameWidth, tile.y + tile.height <= frameHeight
        else { return nil }
        let body = bytes[headerSize...]
        switch bytes[5] {
        case codecRaw:
            guard body.count == rawCount else { return nil }
            return Decoded(frameWidth: frameWidth, frameHeight: frameHeight, tile: tile,
                           bgra: Data(body))
        case codecLZ4:
            var raw = [UInt8](repeating: 0, count: rawCount)
            let source = Array(body)
            let count = compression_decode_buffer(&raw, rawCount, source, source.count,
                                                  nil, COMPRESSION_LZ4)
            guard count == rawCount else { return nil }
            return Decoded(frameWidth: frameWidth, frameHeight: frameHeight, tile: tile,
                           bgra: Data(raw))
        default:
            return nil
        }
    }

    /// The decoded tile as an sRGB image (the sender captures in sRGB).
    static func image(_ decoded: Decoded) -> CGImage? {
        guard let provider = CGDataProvider(data: decoded.bgra as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: decoded.tile.width, height: decoded.tile.height,
                       bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: decoded.tile.width * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue
                                                | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false,
                       intent: .defaultIntent)
    }
}
