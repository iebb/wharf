#pragma once
#include <stdint.h>
#define HS_MAX_SECONDS 240
#ifdef __cplusplus
extern "C" {
#endif
// All buffers are caller-owned and immutable until the synchronous call returns.
// A successful call owns the output matrices until HSRelease. Zero audio persists.
typedef struct HSResult HSResult;
typedef struct {
    const char *folder;
    const float *left,*right;
    int32_t sampleCount,tokenCount,unitCount;
    const int32_t *tokens,*spanEnd,*jamo,*bytes,*byteLens;
    int (*cancelled)(void);
} HSInput;
// Headroom is checked only to start new work; saved playback never depends on it.
int32_t HSHasHeadroom(double seconds);
HSResult *HSCompute(const HSInput *input,int32_t *error);
const float *HSData(const HSResult *result,int which,int32_t *count);
// Discard one consumed matrix before copying the next, including on cancellation.
void HSDiscard(HSResult *result,int which);
void HSRelease(HSResult *result);
#ifdef __cplusplus
}
#endif
