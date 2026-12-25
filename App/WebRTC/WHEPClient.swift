//
//  WHEPClient.swift
//  Manifold
//
//  WHEP client — the streaming-URL transport behind the Stream Sources UI.
//
//  SHIPS IN RELEASE. The functional path (connect/disconnect, signalling, the media-stall watchdog,
//  the PLI backstop) is compiled in every configuration. Only the in-file [WHEP-*] diagnostics stay
//  behind #if DEBUG || MANIFOLD_TELEMETRY — see logDecodeStatsTick and disconnect().
//
//  Standard WHEP (draft-ietf-wish-whep), not a client for any particular server: POST the
//  recvonly SDP offer as `application/sdp`, read the SDP answer back from the response body,
//  apply it, watch ICE and DTLS come up. Nothing here assumes a vendor's URL layout, headers,
//  or response shape. It is TESTED against one server; it is not built for one.
//
//  Division of labour, per the step-2 plan: HTTP lives here in URLSession (Manifold already
//  does its HTTP this way — see LicenseManager). WebRTC lives in ManifoldWHEPSession, on the
//  far side of the pure-C bridge. This file never sees a libdatachannel type.
//
//  Step 2 succeeded when the transport connected. Step 3a adds the receive side, and it all
//  lives on the far side of the bridge: ManifoldWHEPSession attaches an RTP handler to the
//  recvonly video track and runs an RFC 6184 depacketizer over it, logging NAL counts under
//  `[WHEP-RTP]`. This file only starts it, and prints the totals on the way out.
//
//  Step 3a succeeds when those counts look like real H.264 — SPS/PPS/IDR present, slices
//  flowing, reassembly errors at zero.
//
//  Step 3b adds LiveVideoDecoder: access units arrive on the session's decode queue and go
//  through VideoToolbox to CVPixelBuffers, counted under `[WHEP-DECODE]`. Success is that
//  counter tracking the stream rate at the right dimensions — plus ⌃⌥⇧E, which writes one
//  decoded frame to a PNG so "decoding" can be checked against actual pixels.
//
//  Step 4 puts it on screen. WHEPFrameRouter takes each decoded frame, promotes it into the
//  renderer's 10-bit domain, maps its RTP sender timestamp through LiveClock, and enqueues it
//  on the same MetalVideoRenderer the file and NDI paths feed. This file's part is only the
//  wiring and the lifecycle: install the route before the answer (RTP can arrive the instant
//  DTLS completes), release it before the decoder is torn down. Success is live pixels.
//

import Combine
import CoreMedia       // CMTimeGetSeconds
import Foundation
import QuartzCore      // CACurrentMediaTime — the monotonic host clock the media watchdog measures on
import PrivacyRedaction // LogRedaction — the selected ICE pair's addresses are withheld (privacy P1)
import LiveConnectionWatch // ServerRefusal — a refused offer in Manifold's words first (0.9.6 naming item 28)

final class WHEPClient: ObservableObject {

    static let shared = WHEPClient()
    private init() {}

    /// Published connection state — the WHEP analog of NDIService.isConnected, and the only
    /// cross-module signal that WHEP is a live source. ContentView folds it into `hasSource` so the
    /// empty-state overlay hides while
    /// WHEP drives the shared renderer, exactly as it does for NDI. Set true when WHEP takes the
    /// display in connect(); cleared by disconnect() and by any spontaneous transport
    /// failure/close, so it cannot stick true. Main-thread only — connect()/disconnect() assert
    /// main and the pc-state callback is delivered on main, which is what @Published requires.
    @Published private(set) var isConnected = false

    /// A connect is in flight: set when this client dials, cleared when its transport is up (DTLS: the pc state reaches `.connected`) or the attempt
    /// ends (every failure ends in `disconnect()`, which clears it). The antenna pulses and its tooltip reads "Connecting
    /// to <name>…" while it is set (docs/BUGS.md, 0.9.6 UI polish item 30; `ConnectingText`). Main thread only.
    @Published private(set) var isConnecting = false

    /// User-facing connection error, published so the UI can surface a failed connect without the
    /// user reading the Xcode log. Carries the SERVER'S OWN message where there is one (e.g.
    /// Cloudflare's "Live broadcast not started yet" on a 409 — it tells the user the fix), else a
    /// clear generic. REDACTION HOLDS: it never contains the full URL (host at most), the same rule
    /// the logs follow. Set at each failure site on the main thread BEFORE teardown; cleared at the
    /// start of a fresh connect() and on a successful `.connected`. disconnect() does NOT touch it,
    /// so a failure that ends in disconnect() leaves the message standing for the UI to show.
    @Published private(set) var lastError: String?

    /// Dismiss a shown connection error (the banner's close button).
    func clearError() { lastError = nil }

    /// What the renderer has been told about the stream's colour (`StreamColorimetry`, §6.9 Stage SPS),
    /// with the user's override applied (Stage C). Undeclared from activation until the first SPS,
    /// which is what activation states; nil while nothing is streaming. Written on main by
    /// `WHEPFrameRouter`. The Color control reads it, for its face and its "Stream" line; the scopes
    /// read the renderer (`ScopeColorFeed`).
    @Published private(set) var colorimetry: StreamColorimetry?
    func noteColorimetry(_ colorimetry: StreamColorimetry?) {
        dispatchPrecondition(condition: .onQueue(.main))
        if self.colorimetry != colorimetry { self.colorimetry = colorimetry }
    }

    // MARK: - State

    private var session: ManifoldWHEPSession?
    private var resourceURL: URL?      // WHEP resource from the Location header, for DELETE
    private var startedAt: Date?

    /// Step 3b. Owned here, but touched ONLY on `session.decodeQueue` — see LiveVideoDecoder's
    /// threading note. The two exceptions (`snapshot`, `requestStillExport`) are locked.
    private var decoder: LiveVideoDecoder?

    /// The HEVC decoder of a connection that offered H.265, until the first video packet decides the codec:
    /// then it becomes `decoder`, or is dropped. Always nil without `MANIFOLD_WHEP_HEVC=1`.
    private var hevcDecoder: LiveVideoDecoder?

    /// ⚠️ HEVC OVER WHEP IS NOT RELEASED: `MANIFOLD_WHEP_HEVC=1` in the launch environment turns the offer on, until
    /// Stage 4 of docs/HEVC_WHEP_PLAN.md. Without it the offer and the H.264 path are what they always were.
    #if DEBUG
    private static let offersHEVC = ProcessInfo.processInfo.environment["MANIFOLD_WHEP_HEVC"] == "1"
    #else
    private static let offersHEVC = false
    #endif

