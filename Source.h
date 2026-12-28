#pragma once
#import "Wire.h"

// One reservation per virtual input. Only the control queue edits the list.
enum { FeedFrames = 256 };
typedef struct CaptureSource {
    Ring *ring;
    char *sink;
    Reader reader;
    uint64_t unarmedDeadline;
    struct CaptureSource *next;
} CaptureSource;
static CaptureSource *reservations;
static CaptureSource *createSource(const char *sink) {
    if (!sink || !*sink || strnlen(sink, 4097) > 4096)
        return NULL;
    for (CaptureSource *p = reservations; p; p = p->next)
        if (!strcmp(sink, p->sink))
            return NULL;
    CaptureSource *c = calloc(1, sizeof *c);
    if (!c)
        return NULL;
    c->ring = calloc(1, sizeof(Ring));
    c->sink = strdup(sink);
    if (!c->ring || !c->sink) {
        free(c->ring);
        free(c->sink);
        free(c);
        return NULL;
    }
    for (size_t i = 0; i < sizeof(Ring); i += 4096)
        ((volatile char *)c->ring)[i] = 0;
    c->next = reservations;
    reservations = c;
    c->unarmedDeadline = nowNS() + SECOND;
    return c;
}
static bool renewSource(CaptureSource *c, uint64_t deadline) {
    Ring *r = c->ring;
    uint64_t previous = atomic_load(&r->confirmed), now = nowNS();
    uint64_t end = previous ?: c->unarmedDeadline;
    if (previous != CLOSED && now < end && deadline > previous && deadline > now &&
        deadline - now <= SECOND &&
        atomic_compare_exchange_strong(&r->accepted, &previous, deadline) &&
        nowNS() < MIN(end, deadline) &&
        atomic_compare_exchange_strong(&r->confirmed, &previous, deadline) &&
        nowNS() < MIN(end, deadline))
        return true;
    retire(r);
    return false;
}
static void destroySource(CaptureSource *c) {
    if (!c)
        return;
    CaptureSource **p = &reservations;
    while (*p && *p != c)
        p = &(*p)->next;
    if (*p)
        *p = c->next;
    retire(c->ring);
    free(c->ring);
    free(c->sink);
    free(c);
}
// Only the feed queue advances the reader. Discard audio if the tap
// changed or authorization expired while samples were being copied.
static bool readSource(CaptureSource *c, float *samples, uint64_t generation, bool gap,
                       unsigned *valid) {
    *valid = 0;
    if (generation && active(c->ring) == generation) {
        unsigned n = pull(c->ring, &c->reader, samples, FeedFrames, generation, gap);
        if (active(c->ring) == generation) {
            delivered(c->ring, samples, n, generation);
            *valid = n;
            return true;
        }
        memset(samples, 0, FeedFrames * 2 * sizeof(float));
    }
    return live(atomic_load(&c->ring->confirmed));
}
