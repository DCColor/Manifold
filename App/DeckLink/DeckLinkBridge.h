#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// A single output-capable DeckLink device (D1: enumerate only — no modes, no output yet).
/// Pure value object; no C++/COM types leak into Swift.
@interface DeckLinkDeviceInfo : NSObject
/// Position in the driver's device enumeration (0-based).
@property (nonatomic, readonly) NSInteger index;
/// Base model string as reported by the driver, e.g. "DeckLink 8K Pro".
@property (nonatomic, copy, readonly) NSString *modelName;
/// Human display name (may include the connection/topology), e.g. "DeckLink 8K Pro (1)".
@property (nonatomic, copy, readonly) NSString *displayName;
/// IDeckLinkProfileAttributes GetInt(BMDDeckLinkDuplex) under the card's ACTIVE profile (connector mapping): a
/// BMDDuplexMode four-character code, `bmdDuplexInactive` ('dxin') for a sub-device the mapping leaves unused. 0 when
/// `duplexKnown` is NO (the attributes or the call failed). SDK 16.0 manual §2.4.11, p.274, §3.60.
@property (nonatomic, readonly) uint32_t duplexMode;
@property (nonatomic, readonly) BOOL duplexKnown;
@end

/// A device the iterator DID return but which refused `IID_IDeckLinkOutput` — i.e. hardware that is
/// present, powered and visible to the driver, yet cannot be opened for playback by this build.
///
/// ⚠️ THIS CLASS EXISTS BECAUSE ITS ABSENCE MADE TWO FAILURES IDENTICAL. `enumerateOutputDevices`
/// appended only on success and dropped the HRESULT on the floor, so "the iterator returned nothing"
/// and "the iterator returned three cards and every one was rejected" both arrived in Swift as an
/// empty array — and the second is a DRIVER VERSION problem while the first is a cable or a power
/// supply. Establishing which one a tester was in took a code read; it should have taken a log line.
@interface DeckLinkRejectedDeviceInfo : NSObject
/// Position in the driver's device enumeration (0-based) — the same numbering the usable devices use,
/// so a rejection and an acceptance can be lined up against one bus walk.
@property (nonatomic, readonly) NSInteger index;
/// Base model string, or "" when the driver would not give one. `IDeckLink` itself carries
/// GetModelName and has ONE interface ID across every SDK generation (IID_IDeckLink C418FBDD, with no
/// `_vNN` variants anywhere in the 16.0 headers), so the name is obtainable from a device whose
/// OUTPUT interface we cannot reach — which is exactly the case this class reports.
@property (nonatomic, copy, readonly) NSString *modelName;
/// The HRESULT QueryInterface actually returned, verbatim. Typically E_NOINTERFACE (0x80000004).
@property (nonatomic, readonly) int32_t hresult;
/// `hresult` formatted as "0x80000004", for logs and the diagnostics export.
@property (nonatomic, copy, readonly) NSString *hresultHex;
@end

/// The FULL result of one enumeration walk: what the iterator returned, split into what we can use
/// and what we cannot. `totalCount == usable.count + rejected.count` always.
@interface DeckLinkEnumerationResult : NSObject
/// How many devices the iterator returned, BEFORE any filtering. The number that distinguishes
/// "no hardware" from "hardware this driver cannot present for output".
@property (nonatomic, readonly) NSInteger totalCount;
@property (nonatomic, copy, readonly) NSArray<DeckLinkDeviceInfo *> *usable;
@property (nonatomic, copy, readonly) NSArray<DeckLinkRejectedDeviceInfo *> *rejected;
@end

