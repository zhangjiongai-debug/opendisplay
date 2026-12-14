// HEVC422 — receive support for HEVC Main 4:2:2 10-bit (Main42210).
//
// The Mac's Max preset sends 4:2:2 10-bit only to a receiver whose hello
// lists chroma422: true on its HEVC capability; every other receiver keeps
// 4:2:0 8-bit. A receiver offers it only when the hardware decoder accepts a
// real 4:2:2 10-bit stream description, and withdraws it (re-sending hello)
// when decoding or displaying one fails.

import CoreMedia
import CoreVideo
import VideoToolbox

enum HEVC422 {
    /// VPS, SPS and PPS of a 256x256 Main42210 stream from the Mac's
    /// hardware encoder (general_profile_idc 4, chroma_format_idc 2,
    /// 10-bit). Used only to ask the decoder whether it takes the format.
    static let probeParameterSets: [[UInt8]] = [
        [0x40, 0x01, 0x0c, 0x01, 0xff, 0xff, 0x04, 0x08, 0x00, 0x00, 0x03, 0x00, 0xbd, 0x08, 0x00, 0x00, 0x03, 0x00, 0x00, 0x3c, 0x15, 0xc0, 0x90],
        [0x42, 0x01, 0x01, 0x04, 0x08, 0x00, 0x00, 0x03, 0x00, 0xbd, 0x08, 0x00, 0x00, 0x03, 0x00, 0x00, 0x3c, 0xb0, 0x08, 0x08, 0x04, 0x04, 0xd8, 0x81, 0x5e, 0xe4, 0x59, 0x51],
        [0x44, 0x01, 0xc0, 0x2c, 0xbc, 0x14, 0xc9],
    ]

    /// The decoder's native output for 4:2:2 10-bit: two planes, 16-bit
    /// samples (10 significant bits in the high bits), CbCr at half width,
    /// full height.
    static let pixelFormat = kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange

    static func formatDescription(_ sets: [[UInt8]]) -> CMFormatDescription? {
        var description: CMFormatDescription?
        let status: OSStatus = sets[0].withUnsafeBufferPointer { vps in
            sets[1].withUnsafeBufferPointer { sps in
                sets[2].withUnsafeBufferPointer { pps in
                    let pointers = [vps.baseAddress!, sps.baseAddress!, pps.baseAddress!]
                    let sizes = [vps.count, sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: nil, parameterSetCount: 3,
                        parameterSetPointers: pointers, parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4, extensions: nil,
                        formatDescriptionOut: &description)
                }
            }
        }
        return status == noErr ? description : nil
    }

    /// Whether this device decodes Main42210 in hardware. Needs iOS 17 for
    /// the "hardware only" decoder specification; older systems say no.
    static func hardwareDecodes422() -> Bool {
        guard VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC),
              let description = formatDescription(probeParameterSets),
              isChroma422(description) else { return false }
        guard #available(iOS 17.0, macOS 10.9, *) else { return false }
        let specification: [CFString: Any] = [
            kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true,
        ]
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormat,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: description,
            decoderSpecification: specification as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
            decompressionSessionOut: &session)
        if let session { VTDecompressionSessionInvalidate(session) }
        return status == noErr && session != nil
    }

    /// Whether an HEVC stream description is 4:2:2 (hvcC chroma_format_idc).
    static func isChroma422(_ description: CMFormatDescription) -> Bool {
        guard CMFormatDescriptionGetMediaSubType(description) == kCMVideoCodecType_HEVC,
              let atoms = CMFormatDescriptionGetExtension(
                description,
                extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
                as? [String: Any],
              let hvcC = atoms["hvcC"] as? Data, hvcC.count > 17
        else { return false }
        return hvcC[hvcC.startIndex + 16] & 0x03 == 2
    }
}
