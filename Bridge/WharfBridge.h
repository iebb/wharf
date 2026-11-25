#ifndef WharfBridge_h
#define WharfBridge_h

// JSON in, JSON out. The caller frees the result with WharfFree.
// The request may contain secrets; neither side logs it.
char *WharfCall(const char *request);
void WharfFree(char *value);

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
