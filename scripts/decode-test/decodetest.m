// decodetest: how this Mac decodes H.264 in MXF (XAVC-I). decodetest <results.txt> <clip.mxf>...
// Needs nothing installed: it walks the MXF itself and decodes through VideoToolbox, as Manifold does. The frames are read into memory first, so a
// slow drive doesn't change the speed. The results hold the chip, the macOS version and the numbers: no file name, path, user or computer name.
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include <sys/sysctl.h>

static FILE *report;
static void say(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void say(NSString *format, ...) {
    va_list a; va_start(a, format); NSString *s = [[NSString alloc] initWithFormat:format arguments:a]; va_end(a);
    printf("%s\n", s.UTF8String); fflush(stdout);
    if (report) { fprintf(report, "%s\n", s.UTF8String); fflush(report); }
}
static NSString *sysctlText(const char *name) {
    char b[256] = {0}; size_t n = sizeof b - 1; return sysctlbyname(name, b, &n, NULL, 0) ? @"unknown" : @(b);
}

// ---- the clip: frames in memory, and what the MXF says its frame rate is

enum { maxFrames = 120 };
typedef struct { CMSampleBufferRef sample[maxFrames]; int count; double fps; CMVideoFormatDescriptionRef format; BOOL full; } Clip;
typedef struct { const uint8_t *p; size_t n; } Unit;

static int units(const uint8_t *p, size_t n, Unit *out, int max) {
    int c = 0; size_t start = 0; BOOL open = NO;
    for (size_t i = 0; i + 2 < n; i++) {
        if (p[i] || p[i + 1] || p[i + 2] != 1) continue;
        if (open) { size_t e = i; while (e > start && !p[e - 1]) e--; out[c - 1].n = e - start; }
        if (c == max) return c;
        start = i + 3; open = YES; out[c++] = (Unit){p + start, 0}; i += 2;
    }
    if (open) { size_t e = n; while (e > start && !p[e - 1]) e--; out[c - 1].n = e - start; }
    return c;
}

static void addFrame(Clip *clip, const uint8_t *p, size_t n) {
    Unit u[256]; int c = units(p, n, u, 256);
    if (!clip->format) {
        const uint8_t *sets[2] = {0}; size_t sizes[2] = {0};
        for (int i = 0; i < c; i++) { int t = u[i].n ? u[i].p[0] & 31 : 0; if ((t == 7 || t == 8) && !sets[t - 7]) { sets[t - 7] = u[i].p; sizes[t - 7] = u[i].n; } }
        if (!sets[0] || !sets[1] || CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, 2, sets, sizes, 4, &clip->format)) return;
        CFTypeRef f = CMFormatDescriptionGetExtension(clip->format, kCMFormatDescriptionExtension_FullRangeVideo);
        clip->full = f && CFEqual(f, kCFBooleanTrue);
    }
    uint8_t *m = malloc(n + 4 * (size_t)c); size_t t = 0;
    for (int i = 0; i < c; i++) {
        int type = u[i].n ? u[i].p[0] & 31 : 0;
        if (type != 1 && type != 5 && type != 6) continue;
        uint32_t len = htonl((uint32_t)u[i].n); memcpy(m + t, &len, 4); memcpy(m + t + 4, u[i].p, u[i].n); t += 4 + u[i].n;
    }
    CMBlockBufferRef block = NULL; CMSampleBufferRef sample = NULL;
    if (!t || CMBlockBufferCreateWithMemoryBlock(NULL, m, t, kCFAllocatorMalloc, NULL, 0, t, 0, &block)) { free(m); return; }
    if (!CMSampleBufferCreateReady(NULL, block, clip->format, 1, 0, NULL, 1, &t, &sample)) clip->sample[clip->count++] = sample;
    CFRelease(block);
}

static uint64_t big(const uint8_t *p, int n) { uint64_t v = 0; for (int i = 0; i < n; i++) v = v << 8 | p[i]; return v; }

