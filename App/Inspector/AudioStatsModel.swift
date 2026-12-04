//
//  AudioStatsModel.swift — a window's audio stats: idle, scanning, done or failed, and the shared scans behind them
//  (docs/AUDIO_STATS_PLAN.md §6, §7).
//
//  Follows the window's file as MarkerModel does (`engine.$currentURL`). Files only: a live stream never has a URL here,
//  and a non-file URL is refused. On a new file the model computes the content fingerprint off the main thread and reads
//  the cache: stats seen before show at once, with no scan.
//
//  ⚠️ ONE SCAN PER FILE, SHARED BY EVERY WINDOW SHOWING IT (`AudioStatsScans`, keyed by fingerprint). A second window
//  joins the running scan and shows its progress. Cancel stops it for every window that was watching it; a window that
//  closes or changes file only leaves, and the scan stops when no window is left.
//
//  ⚠️ THE ROUTE IS THE ENGINE'S (`FrameEngine.readsThroughLibav`), READ WHEN SCAN IS PRESSED, by which time the file is
//  open. No second routing rule. The readers open their own context on the file; the engine's are never touched.
//
//  ⚠️ PRIVACY: one log line per scan, with counts, route, seconds and outcome. No name, path or fingerprint.
//

import Foundation
import Combine
import ManifoldCore
import Markers          // FileFingerprint, the markers' key
import AudioStats
import AudioStatsRead

@MainActor
final class AudioStatsModel: ObservableObject {

    enum State: Equatable {
        /// No file, a still, or a file whose fingerprint is not known yet.
        case unavailable
        /// The file is known and not measured: the Scan Audio button.
        case idle
        case scanning(Double)
        case done(AudioStatsResult)
        /// The words for the footer: why the scan did not finish.
        case failed(String)
    }

    @Published private(set) var state: State = .unavailable

    private weak var engine: FrameEngine?
    private var cancellables: Set<AnyCancellable> = []
    private var url: URL?
    private var fingerprint: String?
    private var loadToken = UUID()
    private let listener = UUID()
    private let cache = AudioStatsCache.standard()
    private static var purged = false