/// Result of a D2 output attempt: overall success + a step-by-step log so a failure is
/// diagnosable at the exact step (version floor / mode support / enable / create / fill / display).
@interface DeckLinkOutputResult : NSObject
@property (nonatomic, readonly) BOOL success;
@property (nonatomic, copy, readonly) NSArray<NSString *> *log;
/// D4a: the display mode actually established (e.g. "2160p23.98", "1080p25"), reflecting any
/// support fallback. nil on failure / paths that don't resolve a mode. Lets the UI status line show
/// the REAL active mode instead of a hardcoded string.
@property (nonatomic, copy, readonly, nullable) NSString *activeModeName;
/// The DeckLink call whose failure stopped the start (e.g. "EnableVideoOutput"), and its HRESULT. nil and 0 on
/// success, and on a failure that is not a call's answer (no device, no API information object). Lets the service
/// tell "the card is in use by another app" from every other refusal (docs/BUGS.md).
@property (nonatomic, copy, readonly, nullable) NSString *failedCall;
@property (nonatomic, readonly) int32_t failureHResult;
@end

/// Colour S7: one frame's output signal — what the frame is tagged with (COLOR_MANAGEMENT_FINDINGS.md §6.11, S7).
/// Built in Swift from the signal the frame was RENDERED under (`OutputSignal`, ColorimetryModel) and applied by the
/// bridge to the frame it was filled into (D1), so a change of colour reaches the frame whose pixels changed.
typedef struct {
    /// NO → Rec.709, YES → Rec.2020 (the frame's BMDColorspace).
    BOOL rec2020;
    /// CTA-861.3: 0 SDR, 2 PQ, 3 HLG.
    int32_t eotf;
    /// PQ only: `bmdFrameContainsHDRMetadata` plus every value below. NO clears the flag (D3: HLG and SDR send none).
    BOOL hasStaticMetadata;
    double redX, redY, greenX, greenY, blueX, blueY, whiteX, whiteY;
    /// cd/m².
    double maxMasteringLuminance, minMasteringLuminance;
    /// cd/m². 0 = CTA-861.3's "unknown" (D2; the S7-0 probe showed the SDK takes 0).
    double maxCLL, maxFALL;
} DeckLinkOutputSignal;

/// Fill callback for D-real real-video output: fill the DeckLink v210 frame at `buffer` (row
/// stride `rowBytes`, `width`×`height`) for output frame index `frameIndex`. Returns YES if it
/// wrote real converted video and set `*signal` to that frame's signal; NO if it filled a neutral
/// fallback, and then `*signal` is ignored: the frame keeps the signal in force (S7 D5, so the
/// monitor does not flip modes on black). Runs on the SDK callback thread — must be cheap (a
/// memcpy), never blocking.
typedef BOOL (^DeckLinkFillBlock)(int64_t frameIndex, uint8_t *buffer, int32_t rowBytes, int32_t width, int32_t height,
                                  DeckLinkOutputSignal *signal);

#pragma mark - D4b-2: SDI audio output

/// The SOURCE TIME (seconds) of the video frame currently in the DeckLink staging buffer — i.e. the
/// frame the fill block is about to hand (or has just handed) to the card. NaN when no converted
/// frame is ready. This is the anchor the audio stream is keyed to: serving audio at the source time
/// the VIDEO carries makes A/V alignment structural rather than a wall-clock guess. Called on the SDK
/// audio-callback thread (~50 Hz) — must be a cheap lock-guarded read.
/// A frame the card completed: its slot (frames completed, late or dropped so far) and when it completed, in host seconds
/// (`GetFrameCompletionReferenceTimestamp`). Runs on the SDK callback thread, once per frame: it must be cheap. The card as master
/// clock reads this (docs/CARD_CLOCK_FINDINGS.md §10.1).
typedef void (^DeckLinkCardFrameBlock)(int64_t slot, double completedHostSeconds);
/// Stage 2 (docs/CARD_CLOCK_FINDINGS.md §10.27): the SDI picture's line, φ = pts − slot × card frame (content seconds at card time 0),
/// from the timed slots that moved, at either destination (a run latches only with the gate open; this does not need one). Published
/// once two moved slots in a row agree to half a sample, then on every moved slot with `lastSlot` advanced. `matched` NO: a rate
/// mismatch, which has no line (C6); φ is then the newest first showing's. On the SDK's audio callback thread: it must be cheap.
typedef void (^DeckLinkPictureLineBlock)(uint64_t serial, double phi, int64_t firstSlot, int64_t lastSlot, BOOL matched);
/// A silent start (docs/CARD_CLOCK_FINDINGS.md §10.24–§10.25): the card accepted the start's audio but consumed none of it by 250 ms
/// after the start. Called once per output start, on the SDK's audio callback thread, with the bridge's measurement. `restart`: this
/// start may be recovered (it is not itself a recovery's start, and recovery is not switched off). The handler logs it and, when
/// `restart`, restarts the whole output on its own queue; it must only hand the work off.
typedef void (^DeckLinkSilentStartBlock)(NSString *what, BOOL restart);

