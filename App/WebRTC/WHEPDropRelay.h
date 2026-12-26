//
//  WHEPDropRelay.h
//
//  ⚠️ DEBUG-ONLY TEST HOOK (docs/TEST_HOOK_AUDIT.md §5.3). Included by DataChannelBridge.m alone, inside `#if DEBUG`.
//
//  Loses chosen incoming WHEP video packets, so the real server is asked for real repairs. It exists only when
//  MANIFOLD_WHEP_DROP_PLAN is set: without it no socket, no thread and no change to the SDP.
//
//  WHY A RELAY AND NOT A TEST IN -ingestRTP. By then the packet has been through SRTP, which remembers its sequence
//  number and refuses the server's copy as a replay (RTPReceiver.h, route 3: 73 of 73). A packet has to be lost BEFORE
//  libdatachannel for its repair to be accepted. So the answer's candidate is pointed at a loopback socket here, and
//  datagrams are passed on both ways. The RTP header is not encrypted, so the sequence number can be read.
//
//  A REPAIR IS NEVER DROPPED. Only a packet newer than every one before it can be, so the second copy of anything,
//  and anything out of order, always passes.
//
//  THE PLAN: parts separated by commas, each `seconds:starts[xmin-max]`. `starts` is how many losses begin per 100,000
//  packets, `min-max` how many packets in a row each takes (1 if absent). The clock starts at the first video packet, and
//  nothing is dropped after the last part. `30:0,210:20,120:30x2-12` is 30 s clean, 210 s at 0.02% singles, 120 s of
//  bursts. The same plan picks by the same random sequence every time.
//

#import <Foundation/Foundation.h>
#import <os/lock.h>
#include <arpa/inet.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define MD_DROP_MAX_PARTS 12
#define MD_DROP_MAX       8192

typedef struct { double seconds; uint32_t startsPer100k, minRun, maxRun; } ManifoldWHEPDropPart;

typedef struct {
    uint16_t seq;
    int      part;
    uint32_t run;                       // which loss it belongs to: a burst shares one
    uint64_t droppedNs, askedNs, backNs; // askedNs: the FIRST request
    bool     logged;
} ManifoldWHEPDrop;

typedef struct {
    ManifoldWHEPDropPart parts[MD_DROP_MAX_PARTS];
    int       partCount;
    bool      video[128];               // the payload types that are video
    int       front, up;                // front: loopback, facing libdatachannel. up: connected to the server.
    pthread_t thread;
    atomic_bool stop;
    // Relay thread only.
    struct sockaddr_in app;
    bool      haveApp, haveTop;
    uint16_t  top;
    uint64_t  random;
    uint32_t  runLeft;
    // Under `lock`.
    os_unfair_lock lock;
    uint64_t  startNs;
    int       part, announced;          // `part` == partCount: the plan is over
    uint32_t  runs;
    uint64_t  packets[MD_DROP_MAX_PARTS + 1], networkMissing[MD_DROP_MAX_PARTS + 1];
    int       dropCount;
    ManifoldWHEPDrop drops[MD_DROP_MAX];
} ManifoldWHEPDropRelay;

/// False, with nothing usable in `relay`, unless every part reads.
static bool ManifoldWHEPDropParsePlan(const char *plan, ManifoldWHEPDropRelay *relay) {
    relay->partCount = 0;
    for (NSString *text in [@(plan) componentsSeparatedByString:@","]) {
        ManifoldWHEPDropPart part = { .minRun = 1, .maxRun = 1 };
        int used = 0;
        const char *s = text.UTF8String;
        const int length = (int)strlen(s);
        bool ok = sscanf(s, "%lf:%u%n", &part.seconds, &part.startsPer100k, &used) == 2;
        if (ok && used < length) {
            int more = 0;
            ok = sscanf(s + used, "x%u-%u%n", &part.minRun, &part.maxRun, &more) == 2 && used + more == length;
        }
        if (!ok || part.seconds <= 0 || part.startsPer100k > 100000 || part.minRun < 1 || part.maxRun < part.minRun
            || part.maxRun > 64 || relay->partCount == MD_DROP_MAX_PARTS) return false;
        relay->parts[relay->partCount++] = part;
    }
    return relay->partCount > 0;
}