static Clip *load(const char *path) {
    NSData *d = [NSData dataWithContentsOfFile:@(path) options:NSDataReadingMappedAlways error:NULL];
    Clip *clip = calloc(1, sizeof *clip); if (!d) return clip;
    const uint8_t *b = d.bytes; size_t n = d.length, o = 0;
    static const uint8_t essence[13] = {6, 0xe, 0x2b, 0x34, 1, 2, 1, 1, 0xd, 1, 3, 1, 0x15}, set[6] = {6, 0xe, 0x2b, 0x34, 2, 0x53};
    while (o + 25 < n && clip->count < maxFrames && !memcmp(b + o, essence, 4)) {
        int k = b[o + 16] & 0x80 ? b[o + 16] & 0x7f : 0; if (k > 8) break;
        size_t len = k ? big(b + o + 17, k) : b[o + 16], v = o + 17 + (size_t)k; if (len > n - v) break;
        if (!memcmp(b + o, essence, 13)) addFrame(clip, b + v, len);
        else if (!memcmp(b + o, set, 6) && (b[o + 14] == 0x28 || b[o + 14] == 0x51))          // the picture descriptor: tag 3001 is its rate
            for (size_t q = v; q + 12 <= v + len; q += 4 + big(b + q + 2, 2))
                if (big(b + q, 2) == 0x3001 && big(b + q + 8, 4)) clip->fps = (double)big(b + q + 4, 4) / (double)big(b + q + 8, 4);
        o = v + len;
    }
    return clip;
}

// ---- decoding

typedef struct { int good, bad; OSStatus error; dispatch_semaphore_t room; uint64_t sum; BOOL summed; } State;

static uint64_t checksum(CVPixelBufferRef p) {      // the visible samples of both planes, so two Macs can be compared
    uint64_t h = 1469598103934665603ull; CVPixelBufferLockBaseAddress(p, kCVPixelBufferLock_ReadOnly);
    for (size_t k = 0; k < CVPixelBufferGetPlaneCount(p); k++) {
        size_t w = CVPixelBufferGetWidthOfPlane(p, k) * (k ? 2 : 1), row = CVPixelBufferGetBytesPerRowOfPlane(p, k);
        const uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(p, k);
        for (size_t y = 0; y < CVPixelBufferGetHeightOfPlane(p, k); y++) { const uint16_t *s = (const void *)(base + y * row);
            for (size_t x = 0; x < w; x++) { h ^= s[x]; h *= 1099511628211ull; } }
    }
    CVPixelBufferUnlockBaseAddress(p, kCVPixelBufferLock_ReadOnly); return h;
}

static void decoded(void *ref, void *frame, OSStatus status, VTDecodeInfoFlags flags, CVImageBufferRef image, CMTime a, CMTime b) {
    State *s = ref;
    if (status == noErr && image) { __sync_fetch_and_add(&s->good, 1); if (s->summed && frame == (void *)1) s->sum = checksum(image); }
    else { __sync_fetch_and_add(&s->bad, 1); s->error = status; }
    if (s->room) dispatch_semaphore_signal(s->room);
}

typedef struct { double fps; BOOL hardware; OSStatus error; uint64_t sum; } Speed;

