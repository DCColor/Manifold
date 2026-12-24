//
//  FullRangeFileTests.swift
//  FileChromaTests
//
//  Full-range H.264 and HEVC files (docs/BUGS.md, *Full-range H.264 and HEVC files open with wrong levels*). VideoToolbox
//  converts these codecs to the range of the format asked for, so a stream whose SPS says full range must be asked for at
//  full range. The SPS bytes are from known-code fixtures (x264 / x265, 1280×720); the last test decodes real files.
//

import XCTest
import AVFoundation
import CoreVideo
import ColorimetryModel
import SPSColor
@testable import FileChroma

final class FullRangeFileTests: XCTestCase {

    private let x420 = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, xf20 = kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
    private let x422 = kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, xf22 = kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
    private let x444 = kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange
    private let v420 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, f420 = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange

    // MARK: - Helpers

    private func fourCC(_ s: String) -> FourCharCode { s.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) } }

    private func bytes(_ hex: String) -> [UInt8] {
        let c = Array(hex)
        return stride(from: 0, to: c.count, by: 2).map { UInt8(String(c[$0...($0 + 1)]), radix: 16)! }
    }

    /// The codec type and the atoms of a file holding only this SPS.
    private func file(_ codec: String, _ sps: String) -> (FourCharCode, [String: [UInt8]]) {
        let nal = bytes(sps), length = [UInt8(nal.count >> 8), UInt8(nal.count & 0xFF)]
        if codec.hasPrefix("avc") {
            return (fourCC(codec), ["avcC": [1, nal[1], nal[2], nal[3], 0xFF, 0xE1] + length + nal])
        }
        return (fourCC(codec), ["hvcC": [1] + [UInt8](repeating: 0, count: 21) + [1, 33, 0, 1] + length + nal])
    }

    /// The whole answer for a file, composed as `FileChromaProbe.resolve` composes it.
    private func resolve(_ codec: FourCharCode, _ atoms: [String: [UInt8]], force420: Bool = false) -> ResolvedChroma {
        let declared = FileChromaResolver.declared(codecType: codec, atoms: atoms)
        return FileChromaResolver.resolve(declared.source, basis: declared.basis, force420: force420, forceReason: "forced",
                                          eightBitSource: FileChromaResolver.eightBitSource(codecType: codec, atoms: atoms),
                                          fullRange: FileChromaResolver.decodesFullRange(codecType: codec, atoms: atoms))
    }

    private func format(_ codec: String, _ sps: String, force420: Bool = false) -> String {
        let (c, a) = file(codec, sps)
        return ChromaReadout.fourCC(resolve(c, a, force420: force420).pixelFormat)
    }

    // MARK: - The request

    func testAFullRangeStreamIsAskedForAtFullRange() {
        XCTAssertEqual(format("avc1", Self.h264_420_8_full), "420f")
        XCTAssertEqual(format("avc3", Self.h264_420_8_full), "420f")
        XCTAssertEqual(format("avc1", Self.h264_420_10_full), "xf20")
        XCTAssertEqual(format("avc1", Self.h264_422_8_full), "xf22")
        XCTAssertEqual(format("avc1", Self.h264_422_10_full), "xf22")
        XCTAssertEqual(format("hvc1", Self.hevc_420_8_full), "420f")
        XCTAssertEqual(format("hev1", Self.hevc_420_10_full), "xf20")
        XCTAssertEqual(format("hvc1", Self.hevc_422_8_full), "xf22")
        XCTAssertEqual(format("hvc1", Self.hevc_422_10_full), "xf22")
    }

    /// Monochrome has no chroma to name, and is carried at 4:2:0: at the stream's range all the same.
    func testAFullRangeMonochromeStreamIsAskedForAtFullRange() {
        XCTAssertEqual(format("avc1", Self.h264_gray_10_full), "xf20")
    }

    /// The debug switch lowers the chroma, never the range.
    func testForcedFourTwoZeroKeepsTheRange() {
        XCTAssertEqual(format("avc1", Self.h264_422_10_full, force420: true), "xf20")
        XCTAssertEqual(format("avc1", Self.h264_422_10_lim, force420: true), "x420")
    }

    /// The log says which range, and the readout still reads native.
    func testTheAnswerSaysFullRange() {
        let (c, a) = file("avc1", Self.h264_420_8_full)
        let r = resolve(c, a)
        XCTAssertTrue(r.logLine.contains("→ 420f 4:2:0 · full-range stream"), r.logLine)
        XCTAssertEqual(ChromaReadout.text(carried: f420, source: r.source, reason: r.reason), "4:2:0 8-bit (420f) — native")
        XCTAssertEqual(ChromaSubsampling(rendererFormat: f420), .c420)
        XCTAssertEqual(ChromaSubsampling.sampledBitDepth(f420), 8)
    }

    /// Unchanged by the fix (these pass before it too): limited streams, 4:4:4 (measured, open), ProRes, no SPS, and the
    /// question SRT's promote asks.
    func testEverythingElseIsAskedForAsBefore() {
        XCTAssertEqual(format("avc1", Self.h264_420_8_lim), "420v")
        XCTAssertEqual(format("avc1", Self.h264_422_10_lim), "x422")
        XCTAssertEqual(format("hvc1", Self.hevc_420_10_lim), "x420")
        XCTAssertEqual(format("avc1", Self.h264_444_10_full), "x444")
        XCTAssertEqual(format("hvc1", Self.hevc_444_10_full), "x444")
        XCTAssertEqual(resolve(fourCC("apch"), [:]).pixelFormat, x422)
        XCTAssertEqual(resolve(fourCC("ap4h"), [:]).pixelFormat, x444)
        XCTAssertEqual(resolve(fourCC("avc1"), [:]).pixelFormat, x420)
        XCTAssertNil(ChromaSubsampling(sampledFormat: f420))
    }

    // MARK: - The fallback and the reader retry

    /// Whatever the decoder does, a full-range stream is never carried at a video-range format.
    func testAFullRangeStreamFallsBackAtFullRange() {
        for (codec, sps) in [("avc1", Self.h264_422_10_full), ("avc1", Self.h264_420_8_full), ("hvc1", Self.hevc_422_8_full)] {
            let (c, a) = file(codec, sps)
            let r = resolve(c, a)
            for delivered in [nil, x422, v420] as [OSType?] {
                let f = r.fallback(requested: r.pixelFormat, delivered: delivered)
                XCTAssertEqual(f?.pixelFormat, xf20)
                XCTAssertEqual(f?.source, r.source)
                XCTAssertEqual(f?.eightBitSource, r.eightBitSource)
                XCTAssertEqual(f?.canFallBack, false, "xf20 is the last format: no second retry")
                XCTAssertNil(f?.fallback(requested: xf20, delivered: nil))
            }
        }
        let (c, a) = file("avc1", Self.h264_420_8_full)
        XCTAssertEqual(resolve(c, a).fallback(requested: f420, delivered: nil)?.reason,
                       "the decoder would not start at 420f; decoded at xf20, which softens vertical color detail")
        // Already at the last format: nothing to retry (at x420 a 10-bit 4:2:0 file was not retried either).
        let (c10, a10) = file("hvc1", Self.hevc_420_10_full)
        XCTAssertFalse(resolve(c10, a10).canFallBack)
    }

    /// Limited files keep their fallback and its words.
    func testALimitedStreamFallsBackAsBefore() {
        let (c, a) = file("avc1", Self.h264_422_10_lim)
        let f = resolve(c, a).fallback(requested: x422, delivered: x420)
        XCTAssertEqual(f?.pixelFormat, x420)
        XCTAssertEqual(f?.reason, "the decoder delivered x420 instead of x422; converted to 4:2:0")
        XCTAssertNil(resolve(c, a).fallback(requested: v420, delivered: nil), "not this file's request")
    }

    // MARK: - Decoded for real

    /// Black, mid-gray and white written as full-range codes, encoded by VideoToolbox, then read back at the resolver's
    /// answer: the codes come back as written. Asked for the video-range format they come back as 64…940.
    func testDecodedCodesAreTheStoredCodes() async throws {
        for (codec, tenBit) in [(AVVideoCodecType.h264, false), (.hevc, false), (.hevc, true)] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("fullrange-\(UUID().uuidString).mov")
            defer { try? FileManager.default.removeItem(at: url) }
            try await write(url, codec: codec, tenBit: tenBit)
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let track = try XCTUnwrap(tracks.first)
            let formats = try await track.load(.formatDescriptions)
            let fmt = try XCTUnwrap(formats.first)
            let raw = CMFormatDescriptionGetExtension(
                fmt, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
            let atoms = (raw ?? [:]).compactMapValues { ($0 as? Data).map { [UInt8]($0) } }
            let answer = resolve(CMFormatDescriptionGetMediaSubType(fmt), atoms)
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings:
                [kCVPixelBufferPixelFormatTypeKey as String: answer.pixelFormat])
            reader.add(output)
            XCTAssertTrue(reader.startReading())
            let sample = try XCTUnwrap(output.copyNextSampleBuffer())
            let codes = patches(try XCTUnwrap(CMSampleBufferGetImageBuffer(sample)))
            reader.cancelReading()
            let label = "\(codec.rawValue) \(tenBit ? 10 : 8)-bit at \(ChromaReadout.fourCC(answer.pixelFormat))"
            for (got, want) in zip(codes, [0, 512, 1023]) {
                XCTAssertEqual(Double(got), Double(want), accuracy: tenBit ? 4 : 5, label)   // one 8-bit step, and the codec's
            }
        }
    }

    private func write(_ url: URL, codec: AVVideoCodecType, tenBit: Bool) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var compression: [String: Any] = [AVVideoAverageBitRateKey: 20_000_000]
        if tenBit { compression[AVVideoProfileLevelKey] = "HEVC_Main10_AutoLevel" }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec, AVVideoWidthKey: 640, AVVideoHeightKey: 480, AVVideoCompressionPropertiesKey: compression])
        let format = tenBit ? xf20 : f420
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: format, kCVPixelBufferWidthKey as String: 640,
            kCVPixelBufferHeightKey as String: 480, kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for n in 0..<3 {
            var made: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &made)
            let buffer = try XCTUnwrap(made)
            CVPixelBufferLockBaseAddress(buffer, [])
            for plane in 0..<2 {
                let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!
                let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                for y in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
                    for x in 0..<640 {   // both planes are 640 samples wide (4:2:0 chroma is interleaved)
                        let code = plane == 1 ? 512 : [0, 512, 1023][min(x / 214, 2)]
                        if tenBit { base.storeBytes(of: UInt16(code << 6), toByteOffset: y * row + x * 2, as: UInt16.self) }
                        else { base.storeBytes(of: UInt8(code >> 2), toByteOffset: y * row + x, as: UInt8.self) }
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(n), timescale: 24)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    /// Luma at the middle of each patch, on the 10-bit scale (an 8-bit code ×4).
    private func patches(_ buffer: CVPixelBuffer) -> [Int] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let eight = [v420, f420].contains(CVPixelBufferGetPixelFormatType(buffer))
        let row = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)! + 240 * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        return [107, 321, 534].map {
            eight ? Int(row.load(fromByteOffset: $0, as: UInt8.self)) * 4
                  : Int(row.load(fromByteOffset: $0 * 2, as: UInt16.self) >> 6)
        }
    }

    // MARK: - SPS NALs (ffmpeg 8.1.1, x264 / x265; the range flag set by h264_metadata / hevc_metadata)

    static let h264_420_8_full = "6764001facd9405005ba6e020202800000030080000018078c18cb"
    static let h264_420_8_lim = "6764001facd9405005ba6a020202800000030080000018078c18cb"
    static let h264_420_10_full = "676e001fa6cd9405005ba6e02020280000030008000003018078c18cb0"
    static let h264_422_8_full = "677a001fbcd9405005ba6e020202800000030080000018078c18cb"
    static let h264_422_10_full = "677a001fb6cd9405005ba6e02020280000030008000003018078c18cb0"
    static let h264_422_10_lim = "677a001fb6cd9405005ba6a02020280000030008000003018078c18cb0"
    static let h264_444_10_full = "67f4001f90d9b280a00b74dc040405000003000100000300300f183196"
    static let h264_gray_10_full = "676e001fdb365014016e9b20000003002000000601e30632c0"
    static let hevc_420_8_full = "4201010160000003009000000300000300ffa00280802d16595924932b9b808080820000030002000003003010"
    static let hevc_420_10_full = "4201010220000003009000000300000300ffa00280802d136595924932b9b80808082000000300200000030301"
    static let hevc_420_10_lim = "4201010220000003009000000300000300ffa00280802d136595924932b9a80808082000000300200000030301"
    static let hevc_422_8_full = "4201010408000003009d080000030000ffb00280802d16595924932b9b808080820000030002000003003010"
    static let hevc_422_10_full = "4201010408000003009d080000030000ffb00280802d136595924932b9b80808082000000300200000030301"
    static let hevc_444_10_full = "4201010408000003009c080000030000ff9000501005a26cb2b349265737010101040000030004000003006020"
}
