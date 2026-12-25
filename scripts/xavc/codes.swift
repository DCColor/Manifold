// codes: drives Manifold's own FrameEngine without the app, and prints what its decoders handed over (docs/XAVC_MXF_PLAN.md, Stage 2 checks).
//   codes <file> [frame ...]     every playback frame's MD5, then the scrub and thumbnail decode of the frames named
//   codes <file> transport       seek, step, loop and reverse instead: every frame handed over, under the action that asked for it
// The MD5 is of the buffer's 10-bit codes laid out as yuv422p10le (yuv420p10le for 4:2:0), so it equals ffmpeg's `-f framemd5` for the same frame when every code matches.
// Built and compared by codes.sh.
import AVFoundation
import CryptoKit
import Foundation
import ManifoldCore

func md5(_ pb: CVPixelBuffer) -> String {
    CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), half = w / 2, ch = CVPixelBufferGetHeightOfPlane(pb, 1)
    guard CVPixelBufferGetBytesPerRowOfPlane(pb, 0) >= 2 * w else { return "8-bit: not hashed" }
    var out = [UInt16](repeating: 0, count: w * h + w * ch), stray: UInt16 = 0
    out.withUnsafeMutableBufferPointer { o in
        for y in 0..<h {
            let l = (CVPixelBufferGetBaseAddressOfPlane(pb, 0)! + y * CVPixelBufferGetBytesPerRowOfPlane(pb, 0)).assumingMemoryBound(to: UInt16.self)
            guard y < ch else { continue }
            let c = (CVPixelBufferGetBaseAddressOfPlane(pb, 1)! + y * CVPixelBufferGetBytesPerRowOfPlane(pb, 1)).assumingMemoryBound(to: UInt16.self)
            for x in 0..<w { o[y * w + x] = l[x] >> 6; stray |= l[x] & 63 }
            let u = w * h + y * half, v = u + half * ch
            for x in 0..<half { o[u + x] = c[2 * x] >> 6; o[v + x] = c[2 * x + 1] >> 6; stray |= (c[2 * x] | c[2 * x + 1]) & 63 }
        }
    }
    let d = out.withUnsafeBytes { Insecure.MD5.hash(data: $0) }.map { String(format: "%02x", $0) }.joined()
    return stray == 0 ? d : d + " (low bits set)"
}
func fourCC(_ t: OSType) -> String { String(bytes: [24, 16, 8, 0].map { UInt8((t >> $0) & 255) }, encoding: .ascii)! }
func tag(_ pb: CVPixelBuffer, _ k: CFString) -> String { (CVBufferCopyAttachment(pb, k, nil) as? String) ?? "-" }
func say(_ s: String) { print("CODES " + s); fflush(stdout) }

if let spec = ProcessInfo.processInfo.environment["MANIFOLD_H264_MXF_REFUSE"] { H264MXFRefusal.set(spec) }
setvbuf(stdout, nil, _IOLBF, 0)
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let wanted = CommandLine.arguments.dropFirst(2).compactMap { Int($0) }
let layer = AVSampleBufferDisplayLayer()