    /// RTP-timestamp unwrapping, which is WHEP's problem and not the decoder's — see
    /// RTPTimestampUnwrapper. Built fresh in `connect()` and released in `disconnect()`, so the
    /// instance's lifetime IS the connection's and there is no separate reset to forget. Like
    /// `decoder`, owned here but touched only on `session.decodeQueue`, from the
    /// `onVideoAccessUnit` closure below.
    private var rtpUnwrapper: RTPTimestampUnwrapper?

    private var decodeStatsTimer: Timer?
    private var previousDecodeStats = LiveVideoDecoder.Stats()
    private var decodeStatsTicks = 0
    private var keyframeRequests = 0

    /// Bounded backstop for a stuck `.disconnected`. WebRTC treats `.disconnected` as transient and
    /// normally recovers to `.connected` within a second or two, so we do NOT tear down on it. But
    /// we have not observed that libdatachannel always escalates a genuinely dead link to `.failed`,
    /// and if it doesn't, `isConnected` would stay true over a frozen picture with no way back to the
    /// empty state. If the connection sits disconnected past this window without recovering, we treat
    /// it as failed ourselves. Main-thread only, cancelled on recovery and on any teardown.
    private static let disconnectRecoveryWindow: TimeInterval = 10
    private var disconnectBackstop: DispatchWorkItem?

    /// Media-stall watchdog window — a DIFFERENT fault from the transport backstop above. Here the
    /// link is healthy — ICE connected, DTLS up — but the publisher (OBS, a DC Color Live session)
    /// stopped and Cloudflare's SFU holds the subscriber session open carrying no media. Nothing
    /// fires (.closed/.failed/.disconnected all stay silent, so the 10s backstop never arms either),
    /// so without this the picture freezes on its last frame with isConnected stuck true and ⌃⌥H
    /// dead (connect() guards on session == nil). LONGER than disconnectRecoveryWindow (10s) on
    /// purpose: it must tolerate what a healthy transport legitimately does — an encoder stall, a
    /// long scene change, a brief source gap — none of which are a dead session. The transport
    /// backstop grants no such tolerance because it does not need to: a link sitting .disconnected
    /// for 10s is simply failed. Measured from the last DECODED frame — see logDecodeStatsTick.
    private static let mediaStallWindow: TimeInterval = 15
    /// Watchdog state, main-thread only (it runs on the decode-stats timer): the framesDecoded count
    /// at, and the monotonic host time of, the last tick that saw the count advance. Armed lazily on
    /// the first frame (framesDecoded > 0); reset in startDecodeStatsTimer for the next connection.
    private var mediaWatchdogLastFrames = 0
    private var mediaWatchdogSinceHost: CFTimeInterval = 0

    private func elapsed() -> String {
        guard let startedAt else { return "?" }
        return String(format: "%.2fs", Date().timeIntervalSince(startedAt))
    }

    // MARK: - Connect