/// The card's audio callback as the running output sees it (docs/SDI_AUDIO_NIGHT7.md, fault (a)): what the service's watchdog reads.
/// Hosts are `CACurrentMediaTime` seconds; 0 means "not yet". All zero / NO with no output.
typedef struct {
    bool running;
    bool audioEnabled;
    /// Entries into `RenderAudioSamples` and returns from it since this output started. entered > returned: a call is in flight.
    uint64_t callbacksEntered;
    uint64_t callbacksReturned;
    double lastEnterHost;
    double lastExitHost;
    /// Video frames completed, late or dropped since this output started (the video callback still running or not).
    uint64_t videoCompletions;
    uint32_t audioBuffered;
    bool audioBufferedKnown;
    /// When this was read.
    double nowHost;
} DeckLinkAudioHealth;

typedef double (^DeckLinkAudioSourceTimeBlock)(void);

/// Stage 1c (docs/CARD_CLOCK_FINDINGS.md §10.22): asked once after each fill, on the thread that filled. The pts of the frame last
/// handed to the card, whether that pull was timed (the frame due at its slot on a running clock), whether the source pulls by time
/// (a file) or takes the newest frame (live), and a count that moves on each frame the renderer hands over (a fill that handed
/// nothing, a neutral or a held picture, leaves it). C6 (§10.23): on a timed pull, the pull's due time (the latest pts a frame may have
/// and be shown at this slot; NaN otherwise), and the source's frame duration in seconds (0 when not known).
typedef void (^DeckLinkAudioHandedBlock)(double *pts, BOOL *timed, BOOL *byTime, uint64_t *handSeq, double *due, double *sourceFrame);

/// YES → the SDI audio stream must carry SILENCE this callback (user mute, pause, or an off-speed
/// JKL shuttle). The card is still fed (zeros), never starved. Called on the SDK audio-callback thread.
typedef BOOL (^DeckLinkAudioSilentBlock)(void);

/// Copy up to `frameCount` interleaved int32 frames of SOURCE-channel PCM starting at source time
/// `startTime` (seconds) into `dst` (capacity `frameCount * sourceChannelCount` int32). Returns the
/// number of frames actually available and copied — 0 when `startTime` is outside the ring's retained
/// window (post-seek gap / decoder hasn't reached it). Never blocks beyond a lock; never returns stale
/// or repeated samples. This is AudioTapBuffer.read (D4b-1). Called on the SDK audio-callback thread.
typedef int32_t (^DeckLinkAudioReadBlock)(double startTime, int32_t frameCount, int32_t *dst);

