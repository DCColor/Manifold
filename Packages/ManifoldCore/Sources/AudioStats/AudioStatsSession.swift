//
//  AudioStatsSession.swift — a window's audio stats (`AudioStatsModel`) and the scans every window shares
//  (`AudioStatsScans`) (docs/AUDIO_STATS_PLAN.md §6, §7; S4).
//
//  Here, not in the app, so that the model can be unit-tested (`AudioStatsSessionTests`): the scan itself, the file's
//  fingerprint and the cache are injected. The app supplies the real readers (`AudioStatsScanner` in AudioStatsRead),
//  `FileFingerprint` and the engine wiring (App/Inspector/AudioStatsModel.swift).
//
//  ⚠️ EVERY WINDOW SHOWING A FILE WATCHES IT, NOT ONLY THE ONE THAT PRESSED SCAN (S4, 2026-12-04). A model registers
//  with the registry as soon as its file's fingerprint is known, whatever its state, and every scan event of that
//  fingerprint reaches every watcher:
//  - a scan starts (from any window): every watcher shows its progress, and a result it was showing is cleared (the
//    start removes the cached entry, so the old numbers are no longer what the cache holds);
//  - it finishes: every watcher shows the result; it is canceled: every watcher goes back to Scan Audio; it fails:
//    every watcher shows why.
//  Before S4 only the windows that pressed Scan (or opened the file mid-scan) listened, so a second window already open
//  kept a stale result or Scan Audio while the scan ran (S3 in-app check, docs/AUDIO_STATS_PLAN.md §13).
//
//  ONE SCAN PER FILE. Pressing Scan in a second window while one runs does nothing more: that window is already
//  watching it. Cancel stops it for every window. A window that closes or changes file only stops watching, and the
//  scan stops when no window is left watching (§6).
//
//  ⚠️ PRIVACY: one log line per scan, with counts, route, seconds and outcome. No name, path or fingerprint.
//

import Foundation
import Combine

@MainActor
public final class AudioStatsModel: ObservableObject {

    public enum State: Equatable {
        /// No file, a still, or a file whose fingerprint is not known yet.
        case unavailable
        /// The file is known and not measured: the Scan Audio button.
        case idle
        case scanning(Double)
        case done(AudioStatsResult)
        /// The words for the footer: why the scan did not finish.
        case failed(String)
    }

    @Published public private(set) var state: State = .unavailable

    /// Whether the file is read through libav, asked when Scan is pressed (by then the file is open). The app sets it
    /// from the engine (`FrameEngine.readsThroughLibav`): no second routing rule.
    public var readsThroughLibav: () -> Bool = { false }
    /// The app's subscriptions that feed `show(_:)`, kept for the model's life.
    public var subscriptions: Set<AnyCancellable> = []

    private let scans: AudioStatsScans
    private let cache: AudioStatsCache
    private let fingerprintOf: @Sendable (URL) -> String?
    private let makeScanner: (URL, Bool) -> AudioStatsScans.Scanner
    private let id = UUID()
    private var url: URL?
    private var fingerprint: String?
    private var loadToken = UUID()

    public init(scans: AudioStatsScans, cache: AudioStatsCache, fingerprintOf: @escaping @Sendable (URL) -> String?,
                makeScanner: @escaping (URL, Bool) -> AudioStatsScans.Scanner) {
        self.scans = scans
        self.cache = cache
        self.fingerprintOf = fingerprintOf
        self.makeScanner = makeScanner
    }

    /// The window's file changed (nil: no file, or the window closed). Files only. The fingerprint and the cache are
    /// read off the main thread; the returned task ends once the state reflects the new file (tests await it).
    @discardableResult
    public func show(_ newURL: URL?) -> Task<Void, Never> {
        if let fp = fingerprint { scans.unwatch(fingerprint: fp, id: id) }
        loadToken = UUID()
        url = nil
        fingerprint = nil
        state = .unavailable
        guard let newURL, newURL.isFileURL else { return Task {} }
        url = newURL
        let token = loadToken
        let cache = self.cache
        let fingerprintOf = self.fingerprintOf
        return Task { [weak self] in
            let (fp, cached) = await Task.detached(priority: .utility) { () -> (String?, AudioStatsResult?) in
                let fp = fingerprintOf(newURL)
                return (fp, fp.flatMap { cache.read(fingerprint: $0) })
            }.value
            guard let self, token == self.loadToken, let fp else { return }   // unreadable: nothing to offer
            self.fingerprint = fp
            if let progress = self.scans.watch(fingerprint: fp, id: self.id, handler: { [weak self] in self?.handle($0) }) {
                self.state = .scanning(progress)       // another window is already scanning this file
            } else if let result = cached ?? cache.read(fingerprint: fp) {
                // The second read covers a scan that landed while the first was in flight (a small file, main thread).
                self.state = .done(result)
            } else {
                self.state = .idle
            }
        }
    }

    /// Scan Audio, and Scan Again (which forgets the cached result first, for every window).
    public func scan() {
        guard let url, let fingerprint else { return }
        if case .scanning = state { return }
        scans.start(fingerprint: fingerprint, cache: cache, scanner: makeScanner(url, readsThroughLibav()))
    }

    public func cancel() {
        guard let fingerprint else { return }
        scans.cancel(fingerprint: fingerprint)
    }