    /// Connect to a WHEP endpoint. The URL is supplied by the caller (a saved bookmark or the paste
    /// field) — never sourced internally: the old ~/.manifold-whep-config dotfile and the
    /// MANIFOLD_WHEP_URL/STUN environment variables are gone, so a shipping app reads no connection
    /// backdoor from the user's home directory.
    /// ⚠️ REACHABLE ONLY THROUGH `LiveSource.connectWeb` — the `Arbitration` argument cannot be
    /// constructed outside LiveSource.swift, so no other call site compiles. Any live NDI or SRT
    /// source has been retired by the time this runs.
    func connect(to url: URL, arbitratedBy _: LiveSource.Arbitration) {
        dispatchPrecondition(condition: .onQueue(.main))

        // WEB→WEB IS STILL A REFUSAL, and deliberately unchanged by the arbitration pass:
        // `connectWeb` passes `except: .web`, so a live WHEP session reaches this guard intact and
        // a second connect refuses. SRT's equivalent refusal was removed because its teardown can be
        // JOINED (see SRTClient.disconnect's ORDER note) and a swap is therefore definable; WHEP's
        // cannot be, so making this a swap is a change to WHEP's own lifecycle and belongs with that
        // work, not with this one. Named here so the asymmetry is visible rather than looking like
        // an oversight.
        //
        // BUT IT REFUSES VISIBLY. It used to return after an NSLog, so from the user's side picking
        // a second bookmark did nothing whatsoever: no picture change, no message, no sign the click
        // had registered — indistinguishable from a bug, and unlike SRT's old refusal this pair is
        // reachable in RELEASE, from the shipping bookmark menu. The message is cleared by the user
        // dismissing the banner, by another attempt, or by the banner's own 9 s auto-hide
        // (`ContentView.connectErrorBanner`; corrected 0.9.6, this said it stood until dismissed).
        // Nothing clears `lastError` on the strength of the
        // EXISTING stream continuing to play, because that stream is the reason for the message,
        // not evidence against it.
        guard session == nil else {
            NSLog("[WHEP] a session is already running — disconnect it first")
            lastError = "A web stream is already connected — disconnect it before connecting another."
            return
        }
        lastError = nil   // fresh attempt — clear any error banner from a previous try
        // Defensive last gate before the network: the store already validated scheme + host, but
        // connect must not trust that, and must never be handed an srt:// / .m3u8 URL to dial.
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host != nil else {
            NSLog("[WHEP] refusing to connect — not an http(s) stream URL")
            lastError = "That isn’t a web stream URL. Check the address: it starts with http:// or https://."
            return
        }

        startedAt = Date()
        NSLog("[WHEP] ───── connecting: receive RTP + depacketize to NALs ─────")
        // Host only. The path carries the stream key and must never reach a log.
        NSLog("[WHEP] endpoint host %@ (path withheld — it carries the stream key)", url.host ?? "?")

        var createError: NSString?
        // No client STUN: a WHEP server returns its own candidates in the answer, and host
        // candidates plus those are enough on the networks this targets. (The per-config STUN
        // override went away with the dotfile; if ICE ever needs it, it becomes a per-bookmark
        // field, not a home-directory backdoor.)
        guard let session = ManifoldWHEPSession(stunServer: nil, offersHEVC: Self.offersHEVC, error: &createError) else {
            NSLog("[WHEP] FAILED at PeerConnection create: %@", createError ?? "unknown")
            lastError = "Couldn’t start the connection. Connect again; if it keeps happening, quit and reopen Manifold."
            return
        }
        self.session = session

        // ── Step 3b: the decoder, wired before the answer is applied ────────────────────
        //
        // Ordering is not incidental: `onVideoAccessUnit` must be in place before
        // setRemoteAnswer, because RTP can start arriving the instant DTLS completes, and an
        // access unit delivered with no handler installed is simply dropped on the floor.
        // `[WHEP-DECODE]`, matching the prefix this file's own 1 Hz stats line already uses —
        // the decoder's lines and the client's must sort together under one grep.
        let decoder = LiveVideoDecoder(logTag: "WHEP-DECODE")
        self.decoder = decoder
        // Fresh per connection: the previous stream's wrap accumulator and origin must not
        // carry over into this one.
        let unwrapper = RTPTimestampUnwrapper()
        self.rtpUnwrapper = unwrapper
        // The block runs on session.decodeQueue — already off libdatachannel's thread. It
        // captures the decoder and the unwrapper strongly so a frame in flight at teardown
        // still has both. This is also the only site that advances the unwrapper: once per
        // access unit, in arrival order, on one thread, which is exactly what its state needs.
        let deadline = RepairDeadline(unwrapper: unwrapper)
        session.timeLeftForFrame = { deadline.nanosecondsLeft(rtpTimestamp: $0) }
        session.onVideoAccessUnit = { avcc, sps, pps, parameterSetsChanged, keyframe, rtpTimestamp in
            let started = CACurrentMediaTime()
            defer { deadline.noteDecode(seconds: CACurrentMediaTime() - started) }
            // RUNG 1 of the frame-rate ladder, BEFORE the decode: the SPS the depacketizer just
            // extracted may carry the encoder's declared cadence in its VUI. Only on a parameter-set
            // change, so this is a handful of bit reads per keyframe interval, not per frame. The
            // router latches the first valid answer and ignores the rest.
            //
            // Same thread and same order as the decode below — the closure runs on
            // `session.decodeQueue`, serially, which is the isolation the router's rate state wants.
            if parameterSetsChanged, let sps, sps.count > 0 {
                WHEPFrameRouter.shared.noteParameterSets(sps: sps)
                WHEPFrameRouter.shared.noteH264Format(sps: sps)
            }
            decoder.decode(accessUnit: avcc,
                           sps: sps,
                           pps: pps,
                           parameterSetsChanged: parameterSetsChanged,
                           keyframe: keyframe,
                           pts: unwrapper.unwrap(rtpTimestamp),
                           // RTP carries no decode timestamp for H.264 — every access unit is
                           // handed over in decode order with nothing to say about display
                           // order. `.invalid` is CoreMedia's word for exactly that, and is
                           // what this path has always sent.
                           dts: .invalid)
        }
        if Self.offersHEVC { wireHEVC(session: session, unwrapper: unwrapper, deadline: deadline) }
        // The Chroma line's note, and the banner for a picture carried below its source's chroma (the native-chroma
        // rule). Only one of the two decoders ever has a session.
        WHEPFrameRouter.shared.usingHardwareDecoder = { [weak decoder, weak hevc = hevcDecoder] in
            decoder?.usingHardwareDecoder ?? hevc?.usingHardwareDecoder
        }
        WHEPFrameRouter.shared.onChromaFallback = { [weak self, weak session] banner in
            DispatchQueue.main.async {
                guard let self, let session, self.session === session else { return }
                self.lastError = banner
            }
        }
        // ── Step 4: decoded frames → the display ────────────────────────────────────────
        //
        // Also wired BEFORE the answer, and activated before it too (below), for the same
        // reason the decoder is: with no clock installed, `deliver` counts the frame and
        // drops it, so a frame racing the handshake would be lost rather than displayed.
        // `pts` is the sender timeline — the unwrapped RTP 90 kHz clock (see deliver).
        decoder.onDecodedFrame = { pixelBuffer, pts in
            WHEPFrameRouter.shared.deliver(pixelBuffer, pts: pts)
        }
        // What each new SPS declares about colour (§6.9 Stage SPS). On session.decodeQueue, before
        // the access unit carrying the SPS is decoded, so the router tags the frames that follow
        // with it.
        decoder.onSPSColor = { sps, fullRange in
            WHEPFrameRouter.shared.noteSPSColor(sps, asksFullRange: fullRange)
        }
        // An 8-bit 4:2:0 stream whose 420v request came back as something else (the decoder's `onEightBitFallback`):
        // the banner, once, and the stream plays on, as SRT's chroma fallback does. Main for the published state,
        // and only while this decoder is still the connection's.
        decoder.onEightBitFallback = { [weak self, weak decoder] banner in
            DispatchQueue.main.async {
                guard let self, let decoder, self.decoder === decoder else { return }
                self.lastError = banner
            }
        }
        // The decoder fires this on session.decodeQueue when it needs an IDR it does not have:
        // no format description yet, the startup keyframe gate still closed, or — the case this
        // wiring is really for — a mid-stream decode failure that just re-armed that gate
        // (LiveVideoDecoder.handleDecoded, Surface 2). HOP TO MAIN: requestKeyframe and the
        // bridge's _closed/_videoTrack lifecycle are main-thread state (see requestKeyframe's
        // assert), and routing every PLI through main is what lets the shared throttle there
        // stay lock-free. The gate means this fires about once per freeze, not once per frame,
        // so the async hop is free; the throttle collapses any overlap with the two stats-timer
        // triggers, so it never double-requests. Weak self: if the client is gone, so is the
        // need for a keyframe.
        decoder.onNeedsKeyframe = { [weak self] in
            DispatchQueue.main.async {
                _ = self?.session?.requestKeyframe()
            }
        }
        if let hevcDecoder {
            hevcDecoder.onDecodedFrame  = decoder.onDecodedFrame
            hevcDecoder.onSPSColor      = decoder.onSPSColor
            hevcDecoder.onNeedsKeyframe = decoder.onNeedsKeyframe
        }
        // WHEP takes the display, retiring whatever else is driving it. Mirrors NDI's
        // takeover; for this first-light there is no source-switching UI, so connecting
        // WHEP simply shows WHEP.
        WHEPFrameRouter.shared.activate()
        // WHEP now owns the renderer (activate() stopped any loaded file via onWillActivateStream):
        // from here it IS the active source. Publish that BEFORE the async handshake below, or the
        // empty state would flash over the black takeover screen until DTLS comes up. Cleared on
        // every teardown/failure path — see disconnect() and onConnectionState.
        isConnected = true
        isConnecting = true
        startDecodeStatsTimer()

        session.onIceState = { [weak self] state, name in
            guard let self else { return }
            NSLog("[WHEP] ICE state → %@  (+%@)", name, self.elapsed())
            if state == .connected || state == .completed {
                // Both candidates' addresses are withheld (privacy P1); their types, transport and
                // ports — what this line is for — are kept.
                let pair = self.session?.selectedCandidatePair() ?? "pair unavailable"
                NSLog("[WHEP] ICE %@ — selected pair: %@", name, LogRedaction.withholdingIPAddresses(pair))
            } else if state == .failed {
                NSLog("[WHEP] FAILED at ICE — no working candidate pair.")
                NSLog("[WHEP]   On a NAT'd network the host candidates plus the server's answer found no route.")
                self.lastError = "Couldn’t find a network route to the stream (it may be behind a firewall). Check your network and firewall, then connect again."
            }
        }

        session.onConnectionState = { [weak self] state, name in
            guard let self else { return }
            NSLog("[WHEP] pc state → %@  (+%@)", name, self.elapsed())
            switch state {
            case .connected:
                // DTLS is up — step 2's success condition, and step 3a's starting gun: RTP
                // begins flowing into the depacketizer the moment SRTP keys are derived.
                // Recovery (including .disconnected→.connected) — stand down the stuck-disconnect backstop.
                self.cancelDisconnectBackstop()
                self.isConnecting = false
                self.lastError = nil   // success — clear any error from an earlier attempt
                NSLog("[WHEP] connected — ICE + DTLS established in %@. Transport is up.", self.elapsed())
                NSLog("[WHEP] watching for RTP — the [WHEP-RTP] lines below are step 3a's checkpoint")
                NSLog("[WHEP] (still no decode and no picture: NALs are built and counted, then dropped)")
            case .failed:
                NSLog("[WHEP] FAILED at DTLS/transport.")
                // Keep a more specific ICE message if one was already set (ICE .failed fires first in
                // that cascade); otherwise a clear generic.
                self.lastError = self.lastError ?? "The connection to the stream failed. Check your network, then connect again."
                // A spontaneous transport failure does not route through disconnect() on its own,
                // so the source flag would stick true. Tear down: clears isConnected, releases the
                // display, and frees the session so ⌃⌥H can retry (connect() guards on session==nil).
                // disconnect() also cancels the backstop below.
                self.disconnect()
            case .disconnected:
                // Transient — may still recover to .connected, so we do NOT tear down here (that would
                // kill sessions that recover) and leave the source live so a brief blip does not flash
                // the empty state. But arm a BOUNDED backstop: if it never recovers and never escalates
                // to .failed, treat it as failed after disconnectRecoveryWindow so isConnected cannot
                // stay true over a dead picture.
                self.scheduleDisconnectBackstop()
            case .closed:
                // Far-side close (our own teardown nils these callbacks first, so this only arrives
                // from the peer — the server ended the stream, the resource expired, and so on).
                // Route it through the SAME teardown .failed uses, NOT a bare `isConnected = false`:
                // that alone left the last decoded frame frozen on screen (clearToBlack, in
                // deactivate(), never ran) AND leaked the session, so the next ⌃⌥H could not reconnect
                // (connect() guards on session == nil). disconnect() clears the flag, wipes the
                // picture, frees the session, and stands down the backstop — and is idempotent, so a
                // teardown that has already run makes this a no-op.
                self.disconnect()
            default:
                break
            }
        }

        NSLog("[WHEP] building recvonly offer, gathering ICE candidates (non-trickle)…")
        session.generateRecvOnlyOffer(withTimeout: 15) { [weak self] offerSDP, error in
            guard let self else { return }
            guard let offerSDP else {
                NSLog("[WHEP] FAILED at offer/gathering: %@", error ?? "unknown")
                self.lastError = "Couldn’t set up the connection (no network route). Check your network connection, then connect again."
                self.disconnect()
                return
            }
            let candidates = offerSDP.components(separatedBy: "a=candidate").count - 1
            NSLog("[WHEP] offer ready — %d bytes, %d candidate line(s), gathering took %@",
                  offerSDP.utf8.count, candidates, self.elapsed())
            if candidates == 0 {
                NSLog("[WHEP] WARNING: offer has zero candidates; the connection will not come up")
            }
            Task { await self.postOffer(offerSDP, to: url) }
        }
    }

