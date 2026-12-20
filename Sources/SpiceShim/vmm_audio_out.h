#ifndef VMM_AUDIO_OUT_H
#define VMM_AUDIO_OUT_H

#include <stddef.h>

/* Native macOS playback of the guest's SPICE audio (16-bit interleaved PCM),
 * through an AudioQueue fed from a small jitter buffer. Replaces spice-gtk's
 * GStreamer backend, whose plugins aren't bundled with the app.
 * All functions are thread-safe. */
typedef struct VMMAudioOut VMMAudioOut;

VMMAudioOut *vmm_audio_out_new(void);
/* (Re)configures for the stream format and starts playing; 0 on success. */
int  vmm_audio_out_start(VMMAudioOut *a, int channels, int rate);
void vmm_audio_out_write(VMMAudioOut *a, const void *data, size_t size);
void vmm_audio_out_stop(VMMAudioOut *a);
/* 0…1, applied on top of the guest mute state. */
void vmm_audio_out_set_volume(VMMAudioOut *a, float volume);
/* Audio buffered but not yet heard, for A/V sync. */
unsigned vmm_audio_out_delay_ms(VMMAudioOut *a);
void vmm_audio_out_free(VMMAudioOut *a);

#endif
