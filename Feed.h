#pragma once
#import "Source.h"
#import "Key.h"
#include <mach/mach_time.h>

// Each group's non-RT serial queue writes private packets outside
// the tap and HAL callbacks.
typedef struct {
    CaptureSource *context;
    atomic_bool failed;
    AudioObjectID plugin;
    uint8_t uuid[16], secret[32];
    uint64_t origin, frame, generation;
    double ticksPerFrame;
} Playback;

static OSStatus setPCM(AudioObjectID plugin, NSData *payload) {
    AudioObjectPropertyAddress prop = address(ACInputPCM);
    return AudioObjectSetPropertyData(plugin, &prop, 0, NULL, sizeof payload, &payload);
}
typedef OSStatus (*PCMWriter)(AudioObjectID, NSData *);
static bool flushPlayback(Playback *state, PCMWriter writer) {
    ACInputPacket stop = {0};
    memcpy(stop.uuid, state->uuid, 16);
    memcpy(stop.secret, state->secret, 32);
    state->generation = state->frame = 0;
    return !writer(state->plugin, [NSData dataWithBytes:&stop length:sizeof stop]);
}
static bool sendPlayback(Playback *state, PCMWriter writer) {
    CaptureSource *ctx = state->context;
    uint64_t e = active(ctx->ring);
    if (state->generation && e != state->generation && !flushPlayback(state, writer))
        return false;
    if (!e)
        return true;
    uint64_t now = mach_absolute_time();
    uint64_t time = state->origin + llround(state->frame * state->ticksPerFrame);
    bool gap = e != state->generation || fabs((double)time - now) > FeedFrames * state->ticksPerFrame;
    if (gap) {
        time = state->origin = now;
        state->frame = 0;
        state->generation = e;
    }
    NSMutableData *payload = [NSMutableData dataWithLength:sizeof(ACInputPacket) + FeedFrames * 8];
    ACInputPacket *packet = payload.mutableBytes;
    memcpy(packet->uuid, state->uuid, 16);
    memcpy(packet->secret, state->secret, 32);
    packet->hostTime = time;
    unsigned valid;
    if (!readSource(ctx, packet->samples, e, gap, &valid))
        return false;
    memset(packet->samples + 2 * valid, 0, (FeedFrames - valid) * 8);
    for (unsigned i = 0; i < valid * 2; i++)
        if (!isfinite(packet->samples[i]))
            return false;
    if (active(ctx->ring) != e)
        return flushPlayback(state, writer);
    state->frame += FeedFrames;
    if (writer(state->plugin, payload))
        return false;
    return active(ctx->ring) == e || flushPlayback(state, writer);
}