    // MARK: - HEVC (MANIFOLD_WHEP_HEVC=1)

    /// The HEVC half of a connection, beside the H.264 one and wired before the answer for the same reason. Exactly one
    /// of the two receives access units; which one is the first video packet's to say (`onVideoCodec`).
    private func wireHEVC(session: ManifoldWHEPSession, unwrapper: RTPTimestampUnwrapper, deadline: RepairDeadline) {
        let decoder = LiveVideoDecoder(logTag: "WHEP-DECODE", codec: .hevc, feedsAfterFailure: true)
        hevcDecoder = decoder

        session.onVideoCodec = { [weak self] codec in
            // MAIN. The stats line, the watchdog and the PLI backstop read `decoder`.
            guard let self else { return }
            if codec == .HEVC { self.decoder = self.hevcDecoder }
            self.hevcDecoder = nil
        }

        // Main, once: the banner, then the teardown, as SRT refuses (`SRTClient.handleFormatRefused`).
        let refuse: (String) -> Void = { [weak self, weak session] banner in
            DispatchQueue.main.async {
                guard let self, let session, self.session === session else { return }
                self.lastError = banner
                self.disconnect()
            }
        }

        // Decode-queue state, owned by the closure below: its lifetime is the connection's.
        var checkedSPS: Data?
        var refused = false
        session.onHEVCAccessUnit = { accessUnit in
            guard !refused else { return }
            let started = CACurrentMediaTime()
            defer { deadline.noteDecode(seconds: CACurrentMediaTime() - started) }
            // THE GATE FIRST: nothing decodes under an SPS it has not passed.
            if let sps = accessUnit.sps, sps != checkedSPS {
                checkedSPS = sps
                if let banner = WHEPFrameRouter.shared.admitHEVC(sps: sps) {
                    refused = true
                    refuse(banner)
                    return
                }
            }
            if accessUnit.parameterSetsChanged, let sps = accessUnit.sps {
                WHEPFrameRouter.shared.noteHEVCTiming(sps: sps, vps: accessUnit.vps)
            }
            WHEPFrameRouter.shared.noteHDR10SEI(accessUnit.hdr10SEI)
            decoder.decode(accessUnit: accessUnit.data,
                           sps: accessUnit.sps,
                           pps: accessUnit.ppsList.first,
                           parameterSetsChanged: accessUnit.parameterSetsChanged,
                           keyframe: accessUnit.keyframe,
                           pts: unwrapper.unwrap(accessUnit.rtpTimestamp),
                           dts: .invalid,   // as H.264's: RTP carries no decode time, and the gate refuses reordering
                           vps: accessUnit.vps,
                           morePPS: Array(accessUnit.ppsList.dropFirst()),
                           randomAccessType: accessUnit.randomAccessType,
                           rasl: accessUnit.rasl)
        }
        // This Mac cannot decode what the gate let through (SRT's refusal, and its words).
        decoder.onUndecodable = { why in
            NSLog("[WHEP] refusing the HEVC stream: %@", why)
            refuse("This Mac’s VideoToolbox can’t decode that HEVC stream, and Manifold has no other decoder "
                   + "for it. Set the sender to H.264, then connect again.")
        }
    }