    func observe(_ engine: FrameEngine) {
        self.engine = engine
        cancellables = []
        engine.$currentURL
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] url in MainActor.assumeIsolated { self?.fileChanged(url) } }
            .store(in: &cancellables)
        if !Self.purged {
            Self.purged = true
            let c = cache
            DispatchQueue.global(qos: .utility).async { c.purgeOtherVersions() }
        }
    }

    private func fileChanged(_ newURL: URL?) {
        if let fp = fingerprint { AudioStatsScans.shared.leave(fingerprint: fp, listener: listener) }
        loadToken = UUID()
        url = nil
        fingerprint = nil
        state = .unavailable
        guard let newURL, newURL.isFileURL else { return }
        url = newURL
        let token = loadToken
        let cache = self.cache
        Task.detached(priority: .utility) {
            let fp = FileFingerprint.compute(url: newURL)
            let cached = fp.flatMap { cache.read(fingerprint: $0) }
            await MainActor.run { [weak self] in
                guard let self, token == self.loadToken else { return }
                guard let fp else { return }           // unreadable: nothing to offer
                self.fingerprint = fp
                if let cached {
                    self.state = .done(cached)
                } else if let progress = AudioStatsScans.shared.join(fingerprint: fp, listener: self.listener,
                                                                     handler: self.handle) {
                    self.state = .scanning(progress)   // another window is already scanning this file
                } else {
                    self.state = .idle
                }
            }
        }
    }

    /// Scan Audio, and Scan Again (which forgets the cached result first).
    func scan() {
        guard let url, let fingerprint, let engine else { return }
        if case .scanning = state { return }
        cache.remove(fingerprint: fingerprint)
        state = .scanning(0)
        AudioStatsScans.shared.start(url: url, libav: engine.readsThroughLibav, fingerprint: fingerprint, cache: cache,
                                     listener: listener, handler: handle)
    }

    func cancel() {
        guard let fingerprint else { return }
        AudioStatsScans.shared.cancel(fingerprint: fingerprint)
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

/// The running scans, one per fingerprint, shared by every window (see the header).
@MainActor
final class AudioStatsScans {
    static let shared = AudioStatsScans()

    enum Event { case progress(Double), done(AudioStatsResult), canceled, failed(String) }

    private final class Job {
        let task: Task<Void, Never>
        var progress = 0.0
        var listeners: [UUID: (Event) -> Void] = [:]
        let cancelFlag: CancelFlag
        init(task: Task<Void, Never>, cancelFlag: CancelFlag) { self.task = task; self.cancelFlag = cancelFlag }
    }

    /// Read on the scan's thread after every packet; set on main.
    final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    private var jobs: [String: Job] = [:]

    /// Join a running scan of this file: its progress so far, or nil when none is running.
    func join(fingerprint: String, listener: UUID, handler: @escaping (Event) -> Void) -> Double? {
        guard let job = jobs[fingerprint] else { return nil }
        job.listeners[listener] = handler
        return job.progress
    }

    func start(url: URL, libav: Bool, fingerprint: String, cache: AudioStatsCache, listener: UUID,
               handler: @escaping (Event) -> Void) {
        if let job = jobs[fingerprint] { job.listeners[listener] = handler; return }
        let flag = CancelFlag()
        let t0 = Date()
        // At most ten progress updates a second reach the main thread (§6).
        let throttle = ProgressThrottle()
        let report: @Sendable (Double) -> Void = { f in
            guard throttle.shouldSend(f) else { return }
            Task { @MainActor in AudioStatsScans.shared.progress(fingerprint: fingerprint, f) }
        }
        let task = Task.detached(priority: .utility) {
            let outcome: Result<AudioStatsResult, Error>
            do {
                let r = libav
                    ? try LibavAudioStatsReader.scan(url: url, progress: report, isCancelled: { flag.isSet })
                    : try await AVFoundationAudioStatsReader.scan(url: url, progress: report, isCancelled: { flag.isSet })
                outcome = .success(r)
            } catch {
                outcome = .failure(error)
            }
            if case .success(let r) = outcome { cache.write(r, fingerprint: fingerprint) }   // complete scans only
            let seconds = Date().timeIntervalSince(t0)
            await MainActor.run { AudioStatsScans.shared.finish(fingerprint: fingerprint, outcome: outcome, seconds: seconds) }
        }
        let job = Job(task: task, cancelFlag: flag)
        job.listeners[listener] = handler
        jobs[fingerprint] = job
    }

    func cancel(fingerprint: String) {
        jobs[fingerprint]?.cancelFlag.set()
    }

    /// A window closed or changed file. The scan stops when no window is left watching it.
    func leave(fingerprint: String, listener: UUID) {
        guard let job = jobs[fingerprint] else { return }
        job.listeners[listener] = nil
        if job.listeners.isEmpty { job.cancelFlag.set() }
    }

    private func progress(fingerprint: String, _ f: Double) {
        guard let job = jobs[fingerprint] else { return }
        job.progress = f
        for h in job.listeners.values { h(.progress(f)) }
    }

    private func finish(fingerprint: String, outcome: Result<AudioStatsResult, Error>, seconds: Double) {
        guard let job = jobs.removeValue(forKey: fingerprint) else { return }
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
            event = .failed(Self.words(for: e))
        }
        for h in job.listeners.values { h(event) }
    }

    private static func words(for error: Error) -> String {
        switch error as? AudioStatsScanError {
        case .open?: return "Couldn\u{2019}t finish the scan: the file couldn\u{2019}t be opened for reading."
        case .read?: return "Couldn\u{2019}t finish the scan: reading the file stopped part-way."
        case .noAudio?: return "Couldn\u{2019}t finish the scan: no audio was found to measure."
        default: return "Couldn\u{2019}t finish the scan."
        }
    }
}

/// Lets a progress value through at most every 0.1 s, and always the final 1.0. Called on the scan's thread only.
private final class ProgressThrottle: @unchecked Sendable {
    private var last = Date.distantPast
    func shouldSend(_ f: Double) -> Bool {
        let now = Date()
        guard f >= 1 || now.timeIntervalSince(last) >= 0.1 else { return false }
        last = now
        return true
    }
}