Task { @MainActor in
    let engine = FrameEngine()
    engine.attach(renderer: layer.sampleBufferRenderer)
    engine.onSourceColorNote = { if let n = $0 { say("note \(n)") } }
    let lock = NSLock(), hashing = OperationQueue()
    hashing.maxConcurrentOperationCount = 6
    nonisolated(unsafe) var lines: [Int: String] = [:]
    nonisolated(unsafe) var last = Date(), frames = 0, lastPTS = -1.0, first = true, began = Date()
    engine.onVideoFrame = { sb in
        guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let t = CMSampleBufferGetPresentationTimeStamp(sb).seconds
        lock.lock(); defer { lock.unlock() }
        if first {
            first = false
            say(String(format: "first frame %.0f ms after load: ", Date().timeIntervalSince(began) * 1000) + "\(fourCC(CVPixelBufferGetPixelFormatType(pb))) "
                + "\(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) tags \(tag(pb, kCVImageBufferColorPrimariesKey)) \(tag(pb, kCVImageBufferTransferFunctionKey)) \(tag(pb, kCVImageBufferYCbCrMatrixKey))")
        }
        if t > lastPTS {
            // Hashed off this queue, which feeds the picture: a 4K frame takes longer to hash than it lasts, and playback would starve.
            let n = frames; frames += 1; lastPTS = t
            nonisolated(unsafe) let held = pb
            hashing.addOperation { let line = "play \(n) \(String(format: "%.4f", t)) \(md5(held))"; lock.withLock { lines[n] = line } }
        }
        last = Date()
    }
    began = Date()
    if CommandLine.arguments.dropFirst(2).first == "transport" {
        func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
        nonisolated(unsafe) var action = "load", n = 0, printed: [String] = []
        engine.onVideoFrame = { sb in
            guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
            let t = CMSampleBufferGetPresentationTimeStamp(sb).seconds
            nonisolated(unsafe) let held = pb
            lock.withLock { let k = n, a = action; n += 1; printed.append("")
                hashing.addOperation { let line = "\(a) at \(String(format: "%.4f", t)) \(md5(held))"; lock.withLock { printed[k] = line } } }
        }
        engine.setVolume(0); engine.load(url: url, autoplay: false)     // after the hook: the engine takes it at load
        await wait(1.5)
        let fps = engine.metadata?.frameRate ?? 25, total = engine.totalFrames
        say("rate \(fps)")
        @MainActor func act(_ name: String, _ seconds: Double, _ go: @MainActor () -> Void) async {
            lock.withLock { action = name }; go(); await wait(seconds)
            say("at \(name): frame \(engine.currentFrame) of \(total), tc \(engine.currentSourceTimecode(at: engine.currentTime) ?? "-")")
        }
        for f in [total / 2, 3, total - 2, total / 3] { await act("seek-\(f)", 0.7) { engine.seek(to: (Double(f) + 0.25) / fps) } }
        for d in [1, 1, -1, 10, -10] { await act("step\(d)", 0.6) { engine.stepFrame(by: d) } }
        await act("play", 1) { engine.play() }
        await act("seek-while-playing", 1) { engine.seek(to: 10 / fps) }
        await act("to-the-end", 0.8) { engine.pause(); engine.seek(to: Double(total - 5) / fps) }
        await act("reverse", 2) { engine.setShuttleRate(-1) }
        await act("pause", 0.5) { engine.pause() }
        await act("loop", 3) { engine.toggleLoop(); engine.seek(to: Double(total - 20) / fps); engine.play() }
        engine.pause(); hashing.waitUntilAllOperationsAreFinished()
        lock.withLock { printed }.forEach { say("moved " + $0) }
        if let e = engine.playbackError { say("banner \(e)") }
        engine.stop(); exit(0)
    }
    engine.setVolume(0)
    engine.load(url: url, autoplay: true)
    repeat { try? await Task.sleep(nanoseconds: 100_000_000) } while Date().timeIntervalSince(lock.withLock { last }) < 1.5
    hashing.waitUntilAllOperationsAreFinished()
    for n in 0..<frames { say(lines[n] ?? "play \(n) lost") }
    if let e = engine.playbackError { say("banner \(e)") }
    if let m = engine.metadata {
        say("meta \(m.width)x\(m.height) \(m.frameRate) fps \(m.codecName) | range \(m.colorRange) shader \(engine.effectiveIsFullRange ? "full" : "limited") | "
            + "\(m.labeled(m.colorPrimaries, m.colorPrimariesCode)) / \(m.labeled(m.transferFunction, m.transferFunctionCode)) / \(m.labeled(m.colorMatrix, m.colorMatrixCode)) | "
            + "tc \(engine.tcInfo?.timecode ?? "-") end \(engine.endSourceTimecode() ?? "-") | audio tracks \(m.audioTracks.count)")
    }
    engine.pause()
    let step = 1 / (engine.metadata?.frameRate ?? 25)
    let thumbs = engine.makeFrameProducer()
    for n in wanted where frames > 0 {
        var got = false
        engine.onScrubFrame = { pb, t in if !got { got = true; say("scrub \(n) \(String(format: "%.4f", t)) \(md5(pb))") } }
        engine.scrubSeek(to: Double(n) * step)
        for _ in 0..<100 where !got { try? await Task.sleep(nanoseconds: 20_000_000) }
        if !got { say("scrub \(n) none") }
        if let thumbs {
            for _ in 0..<100 where !thumbs.isReady { try? await Task.sleep(nanoseconds: 20_000_000) }
            let f: ScrubFrame? = await withCheckedContinuation { c in thumbs.decode(at: Double(n) * step) { c.resume(returning: $0) } }
            say("thumb \(n) " + (f.map { String(format: "%.4f ", $0.pts) + md5($0.pixelBuffer) } ?? "none"))
        }
    }
    thumbs?.close(); engine.stop()
    exit(0)
}
RunLoop.main.run()