    // MARK: - Decode instrumentation (step 3b's checkpoint)

    /// Arms a one-shot PNG of the next decoded frame (⌃⌥⇧E). The counter proves NALs became
    /// frames; this proves the frames are a picture.
    func exportNextDecodedFrame() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let decoder else {
            NSLog("[WHEP-DECODE] no session — ⌃⌥H to connect first")
            return
        }
        decoder.requestStillExport()
    }

    // MARK: - Stuck-disconnect backstop (main thread only)

    /// Arm (or re-arm) the bounded `.disconnected` backstop. Cancels any prior one first, so the
    /// window is measured from the most recent `.disconnected`. Fires at most once; the `guard`
    /// makes it a no-op if it was cancelled out from under a firing that had already begun.
    private func scheduleDisconnectBackstop() {
        dispatchPrecondition(condition: .onQueue(.main))
        cancelDisconnectBackstop()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.disconnectBackstop != nil else { return }
            self.disconnectBackstop = nil
            NSLog("[WHEP] disconnected for %.0fs without recovery — treating as failed",
                  Self.disconnectRecoveryWindow)
            self.disconnect()   // same teardown .failed runs; clears isConnected, frees the session
        }
        disconnectBackstop = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.disconnectRecoveryWindow, execute: work)
    }

    /// The measured round trip to the media edge, and its provenance — nil when no session is up.
    ///
    /// ⚠️ THE ONE NUMBER THAT MAKES TWO EXPORTS COMPARABLE, which is why it is surfaced here and
    /// printed at the top of the diagnostics network section rather than left inside the
    /// [WHEP-RTP] stats line. Every recovery and cushion figure in this app is a multiple of it.
    var roundTripSummary: String? { session?.roundTripSummary() }

    /// Whether asking for lost packets recovered anything that would not have arrived anyway.
    /// See `ManifoldWHEPDescribeNackBenefit` — this is a controlled comparison, not a count.
    var nackBenefitSummary: String? { session?.nackBenefitSummary() }

    /// Arrival-latency histograms, asked vs never-asked, unfiltered by any attribution floor.
    var arrivalLatencySummary: String? { session?.arrivalLatencySummary() }

    /// Stand the backstop down. Safe to call when none is armed. Called on recovery to `.connected`,
    /// on `.closed`, and from disconnect() — so a fire cannot happen after teardown has run.
    private func cancelDisconnectBackstop() {
        disconnectBackstop?.cancel()
        disconnectBackstop = nil
    }

    private func startDecodeStatsTimer() {
        decodeStatsTimer?.invalidate()
        previousDecodeStats = LiveVideoDecoder.Stats()
        decodeStatsTicks = 0
        keyframeRequests = 0
        // Disarm the media watchdog for the fresh connection — it re-arms on this stream's first
        // frame, not here (see logDecodeStatsTick).
        mediaWatchdogLastFrames = 0
        mediaWatchdogSinceHost = 0
        decodeStatsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.logDecodeStatsTick()
        }
    }

    private func logDecodeStatsTick() {
        guard let decoder else { return }
        let now = decoder.snapshot()
        let was = previousDecodeStats
        previousDecodeStats = now
        decodeStatsTicks += 1

        // ── MEDIA-STALL WATCHDOG ─────────────────────────────────────────────────────────────
        // Runs BEFORE the AU guard below on purpose: a media stall means NO access units are
        // arriving, so that guard's early return would skip this exact case on every tick.
        //
        // Signal is framesDecoded — the single monotonic counter EVERY decoded frame increments
        // (LiveVideoDecoder.handleDecoded, 1:1 with the onDecodedFrame that reaches the screen),
        // read here through the same locked snapshot the stats already take: no per-frame work, no
        // new cross-thread field. ARMS ONLY once framesDecoded > 0 — the first frame — so a
        // connection that never delivers one is left to the startup path (PLI retries, preIDR
        // gating), not killed here. Stamped whenever the count advances; if it sits still for
        // mediaStallWindow while armed, tear down through the SAME disconnect() every other path
        // uses — which also invalidates THIS timer (safe from inside its own callback), so the
        // watchdog cannot fire again or twice, and cancels the .disconnected backstop for free.
        if now.framesDecoded > 0 {
            if now.framesDecoded > mediaWatchdogLastFrames {
                mediaWatchdogLastFrames = now.framesDecoded
                mediaWatchdogSinceHost = CACurrentMediaTime()
            } else if CACurrentMediaTime() - mediaWatchdogSinceHost >= Self.mediaStallWindow {
                NSLog("[WHEP] no media for %.0fs on a healthy transport — publisher likely stopped; tearing down",
                      Self.mediaStallWindow)
                lastError = "The stream stopped sending video (the broadcaster may have ended it). Connect again when the broadcast is back."
                disconnect()
                return
            }
        }

        // Nothing arriving at all: no PLI to send, and the diagnostics below have nothing to report.
        // Total silence is the media watchdog's job (handled above). This guard ALSO gates the PLI
        // backstop, which is correct — there is nothing to decode when no AUs are arriving. SHIPPING.
        guard now.accessUnitsReceived > was.accessUnitsReceived else { return }

        let decoded = now.framesDecoded - was.framesDecoded

        // ── STARTUP/RECOVERY PLI BACKSTOP (LOAD-BEARING — ships in Release) ──────────────────────
        // Access units are arriving but nothing is decoding — no format description yet, or the
        // keyframe gate is closed. Ask for an IDR, throttled to every other tick. Pulled OUT of the
        // diagnostic logging below so it is unmistakably on the shipping path; only its log line is
        // telemetry. The decoder/bridge request PLIs on their own too; this covers a keyframe that
        // was rejected or arrived before the format description, via the SAME throttle in
        // requestKeyframe (so within 250 ms of the decoder's own request it is simply suppressed).
        if decoded == 0, (!now.haveFormatDescription || now.awaitingKeyframe), decodeStatsTicks % 2 == 0 {
            if session?.requestKeyframe() == true {
                #if DEBUG || MANIFOLD_TELEMETRY
                keyframeRequests += 1
                NSLog("[WHEP-DECODE]   PLI request %d sent (backstop)", keyframeRequests)
                #endif
            }
        }

        // ── DIAGNOSTIC DECODE STATS (telemetry-only) ─────────────────────────────────────────────
        #if DEBUG || MANIFOLD_TELEMETRY
        // The per-second line: MANIFOLD_LIVE_VERBOSE=1 only (test-hook batch B). The lines below it are events.
        if LiveLogGates.verbose {
            let accessUnits = now.accessUnitsReceived - was.accessUnitsReceived
            NSLog("""
                  [WHEP-DECODE] +%ds  decoded=%d/s (total=%d)  %dx%d %@  |  AUs=%d/s  \
                  dropped: preIDR=%d noFmt=%d sbFail=%d  |  errors=%d  |  PLI: sent=%d suppressed=%d
                  """,
                  decodeStatsTicks, decoded, now.framesDecoded,
                  now.width, now.height, LiveVideoDecoder.formatName(now.pixelFormat),
                  accessUnits,
                  now.droppedAwaitingKeyframe - was.droppedAwaitingKeyframe,
                  now.droppedNoFormatDescription - was.droppedNoFormatDescription,
                  now.sampleBufferFailures - was.sampleBufferFailures,
                  now.decodeErrors - was.decodeErrors,
                  now.keyframeRequests - was.keyframeRequests,
                  now.keyframeRequestsSuppressed - was.keyframeRequestsSuppressed)
        }

        if now.decodeErrors > was.decodeErrors {
            NSLog("[WHEP-DECODE]   last decode error: %d", now.lastDecodeError)
        }

        // Access units arriving but nothing decoding — name the cause the PLI above is chasing.
        if decoded == 0 {
            if !now.haveFormatDescription {
                NSLog("[WHEP-DECODE]   waiting for SPS/PPS — no format description yet")
            } else if now.awaitingKeyframe {
                NSLog("[WHEP-DECODE]   waiting for keyframe — slices dropped until the next IDR")
            }
        }
        #endif
    }

    // MARK: - Signalling (WHEP: POST offer → 201 + answer)

    private func postOffer(_ offer: String, to endpoint: URL) async {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/sdp", forHTTPHeaderField: "Content-Type")
        request.setValue("application/sdp", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15
        request.httpBody = Data(offer.utf8)

        NSLog("[WHEP] POSTing offer (%d bytes)…", request.httpBody?.count ?? 0)
        // ⚠️ TIMED FOR THE ATTRIBUTION FLOOR, NOT FOR THE PROGRESS LOG. This is the only round
        // trip on this path that Manifold can actually measure: a recvonly WebRTC receiver gets
        // no RTT from RTCP (RFC 3550's DLSR arithmetic runs sender→receiver, so SR/RR tells the
        // SENDER our RTT and tells us nothing), and libdatachannel's PeerConnection::rtt() is the
        // SCTP association's RTT — we create no data channel, so it is always nil here. See
        // DataChannelBridge's setMeasuredSignallingRoundTripMs for what is done with it.
        let postStarted = DispatchTime.now()

        let data: Data, response: URLResponse
        do {
            (data, response) = try await PrivateURLSession.shared.data(for: request)
        } catch {
            NSLog("[WHEP] FAILED at POST — %@", error.localizedDescription)
            let host = endpoint.host ?? "the stream server"
            await MainActor.run { self.lastError = "Couldn’t reach \(host). Check that the stream server is running and the address is right, then connect again."; self.disconnect() }
            return
        }

        guard let http = response as? HTTPURLResponse else {
            NSLog("[WHEP] FAILED at POST — non-HTTP response")
            await MainActor.run {
                self.lastError = "The stream server gave an unexpected response. Check that the address is the stream’s playback address, then connect again."
                self.disconnect()
            }
            return
        }
        let postRoundTripMs = Double(DispatchTime.now().uptimeNanoseconds - postStarted.uptimeNanoseconds) / 1_000_000
        NSLog("[WHEP] HTTP %d — %d bytes back (+%@, POST round trip %.1f ms)",
              http.statusCode, data.count, elapsed(), postRoundTripMs)
        session?.setMeasuredSignallingRoundTripMs(postRoundTripMs)

        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? "<binary>"
            NSLog("[WHEP] FAILED at POST — HTTP %d: %@", http.statusCode, String(body.prefix(500)))
            // MANIFOLD'S SENTENCE FIRST, THEN THE SERVER'S WORDS, QUOTED AND SHORTENED (0.9.6 naming item 28,
            // `ServerRefusal`). The body used to BE the banner, so its wording changed with the server; it is still
            // quoted where it says something useful (a 409's "Live broadcast not started yet" tells the user the fix).
            let message = ServerRefusal.message(status: http.statusCode, body: body)
            await MainActor.run { self.lastError = message; self.disconnect() }
            return
        }
        // WHEP specifies 201 Created. Accept any 2xx carrying an SDP body rather than being
        // stricter than the servers are — but say so, because a non-201 is worth noticing.
        if http.statusCode != 201 {
            NSLog("[WHEP] note: WHEP specifies 201 Created; this server returned %d — continuing",
                  http.statusCode)
        }

        // The WHEP resource, for DELETE at teardown. Relative URLs are legal here.
        if let location = http.value(forHTTPHeaderField: "Location"),
           let resolved = URL(string: location, relativeTo: endpoint)?.absoluteURL {
            await MainActor.run { self.resourceURL = resolved }
            NSLog("[WHEP] resource Location received (will DELETE on teardown)")
        } else {
            NSLog("[WHEP] note: no Location header — cannot DELETE the session on teardown")
        }

        guard let answer = String(data: data, encoding: .utf8), answer.contains("v=0") else {
            NSLog("[WHEP] FAILED at answer — body is not SDP (%d bytes)", data.count)
            await MainActor.run {
                self.lastError = "The stream server’s response wasn’t a valid stream. Check that the address is the stream’s playback address, then connect again."
                self.disconnect()
            }
            return
        }
        NSLog("[WHEP] answer SDP received — %d bytes", answer.utf8.count)

        // ── WHAT THE SERVER ACTUALLY AGREED TO ──────────────────────────────────────────
        //
        // Only the codec and feedback lines, deliberately: an SDP answer also carries
        // `a=ice-ufrag`, `a=ice-pwd` and DTLS fingerprints, and a diagnostics export is a file
        // users attach to emails. `a=rtpmap:` and `a=rtcp-fb:` carry no secrets and are bounded
        // at a few hundred bytes.
        //
        // This exists because "does the server accept nack?" gates any retransmission work and
        // was previously unanswerable from an export — we logged the answer's BYTE COUNT and
        // nothing else. An `a=rtcp-fb:<pt> nack` line here means the server agreed to
        // retransmit on request; its ABSENCE means a receive-side NACK requester would be
        // wasted effort no matter how well written.
        // ⚠️ `components(separatedBy: .newlines)` AND NOT `split(separator: "\n")`.
        //
        // SDP is CRLF-delimited (RFC 4566 §5), and "\r\n" is ONE extended grapheme cluster in
        // Swift — so splitting on the Character "\n" matches nothing and hands back the whole
        // document as a single element. MEASURED: the first version of this logging did exactly
        // that and reported "0 line(s)" against an answer that plainly contained rtpmap and
        // rtcp-fb lines, which was then briefly believed. The Obj-C parser next door
        // (`ManifoldWHEPH264PayloadTypeFromSDP`, componentsSeparatedByString:@"\n") is immune
        // because NSString splits on UTF-16 code units rather than graphemes, which is why
        // payload-type detection kept working while this said the answer was empty.
        let lines = answer.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        // ── THE VIDEO m-SECTION, VERBATIM ───────────────────────────────────────────────
        //
        // Dumped rather than parsed. A parser is a thing that can be wrong about what the
        // server said, and this one was; the raw section can be read directly. ICE credentials
        // and DTLS fingerprints are session-level (above the first m=) or explicitly dropped
        // below, so nothing secret rides along — a diagnostics export is a file users email.
        var videoSection: [String] = []
        var inVideo = false
        for line in lines {
            if line.hasPrefix("m=") { inVideo = line.hasPrefix("m=video") ; if inVideo { videoSection.append(line) }; continue }
            guard inVideo else { continue }
            if line.hasPrefix("a=ice-ufrag") || line.hasPrefix("a=ice-pwd") || line.hasPrefix("a=fingerprint") {
                videoSection.append(String(line.prefix(while: { $0 != ":" })) + ":<redacted>")
                continue
            }
            videoSection.append(line)
        }
        NSLog("[WHEP] answer video m-section, verbatim (%d line(s)):\n  %@",
              videoSection.count, videoSection.joined(separator: "\n  "))

        // ── WHAT THE SERVER AGREED TO, FOR THE PAYLOAD TYPE WE WILL ACTUALLY DECODE ─────
        //
        // Two narrowings, both because a receive-side NACK requester will gate on this line and
        // a line that is confidently wrong is worse than no line:
        //
        //   * SCOPED TO THE VIDEO m-SECTION and to the negotiated H.264 payload type. A bare
        //     `nack` on the VP8 line says nothing about the H.264 stream we are about to
        //     receive, and an answer-wide `contains("nack")` is a plausible way to switch
        //     retransmission on against a server that never agreed to it for our codec.
        //   * TOKEN-EXACT, not substring. `nack pli` also contains "nack", and they are
        //     different agreements: `nack` is per-packet retransmission, `nack pli` is "ask me
        //     for a whole keyframe instead". Only the first makes a requester worth writing.
        let h264PT: String? = videoSection
            .first { $0.hasPrefix("a=rtpmap:") && $0.range(of: " H264/", options: .caseInsensitive) != nil }
            .map { String($0.dropFirst("a=rtpmap:".count).prefix(while: { $0 != " " })) }

        // "a=rtcp-fb:96 nack pli" → (pt: "96", tokens: ["nack", "pli"])
        let feedback: [(pt: String, tokens: [String])] = videoSection
            .filter { $0.hasPrefix("a=rtcp-fb:") }
            .map { line in
                let fields = line.dropFirst("a=rtcp-fb:".count)
                    .split(separator: " ", omittingEmptySubsequences: true).map(String.init)
                return (pt: fields.first ?? "", tokens: Array(fields.dropFirst()))
            }
        // `*` is legal in an rtcp-fb line and means "every payload type in this section".
        let ours = feedback.filter { $0.pt == "*" || $0.pt == h264PT }
        let acceptsNack = ours.contains { $0.tokens == ["nack"] }
        let acceptsPli  = ours.contains { $0.tokens == ["nack", "pli"] }
        NSLog("[WHEP] negotiated feedback for H.264 pt %@: nack(retransmit)=%@  nack pli(keyframe)=%@"
            + "  (%d fb line(s) in the video section, %d of them ours)",
              h264PT ?? "<none>", acceptsNack ? "YES" : "no", acceptsPli ? "YES" : "no",
              feedback.count, ours.count)
        if feedback.isEmpty {
            NSLog("[WHEP] WARNING: no a=rtcp-fb lines parsed from the video m-section at all. PLI is "
                + "known to work against this server, so treat this as a PARSER fault first — read "
                + "the verbatim m-section above rather than trusting the line before this one.")
        }

        await MainActor.run { self.applyAnswer(answer) }
    }

    private func applyAnswer(_ answer: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let session else { return }
        var error: NSString?
        guard session.setRemoteAnswer(answer, error: &error) else {
            NSLog("[WHEP] FAILED at setRemoteDescription: %@", error ?? "unknown")
            lastError = "Couldn’t agree on the stream with the server. Check the address and that the broadcast is live, then connect again."
            disconnect()
            return
        }
        NSLog("[WHEP] answer applied — ICE checks + DTLS handshake now in flight…")

        // ── AUDIO: START IT, OR SAY POSITIVELY THAT THERE IS NONE ─────────────────────────────
        //
        // `audioNegotiated` is decided from the ANSWER (port 0 / a=inactive / section absent all
        // mean no), so this is the first moment the question has a real answer. Both branches are
        // load-bearing: a stream with no audio must reach `liveAudioAbsent` so the meters say
        // "NO AUDIO TRACK" instead of "WAITING FOR AUDIO" forever, and so the track selector reads
        // "No audio" rather than looking broken. Silence with no explanation is the failure mode
        // this whole arc exists to remove.
        if session.audioNegotiated {
            // 2 is what our offer asked for (`opus/48000/2`); the decoder re-establishes the real
            // count from what actually decodes, so a mono sender still meters as mono.
            WHEPFrameRouter.shared.startAudio(channels: 2)
            session.onAudioPacket = { opus, rtpTimestamp, _, _ in
                WHEPFrameRouter.shared.audioReceiver?.receive(opus, rtpTimestamp: rtpTimestamp)
            }
            // Every Sender Report, audio and video, to the session's SR line (step 4e-2,
            // docs/AUDIO_RESAMPLER_DESIGN.md §2.6); its first pair also opens the first anchor's gate
            // (§2.7). Network threads, every SR.
            session.onSenderReport = { report in
                WHEPFrameRouter.shared.liveAudioSenderReport?(report)
            }
            // The answer's CNAMEs, for the fit's one decision-(b) line. Never gates anything.
            WHEPFrameRouter.shared.liveAudioAnswerSDP?(answer)
        } else {
            WHEPFrameRouter.shared.declareNoAudio()
        }
    }

    // MARK: - Teardown

    func disconnect() {
        dispatchPrecondition(condition: .onQueue(.main))
        // Clear the source flag FIRST, before the no-session early-out below, so a redundant
        // disconnect — or one after a connect that failed before a session existed — can never
        // leave `isConnected` stuck true. Stand down the .disconnected backstop in the same breath,
        // so it can never fire after teardown has already run (both are main-thread only).
        isConnected = false
        isConnecting = false
        cancelDisconnectBackstop()
        guard let session else { return }
        NSLog("[WHEP] tearing down (+%@)", elapsed())

        decodeStatsTimer?.invalidate()
        decodeStatsTimer = nil

        // Session totals — diagnostic-only. Read BEFORE close(), which frees the depacketizer they
        // live in (so the read must stay inside this gate, not just the logging).
        #if DEBUG || MANIFOLD_TELEMETRY
        if let summary = session.rtpStatsSummary() {
            NSLog("[WHEP-RTP] session totals: %@", summary)
        } else {
            NSLog("[WHEP-RTP] session totals: no RTP was ever received")
        }
        // MEASUREMENT ONLY — nothing branches on this. Its own line, after the totals, because it
        // is the number that decides whether skipping an incomplete frame needs a remedy at all:
        // a skipped REFERENCE picture silently poisons everything after it, a skipped DISPOSABLE
        // one costs only itself, and which of those this stream produces is a property of the
        // SENDER'S ENCODER rather than of the link. See -referenceCensusSummary.
        if let census = session.referenceCensusSummary() {
            NSLog("[WHEP-RTP] %@", census)
        }
        if let decoder {
            let stats = decoder.snapshot()
            NSLog("""
                  [WHEP-DECODE] session totals: %d access units → %d frames decoded (%dx%d %@) | \
                  dropped: preIDR=%d noFmt=%d sbFail=%d | errors=%d | \
                  PLI sent=%d suppressed=%d | formatDescriptions=%d sessions=%d
                  """,
                  stats.accessUnitsReceived, stats.framesDecoded,
                  stats.width, stats.height, LiveVideoDecoder.formatName(stats.pixelFormat),
                  stats.droppedAwaitingKeyframe, stats.droppedNoFormatDescription,
                  stats.sampleBufferFailures, stats.decodeErrors,
                  stats.keyframeRequests, stats.keyframeRequestsSuppressed,
                  stats.formatDescriptionBuilds, stats.sessionBuilds)
        }
        #endif

        // WHEP teardown is DELETE on the resource. Fire-and-forget: the local side goes away
        // regardless, but a compliant client should not leave the session dangling server-side.
        if let resourceURL {
            var request = URLRequest(url: resourceURL)
            request.httpMethod = "DELETE"
            request.timeoutInterval = 5
            Task {
                if let (_, response) = try? await PrivateURLSession.shared.data(for: request),
                   let http = response as? HTTPURLResponse {
                    NSLog("[WHEP] DELETE resource → HTTP %d", http.statusCode)
                }
            }
        }

        // Release the display FIRST (on main, where we already are): the renderer's clock and
        // depth hook stop pointing at a LiveClock that is about to go away, and the screen is
        // wiped. Frames still in flight on the decode queue then find no clock and are dropped
        // by `deliver`, which is exactly the intended behaviour.
        WHEPFrameRouter.shared.deactivate()

        // ORDER MATTERS. close() clears onVideoAccessUnit, so nothing new reaches the decode
        // queue; the decoder is then torn down ON that queue, which puts it behind every
        // frame already in flight. Invalidating it from here instead would pull a
        // VTDecompressionSession out from under a decode in progress. The router's promote
        // session + pool are decode-queue-owned too, so they are released in the same block,
        // behind the same in-flight frames.
        let decodeQueue = session.decodeQueue
        let decoder = self.decoder, hevcDecoder = self.hevcDecoder
        session.close()
        decodeQueue.async {
            decoder?.invalidate()
            hevcDecoder?.invalidate()
            WHEPFrameRouter.shared.releaseResources()
        }

        self.decoder = nil
        self.hevcDecoder = nil
        // Dropped here rather than reset: the closure holding the last reference dies with
        // the session, so the next connect() starts from a genuinely new accumulator.
        self.rtpUnwrapper = nil
        self.session = nil
        self.resourceURL = nil
        self.startedAt = nil
    }
}