static uint32_t ManifoldWHEPDropRandom(ManifoldWHEPDropRelay *r) {   // xorshift64
    r->random ^= r->random << 13; r->random ^= r->random >> 7; r->random ^= r->random << 17;
    return (uint32_t)(r->random >> 32);
}

/// Relay thread. True if this datagram from the server is to be lost.
static bool ManifoldWHEPDropDecide(ManifoldWHEPDropRelay *r, const uint8_t *d, ssize_t size) {
    if (size < 12 || (d[0] >> 6) != 2) return false;                 // STUN, DTLS
    if (!r->video[d[1] & 0x7F]) return false;                        // audio, RTCP
    const uint16_t seq = (uint16_t)(d[2] << 8 | d[3]);
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);

    os_unfair_lock_lock(&r->lock);
    if (r->startNs == 0) r->startNs = now;
    double left = (double)(now - r->startNs) / 1e9;
    int part = 0;
    while (part < r->partCount && left >= r->parts[part].seconds) left -= r->parts[part++].seconds;
    r->part = part;

    bool drop = false;
    const int ahead = r->haveTop ? (int16_t)(uint16_t)(seq - r->top) : 1;
    if (ahead > 0) {
        r->packets[part]++;
        r->networkMissing[part] += (uint64_t)(ahead - 1);
        r->top = seq; r->haveTop = true;
        if (part == r->partCount) {
            r->runLeft = 0;
        } else if (r->runLeft == 0) {
            const ManifoldWHEPDropPart *p = &r->parts[part];
            if (ManifoldWHEPDropRandom(r) % 100000 < p->startsPer100k) {
                r->runLeft = p->minRun + ManifoldWHEPDropRandom(r) % (p->maxRun - p->minRun + 1);
                r->runs++;
            }
        }
        if (r->runLeft > 0 && r->dropCount < MD_DROP_MAX) {
            r->runLeft--;
            r->drops[r->dropCount++] = (ManifoldWHEPDrop){ .seq = seq, .part = part, .run = r->runs, .droppedNs = now };
            drop = true;
        }
    } else {
        for (int i = r->dropCount - 1; i >= 0 && now - r->drops[i].droppedNs < 5 * NSEC_PER_SEC; i--) {
            if (r->drops[i].seq == seq) { if (r->drops[i].backNs == 0) r->drops[i].backNs = now; break; }
        }
    }
    os_unfair_lock_unlock(&r->lock);
    return drop;
}

static void *ManifoldWHEPDropThread(void *context) {
    ManifoldWHEPDropRelay *r = context;
    pthread_setname_np("manifold.whep.drop-relay");
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    uint8_t d[65536];
    struct pollfd fds[2] = { { .fd = r->front, .events = POLLIN }, { .fd = r->up, .events = POLLIN } };
    while (!atomic_load(&r->stop)) {
        if (poll(fds, 2, 100) <= 0) continue;
        ssize_t size;
        struct sockaddr_in from; socklen_t fromSize = sizeof(from);
        while ((size = recvfrom(r->front, d, sizeof(d), MSG_DONTWAIT, (struct sockaddr *)&from, &fromSize)) >= 0) {
            r->app = from; r->haveApp = true; fromSize = sizeof(from);
            send(r->up, d, (size_t)size, 0);
        }
        while ((size = recv(r->up, d, sizeof(d), MSG_DONTWAIT)) >= 0) {
            if (r->haveApp && !ManifoldWHEPDropDecide(r, d, size)) {
                sendto(r->front, d, (size_t)size, 0, (struct sockaddr *)&r->app, sizeof(r->app));
            }
        }
    }
    return NULL;
}

