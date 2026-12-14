#pragma once
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <math.h>

// Single producer, single render callback. Each frame carries its own
// presentation index, so a gap cannot invalidate earlier queued audio.
enum { MXCapacity = 65536 };
typedef struct {
    _Atomic int64_t index;
    _Atomic uint64_t stereo;
} MXFrame;

typedef struct {
    MXFrame frames[MXCapacity];
    int64_t end;
    int64_t start;
    int64_t previousRenderEnd;
    _Atomic uint64_t missing;
    _Atomic uint64_t rendered;
    _Atomic uint64_t jumps;
} MXSpeakerBuffer;

static inline MXSpeakerBuffer *MXCreateSpeakerBuffer(void) {
    return calloc(1, sizeof(MXSpeakerBuffer));
}

static inline void MXEnqueue(MXSpeakerBuffer *ring, const void *bytes, int count,
                             int64_t target, float volume) {
    if (count <= 0 || count > 8192) return;
    int64_t delta = target - ring->end;
    if (llabs(delta) > 48) ring->end = target;
    int correction = llabs(delta) <= 48 && llabs(delta) > 2 ? (delta > 0 ? 1 : -1) : 0;
    int length = count + correction;
    for (int i = 0; i < length; ++i) {
        double pos = correction ? (double)i * count / length : i;
        int base = (int)pos;
        int next = correction && base + 1 < count ? base + 1 : base;
        float a[2], b[2];
        __builtin_memcpy(a, (const char *)bytes + 8 * base, 8);
        __builtin_memcpy(b, (const char *)bytes + 8 * next, 8);
        for (int c = 0; c < 2; ++c) {
            float value = correction ? (a[c] + (b[c] - a[c]) * (pos - base)) * volume : a[c] * volume;
            a[c] = isfinite(value) ? fmaxf(-1, fminf(1, value)) : 0;
        }
        uint64_t pair;
        __builtin_memcpy(&pair, a, 8);
        int64_t index = ring->end + i;
        MXFrame *slot = &ring->frames[index & (MXCapacity - 1)];
        atomic_store_explicit(&slot->stereo, pair, memory_order_relaxed);
        atomic_store_explicit(&slot->index, index + 1, memory_order_release);
    }
    ring->end += length;
}

static inline void MXRender(MXSpeakerBuffer *ring, int64_t start, int count,
                            float *left, float *right) {
    // Smooth sub-millisecond timestamp jitter without repeating blocks.
    int64_t delta = start - ring->previousRenderEnd;
    int correction = 0;
    if (llabs(delta) <= 48) {
        start = ring->previousRenderEnd;
        if (count > 1 && llabs(delta) > 2) correction = delta > 0 ? 1 : -1;
    } else if (ring->previousRenderEnd) {
        atomic_fetch_add(&ring->jumps, 1);
    }
    float extra[2] = {0};
    if (correction > 0) {
        int64_t index = start + count;
        MXFrame *slot = &ring->frames[index & (MXCapacity - 1)];
        if (atomic_load_explicit(&slot->index, memory_order_acquire) == index + 1) {
            uint64_t pair = atomic_load_explicit(&slot->stereo, memory_order_relaxed);
            __builtin_memcpy(extra, &pair, 8);
        } else {
            correction = 0;
        }
    }
    int missing = 0;
    for (int i = 0; i < count; ++i) {
        int64_t index = start + i;
        MXFrame *slot = &ring->frames[index & (MXCapacity - 1)];
        if (atomic_load_explicit(&slot->index, memory_order_acquire) != index + 1) {
            left[i] = right[i] = 0;
            if (ring->start) ++missing;
            continue;
        }
        if (!ring->start) ring->start = index;
        uint64_t pair = atomic_load_explicit(&slot->stereo, memory_order_relaxed);
        float values[2];
        __builtin_memcpy(values, &pair, 8);
        left[i] = values[0];
        right[i] = values[1];
    }
    if (missing) correction = 0;
    ring->previousRenderEnd = start + count + correction;
    // Spread a one-sample clock correction over the block. Iterate away
    // from the source neighbor so interpolation never reuses modified data.
    if (correction) {
        for (int n = 1; n < count; ++n) {
            int i = correction > 0 ? n - 1 : count - n;
            float t = (float)i / count;
            left[i] += (left[i + correction] - left[i]) * t;
            right[i] += (right[i + correction] - right[i]) * t;
        }
        if (correction > 0) {
            float t = (float)(count - 1) / count;
            left[count - 1] += (extra[0] - left[count - 1]) * t;
            right[count - 1] += (extra[1] - right[count - 1]) * t;
        }
    }
    atomic_fetch_add(&ring->missing, missing);
    atomic_fetch_add(&ring->rendered, count);
}

static inline uint64_t MXMissing(MXSpeakerBuffer *ring) { return atomic_load(&ring->missing); }
static inline uint64_t MXRendered(MXSpeakerBuffer *ring) { return atomic_load(&ring->rendered); }
static inline uint64_t MXJumps(MXSpeakerBuffer *ring) { return atomic_load(&ring->jumps); }
