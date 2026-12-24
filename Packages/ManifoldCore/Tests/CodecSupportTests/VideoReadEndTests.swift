import XCTest
import AVFoundation
@testable import CodecSupport

/// Why a reader stopped, on REAL readers (docs/BUGS.md, "a file that stops decoding partway"): the end of the file, a cancel and
/// a failure all give a nil sample, and only the status tells them apart. The clip is written here, then damaged from the middle.
final class VideoReadEndTests: XCTestCase {

    func testAWholeFileEndsAsEndOfFile() throws {
        let (reader, output) = try open(clip(.h264))
        XCTAssertEqual(drain(output), 48)
        XCTAssertEqual(VideoReadEnd(reader.status), .endOfFile)
        XCTAssertNil(reader.error)
    }

    func testADamagedFileEndsAsFailed() throws {
        for codec in [AVVideoCodecType.h264, .hevc, .proRes422] {
            let url = try clip(codec)
            try damage(url, samples: 24..<36)
            let (reader, output) = try open(url)
            let frames = drain(output)
            XCTAssertEqual(VideoReadEnd(reader.status), .failed, codec.rawValue)
            XCTAssertGreaterThan(frames, 0, codec.rawValue)
            XCTAssertLessThan(frames, 48, codec.rawValue)
            // Damage is never read as "this Mac can't", whatever the code: a Mac that decodes the format is asked, and says so.
            XCTAssertEqual(ReadFailure.judge(readFrames: false, past: nil, error: reader.error, format: nil) { .canDecode },
                           .unreadable(past: nil), "\(codec.rawValue): \(ReadFailure.codes(reader.error))")
        }
    }

    func testACancelIsNotAFailure() throws {
        let (reader, output) = try open(clip(.h264))
        XCTAssertNotNil(output.copyNextSampleBuffer())
        reader.cancelReading()
        XCTAssertNil(output.copyNextSampleBuffer())
        XCTAssertEqual(VideoReadEnd(reader.status), .cancelled)
    }

    func testAStatusThatStatesNothingIsNeverAFailure() {
        XCTAssertEqual(VideoReadEnd(.reading), .endOfFile)
        XCTAssertEqual(VideoReadEnd(.unknown), .endOfFile)
    }

    // MARK: Fixture

    private func open(_ url: URL) throws -> (AVAssetReader, AVAssetReaderTrackOutput) {
        let asset = AVURLAsset(url: url)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try track(asset), outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        return (reader, output)
    }

    private func drain(_ output: AVAssetReaderTrackOutput) -> Int {
        var n = 0
        while let sb = output.copyNextSampleBuffer() { if CMSampleBufferGetImageBuffer(sb) != nil { n += 1 } }
        return n
    }

    private func track(_ asset: AVURLAsset) throws -> AVAssetTrack {
        let done = expectation(description: "tracks")
        nonisolated(unsafe) var found: AVAssetTrack?
        asset.loadTracks(withMediaType: .video) { tracks, _ in found = tracks?.first; done.fulfill() }
        wait(for: [done], timeout: 30)
        return try XCTUnwrap(found)
    }

    /// Two seconds at 24 fps, a keyframe every 12 frames.
    private func clip(_ codec: AVVideoCodecType) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("readend-\(UUID().uuidString).mov")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var settings: [String: Any] = [AVVideoCodecKey: codec, AVVideoWidthKey: 320, AVVideoHeightKey: 192]
        if codec != .proRes422 { settings[AVVideoCompressionPropertiesKey] = [AVVideoMaxKeyFrameIntervalKey: 12] }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 192])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for i in 0..<48 {
            while !input.isReadyForMoreMediaData { usleep(1000) }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
            let buffer = try XCTUnwrap(pb)
            CVPixelBufferLockBaseAddress(buffer, [])
            let bytes = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
            for k in 0..<CVPixelBufferGetDataSize(buffer) { bytes[k] = UInt8(truncatingIfNeeded: k &* 7 &+ i &* 31) }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(i), timescale: 24)))
        }
        input.markAsFinished()
        let done = expectation(description: "written")
        writer.finishWriting { done.fulfill() }
        wait(for: [done], timeout: 30)
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    /// Zero the stored bytes of the samples (decode order), leaving the header whole.
    private func damage(_ url: URL, samples: Range<Int>) throws {
        let cursor = try XCTUnwrap(track(AVURLAsset(url: url)).makeSampleCursorAtFirstSampleInDecodeOrder())
        XCTAssertEqual(cursor.stepInDecodeOrder(byCount: Int64(samples.lowerBound)), Int64(samples.lowerBound))
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        for _ in samples {
            let chunk = cursor.currentChunkStorageRange, sample = cursor.currentSampleStorageRange
            XCTAssertGreaterThan(sample.length, 0)
            XCTAssertGreaterThanOrEqual(sample.offset, chunk.offset)
            try file.seek(toOffset: UInt64(sample.offset))
            try file.write(contentsOf: Data(count: Int(sample.length)))
            cursor.stepInDecodeOrder(byCount: 1)
        }
    }
}