/// The offer without our own candidates, so the server can only be reached, and can only answer, through the relay.
static NSString *ManifoldWHEPDropOffer(NSString *sdp) {
    NSMutableArray<NSString *> *lines = [[sdp componentsSeparatedByString:@"\r\n"] mutableCopy];
    [lines filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSString *line, id _) {
        return ![line hasPrefix:@"a=candidate:"];
    }]];
    return [lines componentsJoinedByString:@"\r\n"];
}

/// Starts a relay to the answer's first IPv4 UDP candidate, and rewrites `*answer` to have that candidate only, at the
/// relay's address. NULL, `*answer` untouched and the reason logged, if it cannot.
static ManifoldWHEPDropRelay *ManifoldWHEPDropStart(const char *plan, NSString **answer,
                                                    const ManifoldWHEPVideoCodec codecOfPayloadType[128]) {
    ManifoldWHEPDropRelay *r = calloc(1, sizeof(*r));
    if (!r) return NULL;
    r->front = r->up = -1;
    r->lock = OS_UNFAIR_LOCK_INIT;
    r->random = 0x9E3779B97F4A7C15ull;
    for (int pt = 0; pt < 128; pt++) r->video[pt] = codecOfPayloadType[pt] != ManifoldWHEPVideoCodecUndecided;
    r->announced = -1;
    NSString *why = nil;
    if (!ManifoldWHEPDropParsePlan(plan, r)) why = @"the plan does not read";

    struct sockaddr_in server = { .sin_len = sizeof(server), .sin_family = AF_INET };
    struct sockaddr_in local = server;
    local.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t localSize = sizeof(local);
    NSString *newline = [*answer containsString:@"\r\n"] ? @"\r\n" : @"\n";
    NSArray<NSString *> *lines = [*answer componentsSeparatedByString:newline];
    // candidate:<foundation> <component> <transport> <priority> <address> <port> typ …
    NSString *address = nil, *port = nil;
    for (NSString *line in lines) {
        if (address || ![line hasPrefix:@"a=candidate:"]) continue;
        NSArray<NSString *> *f = [line componentsSeparatedByString:@" "];
        if (f.count < 8 || ![f[1] isEqual:@"1"] || [f[2] caseInsensitiveCompare:@"udp"] != NSOrderedSame) continue;
        if (inet_pton(AF_INET, f[4].UTF8String, &server.sin_addr) != 1) continue;
        address = f[4]; port = f[5];
        server.sin_port = htons((uint16_t)port.intValue);
    }
    if (!why && !address) why = @"the answer has no IPv4 UDP candidate";
    if (!why) {
        const int bytes = 4 << 20;
        r->front = socket(AF_INET, SOCK_DGRAM, 0);
        r->up    = socket(AF_INET, SOCK_DGRAM, 0);
        if (r->front < 0 || r->up < 0
            || setsockopt(r->front, SOL_SOCKET, SO_RCVBUF, &bytes, sizeof(bytes)) != 0
            || setsockopt(r->up, SOL_SOCKET, SO_RCVBUF, &bytes, sizeof(bytes)) != 0
            || bind(r->front, (struct sockaddr *)&local, sizeof(local)) != 0
            || getsockname(r->front, (struct sockaddr *)&local, &localSize) != 0
            || connect(r->up, (struct sockaddr *)&server, sizeof(server)) != 0
            || pthread_create(&r->thread, NULL, ManifoldWHEPDropThread, r) != 0) {
            why = [NSString stringWithFormat:@"its sockets or thread failed (%s)", strerror(errno)];
        }
    }
    if (why) {
        NSLog(@"[WHEP-DROP] MANIFOLD_WHEP_DROP_PLAN ignored, nothing will be dropped: %@", why);
        if (r->front >= 0) close(r->front);
        if (r->up >= 0) close(r->up);
        free(r);
        return NULL;
    }

    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *line in lines) {
        if (![line hasPrefix:@"a=candidate:"]) { [out addObject:line]; continue; }
        NSMutableArray<NSString *> *f = [[line componentsSeparatedByString:@" "] mutableCopy];
        if (f.count < 8 || ![f[1] isEqual:@"1"] || ![f[4] isEqual:address] || ![f[5] isEqual:port]
            || [f[2] caseInsensitiveCompare:@"udp"] != NSOrderedSame) continue;
        f[4] = @"127.0.0.1"; f[5] = @(ntohs(local.sin_port)).stringValue;
        [out addObject:[f componentsJoinedByString:@" "]];
    }
    *answer = [out componentsJoinedByString:newline];
    NSLog(@"[WHEP-DROP] ⚠️ TEST HOOK ON (MANIFOLD_WHEP_DROP_PLAN=%s): incoming video packets will be lost on purpose, "
          @"before SRTP. Repairs are never dropped.", plan);
    return r;
}