/// Everything the bridge needs to run the SDI audio stream. Passed at start; nil → video-only output
/// (the D4b-1 arc's prior behavior, unchanged). All blocks run on the SDK audio-callback thread.
@interface DeckLinkAudioConfig : NSObject
/// Source sample rate (Hz). The SDK accepts 48000 and NOTHING else (BMDAudioSampleRate has exactly one
/// member) — the caller must refuse/report a non-48k source rather than mis-signal it.
@property (nonatomic, readonly) double sampleRate;
/// Interleaved channel count the ring actually stores (what `read` writes).
@property (nonatomic, readonly) NSInteger sourceChannelCount;
/// SDK-legal embedded-channel count (2/8/16/32/64) the card is enabled with. Source channels are
/// interleaved into this at SCHEDULE time; the extra channels carry silence.
@property (nonatomic, readonly) NSInteger deckLinkChannelCount;
/// Residual-latency trim (seconds) added to the target source time. The (audio-buffer − video-queue)
/// depth difference is measured and compensated each callback; this knob only mops up what those two
/// depths don't capture (the staging hop, the card's embedder/DAC latency). + → audio pulled EARLIER
/// in the source (audio arrives sooner on the wire). Default 0.
@property (nonatomic, readonly) double trimSeconds;
@property (nonatomic, copy, readonly) DeckLinkAudioSourceTimeBlock sourceTime;
@property (nonatomic, copy, readonly) DeckLinkAudioSilentBlock isSilent;
/// True when the silence comes from the audio destination being Computer, not from the transport. Asked only for
/// the log, so a run with audio routed to the Mac does not read as a transport gate that stuck.
@property (nonatomic, copy, readonly) DeckLinkAudioSilentBlock isDestinationSilent;
@property (nonatomic, copy, readonly) DeckLinkAudioReadBlock read;
/// Stage 1c: the handed frame per fill. nil → the §10.21 anchor loop for every source.
@property (nonatomic, copy, nullable) DeckLinkAudioHandedBlock handed;
/// Stage 1c: YES when the card is the file's clock (Stage 1b on): a file's sound is mapped to the card's timeline once per run and
/// never steered. NO: the same runs and edges, with the anchor loop steering inside a run, because the picture can slip.
@property (nonatomic) BOOL cardTimeline;
/// NDI and HLS, which hold their picture for its sound. Returns a count that moves when the hold does; 0 for every other source.
/// After a move, and after each fresh anchor, the sound takes one step onto the picture instead of walking to it
/// (`kAudioSettleSeconds`), and it runs on when the picture stops coming. `toSound` is added to the picture's pts to give the
/// source time of the sound heard with it. nil = never held.
@property (nonatomic, copy, nullable) int64_t (^pictureHold)(double *toSound);

- (instancetype)initWithSampleRate:(double)sampleRate
                sourceChannelCount:(NSInteger)sourceChannelCount
              deckLinkChannelCount:(NSInteger)deckLinkChannelCount
                      trimSeconds:(double)trimSeconds
                        sourceTime:(DeckLinkAudioSourceTimeBlock)sourceTime
                          isSilent:(DeckLinkAudioSilentBlock)isSilent
               isDestinationSilent:(DeckLinkAudioSilentBlock)isDestinationSilent
                              read:(DeckLinkAudioReadBlock)read;
@end

/// A connector-mapping (profile) change on one sub-device, from `IDeckLinkProfileCallback` (SDK 16.0 manual §2.4.11 p.33,
/// §2.5.48 p.192–193). `activated` NO: ProfileChanging, with `streamsWillBeForcedToStop` as the SDK gave it; YES:
/// ProfileActivated (the flag then NO), after which the devices' attributes are to be re-read. `deviceIndex` is the
/// enumeration index the callback was installed for. Called on an SDK private thread: hand the work off, return at once.
typedef void (^DeckLinkProfileChangeBlock)(NSInteger deviceIndex, BOOL activated, BOOL streamsWillBeForcedToStop);

/// Objective-C++ bridge to the Blackmagic DeckLink SDK. The .mm side does all the C++/COM work
/// (reference-counted interfaces, Release() on each) and hands back plain Obj-C value objects so
/// Swift never sees a C++ type.
@interface DeckLinkBridge : NSObject
/// Enumerate connected DeckLink devices that support output (playback), i.e. those exposing
/// IDeckLinkOutput. Returns an empty array if the driver isn't reachable or no card is present.
///
/// ⚠️ LOSSY BY CONSTRUCTION, AND KEPT ONLY FOR THE CALLERS THAT GENUINELY WANT THE LIST. It collapses
/// "nothing there" and "everything rejected" into the same empty array. Anything that REPORTS the
/// device situation to a human must call `enumerateDevices` instead and state both counts.
+ (NSArray<DeckLinkDeviceInfo *> *)enumerateOutputDevices;

