#ifndef WharfBridge_h
#define WharfBridge_h

// JSON in, JSON out. The caller frees the result with WharfFree.
// The request may contain secrets; neither side logs it.
char *WharfCall(const char *request);
void WharfFree(char *value);

#include <stdint.h>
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