    private func handle(_ event: AudioStatsScans.Event) {
        switch event {
        case .progress(let f): state = .scanning(f)
        case .done(let r): state = .done(r)
        case .canceled: state = .idle
        case .failed(let words): state = .failed(words)
        }
    }
}

/// The running scans, one per fingerprint, and the windows watching each fingerprint (see the header).
@MainActor
public final class AudioStatsScans {
    public static let shared = AudioStatsScans()

    /// A scan of one file: reports progress (0…1) and stops with `AudioStatsScanError.canceled` once `isCancelled`.
    public typealias Scanner = @Sendable (_ progress: @escaping @Sendable (Double) -> Void,
                                          _ isCancelled: @escaping @Sendable () -> Bool) async throws -> AudioStatsResult

    public enum Event: Equatable { case progress(Double), done(AudioStatsResult), canceled, failed(String) }

    private final class Job {
        var progress = 0.0
        let cancelFlag = CancelFlag()
    }

    /// Read on the scan's thread after every packet; set on main.
    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    private var watchers: [String: [UUID: (Event) -> Void]] = [:]
    private var jobs: [String: Job] = [:]
    private let progressInterval: TimeInterval

    /// `progressInterval`: at most one progress update per interval reaches the main thread (§6: ten a second).
    public init(progressInterval: TimeInterval = 0.1) { self.progressInterval = progressInterval }

    /// Watch a fingerprint: every later event of its scans reaches `handler`. Returns the running scan's progress, or nil
    /// when none is running.
    public func watch(fingerprint: String, id: UUID, handler: @escaping (Event) -> Void) -> Double? {
        watchers[fingerprint, default: [:]][id] = handler
        return jobs[fingerprint]?.progress
    }

    /// A window closed or changed file. A running scan stops when no window is left watching it.
    public func unwatch(fingerprint: String, id: UUID) {
        watchers[fingerprint]?[id] = nil
        if watchers[fingerprint]?.isEmpty ?? true {
            watchers[fingerprint] = nil
            jobs[fingerprint]?.cancelFlag.set()
        }
    }

    /// Whether a scan of this fingerprint is running.
    public func isScanning(fingerprint: String) -> Bool { jobs[fingerprint] != nil }

    /// Start a scan unless one of this fingerprint is running. Forgets the cached result first, and tells every watcher.
    public func start(fingerprint: String, cache: AudioStatsCache, scanner: @escaping Scanner) {
        guard jobs[fingerprint] == nil else { return }
        cache.remove(fingerprint: fingerprint)
        let job = Job()
        jobs[fingerprint] = job
        broadcast(fingerprint, .progress(0))
        let flag = job.cancelFlag
        let throttle = ProgressThrottle(interval: progressInterval)
        let report: @Sendable (Double) -> Void = { [weak self] f in
            guard throttle.shouldSend(f) else { return }
            Task { @MainActor in self?.progress(fingerprint: fingerprint, f) }
        }
        let t0 = Date()
        Task.detached(priority: .utility) { [weak self] in
            let outcome: Result<AudioStatsResult, Error>
            do {
                outcome = .success(try await scanner(report, { flag.isSet }))
            } catch {
                outcome = .failure(error)
            }
            if case .success(let r) = outcome { cache.write(r, fingerprint: fingerprint) }   // complete scans only
            let seconds = Date().timeIntervalSince(t0)
            await self?.finish(fingerprint: fingerprint, outcome: outcome, seconds: seconds)
        }
    }

    public func cancel(fingerprint: String) {
        jobs[fingerprint]?.cancelFlag.set()
    }

    private func broadcast(_ fingerprint: String, _ event: Event) {
        for h in (watchers[fingerprint] ?? [:]).values { h(event) }
    }

    private func progress(fingerprint: String, _ f: Double) {
        guard let job = jobs[fingerprint] else { return }
        job.progress = f
        broadcast(fingerprint, .progress(f))
    }

    private func finish(fingerprint: String, outcome: Result<AudioStatsResult, Error>, seconds: Double) {
        guard jobs.removeValue(forKey: fingerprint) != nil else { return }
        let event: Event
        switch outcome {
        case .success(let r):
            let channels = r.tracks.reduce(0) { $0 + $1.channels.count }
            let unmeasurable = r.tracks.filter { $0.unmeasurable != nil }.count
            NSLog("AudioStats: scanned %d track(s), %d channel(s), %d unmeasurable, route %@, %.2f s",
                  r.tracks.count, channels, unmeasurable, r.route.rawValue, seconds)
            event = .done(r)
        case .failure(let e as AudioStatsScanError) where e == .canceled:
            NSLog("AudioStats: scan canceled after %.2f s", seconds)
            event = .canceled
        case .failure(let e):
            NSLog("AudioStats: scan failed after %.2f s: %@", seconds, String(describing: e))
            event = .failed(AudioStatsText.scanFailure(e))
        }
        broadcast(fingerprint, event)
    }
}

/// Lets a progress value through at most once per interval, and always the final 1.0. Called on the scan's thread only.
private final class ProgressThrottle: @unchecked Sendable {
    private let interval: TimeInterval
    private var last = Date.distantPast
    init(interval: TimeInterval) { self.interval = interval }
    func shouldSend(_ f: Double) -> Bool {
        let now = Date()
        guard f >= 1 || now.timeIntervalSince(last) >= interval else { return false }
        last = now
        return true
    }
}