/// The same bus walk, undiminished: total returned, usable, and each rejection with its HRESULT and
/// model name. One walk, so the counts cannot disagree with each other the way two calls could.
+ (DeckLinkEnumerationResult *)enumerateDevices;

/// Install an IDeckLinkProfileCallback (through IDeckLinkProfileManager::SetCallback) on every device present that has a
/// profile manager — a device with more than one profile, per the manual (§2.4.11). Once per process: later calls do
/// nothing and return the count installed by the first. The callbacks and managers are held for the process. A card
/// connected after this call has no callback until relaunch. Returns how many callbacks were installed.
+ (NSInteger)installProfileCallbacks:(DeckLinkProfileChangeBlock)handler;

/// Whether the Blackmagic Desktop Video framework loaded — i.e. the driver is INSTALLED, independent
/// of whether any card is connected. Lets the UI tell "driver absent" apart from "driver present, no
/// device" (both of which `enumerateOutputDevices` collapses to an empty array). The framework load is
/// pthread_once-cached, so this is effectively relaunch-only for driver install/uninstall.
+ (BOOL)isDriverInstalled;

/// The INSTALLED Desktop Video driver's runtime version as "major.minor.point" (e.g. "12.8.1"), or
/// nil when the driver isn't installed / the query fails — i.e. nil means "we genuinely don't know",
/// never "old".
///
/// This is the SAME query the output path runs (CreateDeckLinkAPIInformationInstance +
/// BMDDeckLinkAPIVersion) and it requires NEITHER a card NOR an output attempt — the API-information
/// object comes from the loaded framework itself. So the version reported at startup, in
/// diagnostics, and in the output log is one fact read one way, not an estimate.
+ (nullable NSString *)installedDriverVersion;

/// Whether the installed driver satisfies the output floor. NO when the driver is absent or the
/// version can't be read (fail closed). The comparison lives with the floor constants in the .mm so
/// no caller re-implements it.
+ (BOOL)installedDriverMeetsOutputFloor;

/// The floor as a display string ("16.0") — for UI/diagnostics text, so the number is never typed
/// out a second time anywhere in the app.
+ (NSString *)requiredDriverVersion;

/// D2 "first light": push ONE synthetic solid-color frame out device index 0 at 2160p23.98 /
/// 8-bit YUV via DisplayVideoFrameSync, and HOLD it on the output (output stays enabled, frame
/// retained) so it stays on the monitor. Enforces the Desktop Video output floor first. Hardcoded
/// device 0 + mode + format for D2 (real device selection / profile-awareness is a later stage).
/// Safe to call repeatedly (re-fires cleanly). Returns a per-step log.
- (DeckLinkOutputResult *)startTestFrameOutputOnDevice0;

/// Disable the output opened by -startTestFrameOutputOnDevice0 and release its held frame + output.
- (void)stopTestOutput;

/// Set before a start; the started output keeps it until it stops.
@property (nonatomic, copy, nullable) DeckLinkCardFrameBlock cardFrame;
/// Set before a start (Stage 2, §10.27); the started output keeps it until it stops.
@property (nonatomic, copy, nullable) DeckLinkPictureLineBlock pictureLine;
/// Set before a start; nil: a silent start is only logged by the bridge.
@property (nonatomic, copy, nullable) DeckLinkSilentStartBlock silentStart;
/// Set before a start: YES for the start a silent-start recovery makes, which is not recovered again.
@property (nonatomic) BOOL outputRestart;
/// The running output's frame duration in seconds, exactly as the mode states it (1001/60000 at 59.94). 0 when stopped.
@property (nonatomic, readonly) double activeFrameSeconds;
/// The card's audio callback, for the SDI audio watchdog. Call on the thread that starts and stops the output (the service's queue).
- (DeckLinkAudioHealth)audioHealth;

