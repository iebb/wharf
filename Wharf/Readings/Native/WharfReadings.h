#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct WharfReader WharfReader;
typedef int32_t (*WharfReaderCancelled)(void);
typedef struct {
    int32_t start;        // zero-based surface start, excluding CLS
    int32_t length;       // surface token count, 1...64
    int32_t readingCount; // 1...64; represent empty reading by a single ID 2
} WharfReaderNode;

// Synchronous and serial. Pass local JR01 Q4 file paths; close each session
// once after use. All pointers and the optional cancellation poll (nonzero to
// stop) are borrowed only until return. A cancelled session remains reusable.
// Status: 0 success, 1 cancelled, 2 invalid input, 3 model unavailable/invalid,
// 4 resource failure, 5 non-finite result.
WharfReader *WharfReaderOpen(const char *encoderPath, const char *scorerPath,
                             WharfReaderCancelled cancelled, int32_t *status);
void WharfReaderClose(WharfReader *reader);

// ids[idCount] is CLS (1), 1...96 character IDs (1...22011), SEP (2). No padding.
// For 1...65536 nodes, concatenate reading IDs (1...151) in node order, passing
// the total as readingCount. features[nodeCount][8] is row-major, finite, -1...1.
// Success writes raw logits to scores[nodeCount] in order, without transitions.
int32_t WharfReaderScore(WharfReader *reader, const int32_t *ids, int32_t idCount,
                         const WharfReaderNode *nodes, int32_t nodeCount,
                         const int32_t *readings, int32_t readingCount,
                         const float *features, float *scores,
                         WharfReaderCancelled cancelled);

#ifdef __cplusplus
}
#endif