/// Hold timer or network thread, `_rtpLock` held.
static void ManifoldWHEPDropNoteAsked(ManifoldWHEPDropRelay *r, const uint16_t *seqs, unsigned int count) {
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    os_unfair_lock_lock(&r->lock);
    for (unsigned int k = 0; k < count; k++) {
        for (int i = r->dropCount - 1; i >= 0 && now - r->drops[i].droppedNs < 5 * NSEC_PER_SEC; i--) {
            if (r->drops[i].seq == seqs[k]) { if (r->drops[i].askedNs == 0) r->drops[i].askedNs = now; break; }
        }
    }
    os_unfair_lock_unlock(&r->lock);
}

/// Main, once a second and at the end: each part as it begins, and each dropped packet once it is back or 2 s old.
static void ManifoldWHEPDropLog(ManifoldWHEPDropRelay *r, bool final) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    os_unfair_lock_lock(&r->lock);
    if (r->startNs != 0 && r->announced != r->part) {
        r->announced = r->part;
        const ManifoldWHEPDropPart p = r->part < r->partCount ? r->parts[r->part] : (ManifoldWHEPDropPart){0};
        [out addObject:r->part < r->partCount
            ? [NSString stringWithFormat:@"part %d begins: %.0f s, %u losses per 100,000 packets, %u to %u packets each",
               r->part + 1, p.seconds, p.startsPer100k, p.minRun, p.maxRun]
            : @"the plan is over: nothing more is dropped"];
    }
    for (int i = 0; i < r->dropCount; i++) {
        ManifoldWHEPDrop *d = &r->drops[i];
        if (d->logged || (!final && d->backNs == 0 && now - d->droppedNs < 2 * NSEC_PER_SEC)) continue;
        d->logged = true;
        const double asked = d->askedNs ? (double)(d->askedNs - d->droppedNs) / 1e6 : -1;
        [out addObject:[NSString stringWithFormat:@"part %d loss %u seq %u: asked %.1f ms after the drop, back %.1f ms after asking",
                        d->part + 1, d->run, d->seq, asked,
                        d->backNs && d->askedNs ? ((double)d->backNs - (double)d->askedNs) / 1e6 : -1.0]];
    }
    if (final) {
        for (int k = 0; k <= r->partCount; k++) {
            uint64_t dropped = 0, back = 0;
            for (int i = 0; i < r->dropCount; i++) {
                if (r->drops[i].part == k) { dropped++; if (r->drops[i].backNs) back++; }
            }
            [out addObject:[NSString stringWithFormat:@"total, part %d: %llu video packets from the server, %llu dropped here, "
                            @"%llu of those came back, %llu already missing or out of order on the network",
                            k + 1, r->packets[k], dropped, back, r->networkMissing[k]]];
        }
    }
    os_unfair_lock_unlock(&r->lock);
    for (NSString *line in out) NSLog(@"[WHEP-DROP] %@", line);
}

/// After the PeerConnection is gone.
static void ManifoldWHEPDropStop(ManifoldWHEPDropRelay *r) {
    atomic_store(&r->stop, true);
    pthread_join(r->thread, NULL);
    close(r->front);
    close(r->up);
    free(r);
}