/// D3 "scheduled playback": start CONTINUOUS free-running output on device 0 at 2160p23.98 /
/// v210 10-bit YUV, driven by the frame-completion callback against the card's hardware clock. Frames
/// are SYNTHETIC (a per-frame hue walk) via a pluggable fill source; the scheduling loop is
/// source-agnostic. Enforces the Desktop Video output floor. Runs until -stopScheduledPlayback.
/// Safe to call repeatedly. Returns a step log. (Debug/fallback path — see the WithFill: variant.)
- (DeckLinkOutputResult *)startScheduledPlaybackOnDevice0;

/// D-real / D5: scheduled playback on the device at `deviceIndex`, each frame filled by `fill`. The
/// block receives the DeckLink v210 frame pointer (+ dims/rowBytes) and must fill it (returning YES
/// for real data with its signal, NO for the neutral fallback); it runs on the SDK callback thread so it
/// MUST be cheap (a memcpy). `initialSignal` is what frames carry until the first picture (colour S7,
/// D5): the renderer's current signal, read when the output starts.
///
/// D4a: `outputWidth`/`outputHeight`/`standardRate` select the DISPLAY MODE (video cadence). Pass the
/// resolved output-family resolution (3840×2160 or 1920×1080) + a standard broadcast rate (23.976 /
/// 24 / 25 / 29.97 / 30 / 50 / 59.94 / 60); the bridge maps them to the matching BMDDisplayMode,
/// checks DoesSupportVideoMode(v210, output), and falls back to 2160p23.98 if unsupported. The
/// scheduling timing (frameDuration/timeScale) follows the resolved mode. Result.activeModeName
/// reports the mode actually established. Interlaced I2: `interlaced` selects 1080i50 / 59.94 / 60 for 1920×1080 at the
/// frame rate 25 / 29.97 / 30 (`standardRate` is the FRAME rate); the established name then reads "1080i59.94".
///
/// D4b-2: pass `audio` to embed SDI audio on the same output, clock-anchored to the video on the wire
/// (the stream is enabled/prerolled/started inside this one call, in the SDK's required order). Pass
/// nil for video-only.
- (DeckLinkOutputResult *)startScheduledPlaybackWithDeviceIndex:(NSInteger)deviceIndex
                                                          fill:(DeckLinkFillBlock)fill
                                                 initialSignal:(DeckLinkOutputSignal)initialSignal
                                                   outputWidth:(NSInteger)outputWidth
                                                  outputHeight:(NSInteger)outputHeight
                                                  standardRate:(double)standardRate
                                                    interlaced:(BOOL)interlaced
                                                         audio:(nullable DeckLinkAudioConfig *)audio;

/// Stop scheduled playback cleanly (StopScheduledPlayback → unset callback → DisableVideoOutput →
/// release frame pool + callback). Safe to call when not playing; safe against an in-flight callback. For a
/// re-establish (a mode change, an audio format change): no final frame.
- (void)stopScheduledPlayback;

/// The same stop, for an output that is ENDING (the user stops it, the owning window closes, the app quits). With
/// `endOnBlack`, one frame of video black tagged Rec.709 · EOTF 0 · HDR flag clear is shown and held two frame
/// durations before the output is disabled, so the card holds black whatever its idle setting and the last signalling
/// it saw is SDR (Robbie, 2026-10-25). Blocks for that long (logged).
- (void)stopScheduledPlaybackEndingOnBlack:(BOOL)endOnBlack NS_SWIFT_NAME(stopScheduledPlayback(endingOnBlack:));
@end

NS_ASSUME_NONNULL_END
