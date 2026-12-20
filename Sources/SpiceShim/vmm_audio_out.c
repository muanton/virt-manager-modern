#include "vmm_audio_out.h"

#include <AudioToolbox/AudioToolbox.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define VMM_AQ_BUFFERS       3
#define VMM_AQ_BUFFER_MS     20
#define VMM_PREBUFFER_MS     60    /* jitter cushion before (re)starting */
#define VMM_MAX_LATENCY_MS   250   /* older audio is dropped beyond this */

struct VMMAudioOut {
    pthread_mutex_t lock;
    AudioQueueRef queue;
    AudioQueueBufferRef bufs[VMM_AQ_BUFFERS];
    int channels, rate;
    size_t frame_bytes;
    size_t bytes_per_ms;

    uint8_t *ring;
    size_t cap, head, fill;
    size_t prebuffer, max_fill;
    int priming;
    float volume;
};

static size_t align_down(size_t n, size_t unit) { return unit ? n - n % unit : n; }

static void ring_read_locked(VMMAudioOut *a, uint8_t *dst, size_t n) {
    size_t first = a->cap - a->head;
    if (first > n) first = n;
    memcpy(dst, a->ring + a->head, first);
    if (n > first) memcpy(dst + first, a->ring, n - first);
    a->head = (a->head + n) % a->cap;
    a->fill -= n;
}

static void aq_callback(void *user, AudioQueueRef q, AudioQueueBufferRef buf) {
    VMMAudioOut *a = user;
    size_t want = buf->mAudioDataBytesCapacity;
    uint8_t *dst = buf->mAudioData;
    size_t n = 0;

    pthread_mutex_lock(&a->lock);
    if (a->ring) {
        if (a->priming && a->fill >= a->prebuffer) a->priming = 0;
        if (!a->priming) {
            n = align_down(a->fill < want ? a->fill : want, a->frame_bytes);
            ring_read_locked(a, dst, n);
            /* Ran dry: wait for a fresh cushion instead of stuttering. */
            if (n < want) a->priming = 1;
        }
    }
    pthread_mutex_unlock(&a->lock);

    if (n < want) memset(dst + n, 0, want - n);
    buf->mAudioDataByteSize = (UInt32)want;
    AudioQueueEnqueueBuffer(q, buf, 0, NULL);
}

VMMAudioOut *vmm_audio_out_new(void) {
    VMMAudioOut *a = calloc(1, sizeof(*a));
    if (!a) return NULL;
    pthread_mutex_init(&a->lock, NULL);
    a->volume = 1.0f;
    return a;
}

/* Disposes the queue; must be called WITHOUT the lock held (the callback
 * takes it, and a synchronous dispose waits for the callback thread). */
static void dispose_queue(VMMAudioOut *a) {
    pthread_mutex_lock(&a->lock);
    AudioQueueRef q = a->queue;
    a->queue = NULL;
    pthread_mutex_unlock(&a->lock);
    if (q) {
        AudioQueueStop(q, true);
        AudioQueueDispose(q, true);
    }
}

