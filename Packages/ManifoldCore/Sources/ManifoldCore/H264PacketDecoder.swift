import CodecSupport
import ColorimetryModel   // ChromaReadout.fourCC
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// TEST HOOK, set by the app at launch from `MANIFOLD_H264_MXF_REFUSE`, only in a DEBUG build (as `ProResVideoToolboxRefusal`).
/// `open`: the file is opened as on a Mac that can't decode it. `lose:N`: the Nth decode of each decoder finds its session gone, so the
/// rebuild runs. Pre-ship removal list, docs/BUGS.md.
public enum H264MXFRefusal {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var state: (open: Bool, loseAt: Int?) = (false, nil)

    public static func set(_ spec: String) {
        let n = spec.hasPrefix("lose:") ? Int(spec.dropFirst(5)) : nil
        lock.lock(); state = (spec == "open", n); lock.unlock()
        print("[H264-MXF] test hook MANIFOLD_H264_MXF_REFUSE=\(spec)")
    }
    static var current: (open: Bool, loseAt: Int?) { lock.lock(); defer { lock.unlock() }; return state }
}

/// H.264 from an MXF, decoded by VideoToolbox (docs/XAVC_MXF_PLAN.md §3.3): one packet in, one picture out. The one decode path for
/// playback (`LibavFrameSource`) and for scrub and marker thumbnails (`LibavScrubProducer`), each with its own. Not thread-safe: one queue.
///
/// There is no FFmpeg decoder behind it, unlike the ProRes and DNxHR routes: a packet that fails is reported and the caller goes on.
///
/// ⚠️ VideoToolbox converts to the range of the format it is asked for, going by the SPS. `pixelFormat` must be the one that matches
/// `MXFH264.decoderFullRange`; only then are the buffer's codes the file's own.
final class H264PacketDecoder {

    enum Output {
        case picture(CVPixelBuffer)
        /// No picture from this packet. The next one may be good.
        case failed(OSStatus)
        /// The stream is no longer what the file was opened as. Nothing after this can be shown.
        case streamChanged
    }

    /// Failures in a row before a reader stops looking for a good frame (§5.5).
    static let failureLimit = 48

    private let stream: MXFH264
    private let pixelFormat: OSType
    private var sets: MXFH264.Sets
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var confirmed = false
    private var lastImage: CVPixelBuffer?
    private var lastStatus: OSStatus = noErr
    private let loseAt = H264MXFRefusal.current.loseAt
    private var decodes = 0

    init(_ stream: MXFH264, pixelFormat: OSType) {
        self.stream = stream
        self.pixelFormat = pixelFormat
        sets = stream.sets
    }

    func decode(_ bytes: UnsafeRawBufferPointer, pts: CMTime, duration: CMTime) -> Output {
        let packet = H264Packet(bytes)
        guard packet.hasSlice else { return .failed(kVTVideoDecoderBadDataErr) }
        if !packet.sps.isEmpty || !packet.pps.isEmpty {
            let own = MXFH264.Sets(packet, in: bytes)
            let next = MXFH264.Sets(sps: own.sps.isEmpty ? sets.sps : own.sps, pps: own.pps.isEmpty ? sets.pps : own.pps)
            if next != sets {
                guard next.sps.allSatisfy(stream.accepts(sps:)) else {
                    print("[H264-MXF] the stream's size, format or range changed partway")
                    return .streamChanged
                }
                print("[H264-MXF] new parameter sets, same picture: the decoder is rebuilt")
                sets = next
                endSession()
            }
        }
        decodes += 1
        if decodes == loseAt { print("[H264-MXF] decode \(decodes): session lost by the test hook"); endSession(); return retry(packet, bytes, pts, duration) }
        let status = run(packet, bytes, pts, duration)
        // The session went away (sleep, a decoder restart), which says nothing about this packet.
        if status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr {
            print("[H264-MXF] decoder lost (\(status)): rebuilt, and the frame tried again")
            endSession()
            return retry(packet, bytes, pts, duration)
        }
        return output(status)
    }