/// How long a frame that is missing a packet can wait for the repair: until it is due on screen, less what a frame has
/// recently taken to get there from the decode queue (docs/HEVC_WHEP_PLAN.md, Stage 3b). One per connection.
private final class RepairDeadline: @unchecked Sendable {
    private let unwrapper: RTPTimestampUnwrapper
    private let lock = NSLock()
    /// The slowest recent frame, fading 2% with each frame since. Until one is measured, 10 ms.
    private var decodeSeconds = 0.010

    init(unwrapper: RTPTimestampUnwrapper) { self.unwrapper = unwrapper }

    /// Decode queue, once per access unit: decoding, conversion and the hand-over to the renderer.
    func noteDecode(seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        decodeSeconds = max(seconds, decodeSeconds * 0.98)
    }

    /// Any thread. Zero when there is nothing to wait for: no clock yet, or no frame before this one.
    func nanosecondsLeft(rtpTimestamp: UInt32) -> Int64 {
        guard let pts = unwrapper.peek(rtpTimestamp),
              let due = WHEPFrameRouter.shared.secondsUntilDue(senderPTS: CMTimeGetSeconds(pts)) else { return 0 }
        lock.lock(); let decode = decodeSeconds; lock.unlock()
        // Clamped: a sender's timestamp can jump by hours, and the receiver has its own limit far below this.
        return Int64(min(max(due - decode, 0), 10) * 1_000_000_000)
    }
}
