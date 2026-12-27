#ifndef WharfBridge_h
#define WharfBridge_h

// JSON in, JSON out. The caller frees the result with WharfFree.
// The request may contain secrets; neither side logs it.
char *WharfCall(const char *request);
void WharfFree(char *value);

#include <stdint.h>
#ifndef WHARF_SHARE_EXTENSION
#include "../Wharf/CutVerseTap.h"
#endif
#include "../Wharf/HyperSync/Native/WharfAlign.h"
#include "../Wharf/Readings/Native/WharfReadings.h"
#include <fcntl.h>

// Swift cannot call a variadic C function directly. Separate existing
// children from exclusive new capture files; never follow a leaf symlink.
static inline int32_t WharfOpenLocalChild(int32_t parent, const char *name, int32_t flags) {
    return openat(parent, name, flags | O_NOFOLLOW | O_CLOEXEC);
}
static inline int32_t WharfCreateCapture(int32_t parent, const char *name) {
    return openat(parent, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
}

// Attach once, before playback. Begin consumes the fresh private O_RDWR
// descriptor even on refusal. Poll returns owned JSON (release with WharfFree).
// Call End off the playback thread: it cancels and waits for descriptor close.
int32_t WharfMusicCaptureBegin(const char *id, int32_t descriptor, int64_t size);
char *WharfMusicCapturePoll(const char *id);
// Poll completion is provisional. Commit immediately before publication;
// only 1 retires a still-valid snapshot. Abort with End on refusal.
int32_t WharfMusicCaptureCommit(const char *id);
void WharfMusicCaptureEnd(const char *id);

// Native only. Free both returned strings with WharfFree. Claim consumes the
// single opportunity; its JSON contains an authenticated request. Never log
// or persist it. Pass the entire response head, including the final CRLF CRLF.
char *WharfMusicVersion(const char *id);
char *WharfMusicRefillClaim(const char *id, const char *authorization);
int32_t WharfMusicRefillValid(const char *id);
int32_t WharfMusicRefillHeaders(const char *id, const void *bytes, int32_t count);
// Supply every body byte in order (nonempty chunks <= 1 MiB), without framing.
int32_t WharfMusicRefillChunk(const char *id, const void *bytes, int32_t count);
int32_t WharfMusicRefillCommit(const char *id);

// Only the controlled fixture start uses this bridge. The callback must be
// thread-safe and return immediately; the worker can ask after the call returns.
typedef int32_t (*WharfCachePermit)(uint64_t job);
char *WharfCacheStart(const char *request, uint64_t job, WharfCachePermit permit);

#include <mach/mach.h>

// Physical memory footprint of this process, as Xcode's memory gauge shows it.
static inline unsigned long long WharfMemoryFootprint(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) {
        return 0;
    }
    return info.phys_footprint;
}

#endif