    private func retry(_ packet: H264Packet, _ bytes: UnsafeRawBufferPointer, _ pts: CMTime, _ duration: CMTime) -> Output {
        output(run(packet, bytes, pts, duration))
    }

    private func output(_ status: OSStatus) -> Output {
        defer { lastImage = nil }
        guard status == noErr, let image = lastImage else { return .failed(status == noErr ? kVTVideoDecoderBadDataErr : status) }
        let format = CVPixelBufferGetPixelFormatType(image), w = CVPixelBufferGetWidth(image), h = CVPixelBufferGetHeight(image)
        guard format == pixelFormat, w == stream.picture.width, h == stream.picture.height else {
            print("[H264-MXF] expected \(ChromaReadout.fourCC(pixelFormat)) \(stream.picture.width)×\(stream.picture.height), "
                + "got \(ChromaReadout.fourCC(format)) \(w)×\(h)")
            return .failed(kVTPixelTransferNotSupportedErr)
        }
        if !confirmed {
            confirmed = true
            print("[H264-MXF] decoding through VideoToolbox; \(ChromaReadout.fourCC(format)) confirmed (\(w)×\(h))")
        }
        return .picture(image)
    }

    /// Decodes into `lastImage`. Synchronous.
    private func run(_ packet: H264Packet, _ bytes: UnsafeRawBufferPointer, _ pts: CMTime, _ duration: CMTime) -> OSStatus {
        lastImage = nil
        lastStatus = noErr
        if session == nil {
            let status = startSession()
            guard status == noErr else { return status }
        }
        guard let session, let formatDescription else { return kVTInvalidSessionErr }

        let size = packet.lengthPrefixedCount
        var made: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: size, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &made)
        guard status == noErr, let block = made else { return status }
        var pointer: UnsafeMutablePointer<CChar>?
        status = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &pointer)
        guard status == noErr, let pointer else { return status }
        packet.writeLengthPrefixed(from: bytes, to: UnsafeMutableRawPointer(pointer))

        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sampleSize = size
        var sample: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: formatDescription, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
            sampleBufferOut: &sample)
        guard status == noErr, let sample else { return status }

        status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], frameRefcon: nil, infoFlagsOut: nil)
        guard status == noErr else { return status }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        return lastStatus
    }

    private func startSession() -> OSStatus {
        let all = (sets.sps + sets.pps).map { Data($0) as NSData }
        var fd: CMVideoFormatDescription?
        var status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
            allocator: kCFAllocatorDefault, parameterSetCount: all.count,
            parameterSetPointers: all.map { $0.bytes.assumingMemoryBound(to: UInt8.self) },
            parameterSetSizes: all.map(\.length), nalUnitHeaderLength: 4, formatDescriptionOut: &fd)
        withExtendedLifetime(all) {}
        guard status == noErr, let fd else { print("[H264-MXF] parameter sets refused: \(status)"); return status }

        let attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: Int(pixelFormat),
                                           kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                           kCVPixelBufferMetalCompatibilityKey: true]
        var callback = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { refcon, _, status, _, image, _, _ in
                guard let refcon else { return }
                let me = Unmanaged<H264PacketDecoder>.fromOpaque(refcon).takeUnretainedValue()
                me.lastStatus = status
                me.lastImage = status == noErr ? image : nil
            },
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque())
        var created: VTDecompressionSession?
        status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: fd, decoderSpecification: nil,
                                              imageBufferAttributes: attributes as CFDictionary, outputCallback: &callback,
                                              decompressionSessionOut: &created)
        guard status == noErr, let created else { print("[H264-MXF] no VideoToolbox session: \(status)"); return status }
        formatDescription = fd
        session = created
        return noErr
    }

    /// Bounded, as `ProResVideoToolboxDecoder.shutdown()`: invalidating against a dead decoder process can block for good.
    private func endSession() {
        guard let session else { return }
        self.session = nil
        let finished = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            VTDecompressionSessionInvalidate(session)
            finished.signal()
        }
        if finished.wait(timeout: .now() + 3) == .timedOut { print("[H264-MXF] ⚠️ the session did not end in 3 s; abandoned") }
    }

    func shutdown() { endSession() }
    deinit { endSession() }
}
