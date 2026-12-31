#pragma once
#include <atomic>
#include <algorithm>
#include <cmath>
#include <bit>
#include <cstdint>
#include <vector>

// One producer and one consumer. Only reset after both have drained.
struct BridgeQueue {
    struct Sample {
        uint64_t epoch, time;
        float left, right;
    };
    static_assert(sizeof(Sample) == 24);
    static_assert(std::atomic<uint64_t>::is_always_lock_free);
    std::vector<Sample> samples;
    // Only the publication boundary needs the producer callback length.
    std::vector<uint32_t> lengths;
    uint32_t target, block, mask;
    std::atomic<uint64_t> read{0}, write{0}, drops{0};
    uint64_t seen = 0, start = 0, first = 0, base = 0, consumed = 0;
    uint64_t faults[3]{};
    unsigned failures = 0;
    double ratio = 1, estimate = 0, fraction = 0, level = 0;
    bool measured = false, open = false, failed = false;

    // Scheduling latency is one-sided. Fit the lower envelope of each
    // clock separately instead of comparing two jittery callback edges.
    struct ClockFit {
        double low = INFINITY, at = 0;
        double x = 0, y = 0, xx = 0, xy = 0;
        unsigned windows = 0;
        void sample(uint64_t frames, uint64_t elapsed) {
            double nominal = frames/48000.;
            double lateness = elapsed*1e-9 - nominal;
            if (lateness < low) { low = lateness; at = nominal; }
        }
        double finish() {
            ++windows;
            x += at; y += low; xx += at*at; xy += at*low;
            low = INFINITY;
            double denominator = windows*xx-x*x;
            return denominator>0 ? (windows*xy-x*y)/denominator : 0;
        }
    } producer, consumer;

    BridgeQueue(unsigned b, unsigned h) {
        block = std::max(b,h);
        target = 2 * block + 2 + 128;
        samples.resize(std::bit_ceil(2 * target));
        lengths.resize(samples.size());
        mask = samples.size() - 1;
    }
    bool push(uint64_t epoch, uint64_t now, unsigned n, const float *left, const float *right, int stride) {
        if (!n) return true; // No publication, including its boundary metadata.
        auto pos = write.load(std::memory_order_relaxed);
        if (pos - read.load(std::memory_order_acquire) + n > samples.size()) {
            drops.fetch_add(1, std::memory_order_release);
            return false;
        }
        // A single release publishes the contiguous block. Failed writes never
        // move the cursor and are reported by drops, so adjacent slots need
        // no redundant block sequence numbers.
        for (unsigned i=0; i<n; ++i)
            samples[(pos+i)&mask] = {epoch,now,left[i*stride],right[i*stride]};
        lengths[(pos+n-1)&mask] = n;
        write.store(pos+n, std::memory_order_release);
        return true;
    }
    bool discontinuity(uint64_t now, uint64_t end) {
        unsigned index = failures++ % 3;
        if (failures >= 3 && now - faults[index] <= 1000000000) failed = true;
        faults[index] = now;
        measured = open = false;
        producer = {}; consumer = {};
        estimate = fraction = level = 0;
        start = first = consumed = 0;
        read.store(end, std::memory_order_release);
        return false;
    }
    // On false the caller must mute the entire destination.
    bool pull(uint64_t epoch, uint64_t now, unsigned n, float *left, float *right, int stride) {
        auto pos = read.load(std::memory_order_relaxed);
        auto end = write.load(std::memory_order_acquire);
        auto lost = drops.load(std::memory_order_acquire);
        if (lost != seen) { seen = lost; return discontinuity(now,end); }
        if (failed) return false;
        if (!start) start = now;
        if (!open && now-start > 5000000000ULL) { failed = true; return false; }
        if (!measured) {
            // Each estimate adds another 250 ms of independently sampled edges.
            if (end == pos) { consumed += n; return false; }
            auto last = samples[(end-1)&mask];
            auto count = lengths[(end-1)&mask];
            if (last.epoch != epoch || last.time < first) return discontinuity(now,end);
            if (!first) {
                first = last.time;
                base = end-count;
                start = now;
                consumed = 0;
            }
            producer.sample(end-count-base,last.time-first);
            consumer.sample(consumed,now-start);
            if (now-start >= (consumer.windows+1)*250000000ULL) {
                double rate = (1+consumer.finish())/(1+producer.finish());
                if (consumer.windows >= 8 && std::isfinite(rate) && std::abs(rate-1)<=0.00052) {
                    if (estimate && std::abs(rate-estimate)<=0.00002) {
                        ratio = (rate+estimate)/2;
                        measured = true;
                    }
                    estimate = rate;
                } else estimate = 0;
            }
            consumed += n;
            read.store(end, std::memory_order_release);
            return false;
        }
        double available = double(end-pos)-fraction;
        if (!open) {
            if (available < target) return false;
            pos = end-target;
            available = target;
        }
        open = true;
        const double dt = n/48000.0;
        double error = available-target;
        if (std::abs(error) > block+96 || available < n*ratio+1)
            return discontinuity(now,end);
        level += dt/(1+dt)*(error-level);
        double desired = std::clamp(estimate+level/96000.0,0.999,1.001);
        ratio += std::clamp(desired-ratio,-dt*0.0001,dt*0.0001);
        // Exactly synchronized clocks can copy whole frames. Keep the same
        // epoch and deadline checks, including the lookahead sample.
        const bool aligned = ratio == 1 && fraction == 0;
        for (unsigned i=0; i<n; ++i) {
            auto &a = samples[pos&mask], &b = samples[(pos+1)&mask];
            if (a.epoch != epoch || b.epoch != epoch || now < a.time ||
                now-a.time > samples.size()*1000000000ULL/48000)
                return discontinuity(now,end);
            if (aligned) {
                left[i*stride] = a.left;
                right[i*stride] = a.right;
                ++pos;
                continue;
            }
            left[i*stride] = std::lerp(a.left,b.left,float(fraction));
            right[i*stride] = std::lerp(a.right,b.right,float(fraction));
            fraction += ratio;
            unsigned advance = unsigned(fraction);
            pos += advance;
            fraction -= advance;
        }
        read.store(pos,std::memory_order_release);
        return true;
    }
};