/// Decodes the clip's frames round and round for `seconds`. `queued` 0: each frame is finished before the next is sent.
static Speed run(Clip *clip, BOOL softwareOnly, int queued, double seconds) {
    State s = {.room = queued ? dispatch_semaphore_create(queued) : NULL, .summed = !queued};
    NSDictionary *spec = softwareOnly ? @{(id)kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: @NO} : nil;
    int format = clip->full ? 'xf22' : 'x422';     // what Manifold asks for: the stream's own range
    NSDictionary *want = @{(id)kCVPixelBufferPixelFormatTypeKey: @(format), (id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    VTDecompressionOutputCallbackRecord callback = {decoded, &s}; VTDecompressionSessionRef session = NULL;
    OSStatus status = VTDecompressionSessionCreate(NULL, clip->format, (__bridge CFDictionaryRef)spec, (__bridge CFDictionaryRef)want, &callback, &session);
    if (status) return (Speed){.error = status};
    const int warmUp = 8; double began = 0, now = 0; long sent = 0;
    for (; ; sent++) {
        if (sent == warmUp) { VTDecompressionSessionWaitForAsynchronousFrames(session); began = CFAbsoluteTimeGetCurrent(); }
        if (sent > warmUp && CFAbsoluteTimeGetCurrent() - began > seconds) break;
        if (s.bad > 3) break;
        if (queued) dispatch_semaphore_wait(s.room, DISPATCH_TIME_FOREVER);
        status = VTDecompressionSessionDecodeFrame(session, clip->sample[sent % clip->count],
                                                   queued ? kVTDecodeFrame_EnableAsynchronousDecompression : 0, (void *)(sent ? 0L : 1L), NULL);
        if (status) { s.bad++; s.error = status; if (queued) dispatch_semaphore_signal(s.room); }
        if (!queued) VTDecompressionSessionWaitForAsynchronousFrames(session);
    }
    VTDecompressionSessionWaitForAsynchronousFrames(session); now = CFAbsoluteTimeGetCurrent();
    CFTypeRef hw = NULL; VTSessionCopyProperty(session, kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, NULL, &hw);
    Speed r = {.hardware = hw && CFEqual(hw, kCFBooleanTrue), .error = s.bad ? (s.error ?: -1) : 0, .sum = s.sum};
    if (!s.bad && began) r.fps = (sent - warmUp) / (now - began);
    if (hw) CFRelease(hw);
    VTDecompressionSessionInvalidate(session); CFRelease(session);
    return r;
}

static NSString *speedText(Speed s, double need) {
    if (s.error) return [NSString stringWithFormat:@"couldn't decode it (error %d)", (int)s.error];
    return need > 0 ? [NSString stringWithFormat:@"%.0f fps (%.1f times real time)", s.fps, s.fps / need] : [NSString stringWithFormat:@"%.0f fps", s.fps];
}

int main(int argc, const char **argv) { @autoreleasepool {
    if (argc < 3) { fprintf(stderr, "usage: decodetest <results.txt> <clip.mxf>...\n"); return 2; }
    report = fopen(argv[1], "w"); if (!report) { fprintf(stderr, "The results file couldn't be written.\n"); return 2; }
    NSOperatingSystemVersion v = NSProcessInfo.processInfo.operatingSystemVersion;
    say(@"MANIFOLD DECODE TEST 1");
    say(@"Chip:            %@", sysctlText("machdep.cpu.brand_string"));
    say(@"macOS:           %ld.%ld.%ld (%@)", (long)v.majorVersion, (long)v.minorVersion, (long)v.patchVersion, sysctlText("kern.osversion"));
    say(@"Low Power Mode:  %@", NSProcessInfo.processInfo.lowPowerModeEnabled ? @"on" : @"off");
    for (int i = 2; i < argc; i++) { @autoreleasepool {
        Clip *clip = load(argv[i]);
        if (!clip->count) { say(@"\nCLIP %d: no H.264 frames found. The clip may not have copied completely.", i - 1); continue; }
        CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions(clip->format);
        say(@"\nCLIP %d: %d x %d H.264 at %.5g fps, %d frames read", i - 1, d.width, d.height, clip->fps, clip->count);
        Speed one = run(clip, NO, 0, 5), eight = run(clip, NO, 8, 5), software = run(clip, YES, 0, 3);
        say(@"Decoder used:            %@", one.error ? @"none" : one.hardware ? @"HARDWARE" : @"SOFTWARE");
        say(@"One frame at a time:     %@", speedText(one, clip->fps));
        say(@"Eight frames queued:     %@", speedText(eight, clip->fps));
        say(@"Software decoder alone:  %@", speedText(software, clip->fps));
        if (!one.error) say(@"First frame checksum:    %016llx", one.sum);
    } }
    say(@"\nEND OF TEST"); fclose(report); return 0;
} }