int vmm_audio_out_start(VMMAudioOut *a, int channels, int rate) {
    if (!a || channels <= 0 || channels > 8 || rate <= 0) return -1;
    dispose_queue(a);

    pthread_mutex_lock(&a->lock);
    a->channels = channels;
    a->rate = rate;
    a->frame_bytes = (size_t)channels * 2;
    a->bytes_per_ms = (size_t)rate * a->frame_bytes / 1000;
    if (a->bytes_per_ms == 0) a->bytes_per_ms = a->frame_bytes;
    a->prebuffer = align_down(a->bytes_per_ms * VMM_PREBUFFER_MS, a->frame_bytes);
    a->max_fill = align_down(a->bytes_per_ms * VMM_MAX_LATENCY_MS, a->frame_bytes);
    size_t cap = a->max_fill * 2;
    free(a->ring);
    a->ring = malloc(cap);
    a->cap = a->ring ? cap : 0;
    a->head = a->fill = 0;
    a->priming = 1;
    pthread_mutex_unlock(&a->lock);
    if (!a->ring) return -1;

    AudioStreamBasicDescription fmt = {0};
    fmt.mSampleRate = rate;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    fmt.mBitsPerChannel = 16;
    fmt.mChannelsPerFrame = (UInt32)channels;
    fmt.mBytesPerFrame = (UInt32)a->frame_bytes;
    fmt.mFramesPerPacket = 1;
    fmt.mBytesPerPacket = (UInt32)a->frame_bytes;

    AudioQueueRef q = NULL;
    if (AudioQueueNewOutput(&fmt, aq_callback, a, NULL, NULL, 0, &q) != noErr || !q)
        return -1;

    UInt32 buf_bytes = (UInt32)align_down(a->bytes_per_ms * VMM_AQ_BUFFER_MS, a->frame_bytes);
    for (int i = 0; i < VMM_AQ_BUFFERS; i++) {
        if (AudioQueueAllocateBuffer(q, buf_bytes, &a->bufs[i]) != noErr) {
            AudioQueueDispose(q, true);
            return -1;
        }
        memset(a->bufs[i]->mAudioData, 0, buf_bytes);
        a->bufs[i]->mAudioDataByteSize = buf_bytes;
        AudioQueueEnqueueBuffer(q, a->bufs[i], 0, NULL);
    }
    AudioQueueSetParameter(q, kAudioQueueParam_Volume, a->volume);

    pthread_mutex_lock(&a->lock);
    a->queue = q;
    pthread_mutex_unlock(&a->lock);

    if (AudioQueueStart(q, NULL) != noErr) {
        dispose_queue(a);
        return -1;
    }
    return 0;
}

void vmm_audio_out_write(VMMAudioOut *a, const void *data, size_t size) {
    if (!a || !data || size == 0) return;
    const uint8_t *src = data;
    pthread_mutex_lock(&a->lock);
    if (!a->ring || !a->queue || a->cap == 0) {
        pthread_mutex_unlock(&a->lock);
        return;
    }
    size = align_down(size, a->frame_bytes);
    if (size > a->max_fill) {
        src += size - a->max_fill;
        size = a->max_fill;
    }
    /* Keep latency bounded: drop the oldest audio rather than drift behind. */
    if (a->fill + size > a->max_fill) {
        size_t drop = align_down(a->fill + size - a->max_fill, a->frame_bytes);
        if (drop > a->fill) drop = a->fill;
        a->head = (a->head + drop) % a->cap;
        a->fill -= drop;
    }
    size_t tail = (a->head + a->fill) % a->cap;
    size_t first = a->cap - tail;
    if (first > size) first = size;
    memcpy(a->ring + tail, src, first);
    if (size > first) memcpy(a->ring, src + first, size - first);
    a->fill += size;
    pthread_mutex_unlock(&a->lock);
}

void vmm_audio_out_stop(VMMAudioOut *a) {
    if (!a) return;
    dispose_queue(a);
    pthread_mutex_lock(&a->lock);
    a->head = a->fill = 0;
    a->priming = 1;
    pthread_mutex_unlock(&a->lock);
}

void vmm_audio_out_set_volume(VMMAudioOut *a, float volume) {
    if (!a) return;
    if (volume < 0) volume = 0;
    if (volume > 1) volume = 1;
    pthread_mutex_lock(&a->lock);
    a->volume = volume;
    AudioQueueRef q = a->queue;
    if (q) AudioQueueSetParameter(q, kAudioQueueParam_Volume, volume);
    pthread_mutex_unlock(&a->lock);
}

unsigned vmm_audio_out_delay_ms(VMMAudioOut *a) {
    if (!a) return 0;
    pthread_mutex_lock(&a->lock);
    unsigned ms = a->bytes_per_ms
        ? (unsigned)(a->fill / a->bytes_per_ms) + VMM_AQ_BUFFERS * VMM_AQ_BUFFER_MS
        : 0;
    pthread_mutex_unlock(&a->lock);
    return ms;
}

void vmm_audio_out_free(VMMAudioOut *a) {
    if (!a) return;
    dispose_queue(a);
    free(a->ring);
    pthread_mutex_destroy(&a->lock);
    free(a);
}
