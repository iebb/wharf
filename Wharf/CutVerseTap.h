#pragma once
#include <MediaToolbox/MTAudioProcessingTap.h>

// Owns a bounded history of energy measurements only. No PCM leaves the callback.
MTAudioProcessingTapRef _Nullable WharfEnergyTapCreate(void) CF_RETURNS_RETAINED;

void WharfEnergySetActive(MTAudioProcessingTapRef _Nonnull tap, bool active);

// Read contiguous 10 ms triples centered on the requested playhead. The result
// is a count of triples, with their first absolute tick returned in firstTick.
int WharfEnergyCopy(MTAudioProcessingTapRef _Nonnull tap, int64_t tick,
                    int64_t * _Nonnull firstTick, uint8_t * _Nonnull bytes, int capacity);
