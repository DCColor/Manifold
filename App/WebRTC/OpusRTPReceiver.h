//
//  OpusRTPReceiver.h
//  Manifold
//
//  WHEP's audio packets in sequence order, through the same RTPReceiver as the video: one loss implementation, so a missing
//  Opus packet is counted, asked for and waited for by the rules in RTPReceiver.c (docs/BUGS.md, "a lost Opus packet plays
//  as 20 ms of digital silence").
//
//  There is nothing to reassemble: RFC 7587 §4.2 puts one Opus packet in each RTP payload. What this adds is the hole.
//  A packet that follows one says how many packets were given up before it.
//
//  PURE C. THREADING: not thread-safe, like RTPReceiver.
//

#ifndef MANIFOLD_OPUS_RTP_RECEIVER_H
#define MANIFOLD_OPUS_RTP_RECEIVER_H

#include "RTPReceiver.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ManifoldOpusRTPReceiver ManifoldOpusRTPReceiver;

/// One Opus packet, in its turn. `lostBefore`: packets given up just before it, 0 when it follows the last one delivered.
/// A sender that is silent and sends nothing (RFC 7587 §3.1.3) leaves a timestamp step with `lostBefore` 0: not a loss.
/// `opus` is borrowed for the call. Called from inside Submit and Service; must not block or call back into the receiver.
typedef void (*ManifoldOpusPacketHandler)(const uint8_t *opus, size_t size, uint32_t rtpTimestamp,
                                          unsigned int lostBefore, void *context);

ManifoldOpusRTPReceiver *ManifoldOpusRTPReceiverCreate(ManifoldOpusPacketHandler handler, void *context);
void ManifoldOpusRTPReceiverDestroy(ManifoldOpusRTPReceiver *receiver);

/// For Submit, Service, the loss policy, the request and deadline handlers, and the counters.
ManifoldRTPReceiver *ManifoldOpusRTPReceiverCore(ManifoldOpusRTPReceiver *receiver);

/// Packets given up so far: the ones a listener would have missed.
uint64_t ManifoldOpusRTPReceiverGivenUp(const ManifoldOpusRTPReceiver *receiver);

#ifdef __cplusplus
}
#endif

#endif /* MANIFOLD_OPUS_RTP_RECEIVER_H */
