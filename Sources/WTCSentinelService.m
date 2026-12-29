#import <Foundation/Foundation.h>
#import <mach-o/loader.h>
#import <mach-o/dyld.h>
#import <mach/mach.h>
#import <mach/message.h>
#import <mach/ndr.h>
#import <mach/thread_act.h>
#import <mach/thread_status.h>
#import <mach/exception_types.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#import <pthread.h>
#import <unistd.h>
#import <stdint.h>
#import <stdbool.h>
#import <stddef.h>
#import <string.h>

#import "WTCSentinelBypass.h"
#import "WTCSentinelService.h"

#pragma pack(push, 4)
typedef struct {
    mach_msg_header_t Head;
    mach_msg_body_t msgh_body;
    mach_msg_port_descriptor_t thread;
    mach_msg_port_descriptor_t task;
    NDR_record_t NDR;
    exception_type_t exception;
    mach_msg_type_number_t codeCnt;
    integer_t code[2];
} WTCExceptionRequest;

typedef struct {
    mach_msg_header_t Head;
    NDR_record_t NDR;
    kern_return_t RetCode;
} WTCExceptionReply;
#pragma pack(pop)

#define WTC_EXCEPTION_RAISE_ID 2401
#define WTC_MAX_COMPARE_SLOTS 3

static mach_port_t WTCExceptionPort = MACH_PORT_NULL;
static uintptr_t WTCWatusiBase = 0;
static const WTCSentinelBypassEntry *WTCSentinelEntries = NULL;
static uint32_t WTCSentinelEntryCount = 0;
static volatile bool WTCBreakpointRunning = false;
static volatile bool WTCWatcherStarted = false;

static void WTCTryInstallHooks(unsigned attempt);
static void WTCForceLicenceState(void);

static uintptr_t WTCFindWatusiBase(void) {
    uint32_t imageCount = _dyld_image_count();
    for (uint32_t index = 0; index < imageCount; index++) {
        const char *name = _dyld_get_image_name(index);
        if (name == NULL) {
            continue;
        }
        const char *base = strrchr(name, '/');
        base = base != NULL ? base + 1 : name;
        if (strcmp(base, "Watusi.dylib") == 0) {
            return (uintptr_t)_dyld_get_image_header(index);
        }
    }
    return 0;
}

static const WTCSentinelBypassEntry *WTCSentinelBypassLookup(uint32_t lrOffset) {
    size_t low = 0;
    size_t high = WTCSentinelEntryCount;
    while (low < high) {
        size_t mid = low + ((high - low) >> 1);
        uint32_t value = WTCSentinelEntries[mid].lrOffset;
        if (value < lrOffset) {
            low = mid + 1;
        } else {
            high = mid;
        }
    }
    if (low < WTCSentinelEntryCount && WTCSentinelEntries[low].lrOffset == lrOffset) {
        return &WTCSentinelEntries[low];
    }
    return NULL;
}

static const WTCSentinelBypassEntry *WTCSentinelBypassEntryForCompare(uint32_t compareOffset) {
    for (uint32_t entryIndex = 0; entryIndex < WTCSentinelEntryCount; entryIndex++) {
        const WTCSentinelBypassEntry *entry = &WTCSentinelEntries[entryIndex];
        for (uint32_t index = 0; index < entry->compareCount && index < 4; index++) {
            if (entry->compareOffset[index] == compareOffset) {
                return entry;
            }
        }
    }
    return NULL;
}

static bool WTCCompareAlreadyArmed(const arm_debug_state64_t *debugState, uint64_t base, uint32_t compareOffset) {
    for (int slot = 1; slot <= WTC_MAX_COMPARE_SLOTS; slot++) {
        if ((debugState->__bcr[slot] & 1u) != 0 && debugState->__bvr[slot] == base + compareOffset) {
            return true;
        }
    }
    return false;
}

static void WTCReplyToException(WTCExceptionRequest *request, kern_return_t code) {
    if (request == NULL) {
        return;
    }
    WTCExceptionReply reply;
    memset(&reply, 0, sizeof(reply));
    reply.Head.msgh_bits = MACH_MSGH_BITS(MACH_MSGH_BITS_REMOTE(request->Head.msgh_bits), 0);
    reply.Head.msgh_remote_port = request->Head.msgh_remote_port;
    reply.Head.msgh_local_port = MACH_PORT_NULL;
    reply.Head.msgh_size = sizeof(reply);
    reply.Head.msgh_id = request->Head.msgh_id + 100;
    reply.NDR = request->NDR;
    reply.RetCode = code;
    mach_msg(&reply.Head, MACH_SEND_MSG, sizeof(reply), 0, MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
}

static void *WTCExceptionHandlerThread(void *argument) {
    (void)argument;
    for (;;) {
        uint8_t buffer[512] __attribute__((aligned(8)));
        memset(buffer, 0, sizeof(buffer));
        mach_msg_header_t *header = (mach_msg_header_t *)buffer;
        kern_return_t receiveResult = mach_msg(header,
            MACH_RCV_MSG | MACH_RCV_LARGE,
            0,
            sizeof(buffer),
            WTCExceptionPort,
            MACH_MSG_TIMEOUT_NONE,
            MACH_PORT_NULL);
        if (receiveResult != MACH_MSG_SUCCESS) {
            continue;
        }

        if (header->msgh_id != WTC_EXCEPTION_RAISE_ID ||
            (header->msgh_bits & MACH_MSGH_BITS_COMPLEX) == 0 ||
            header->msgh_size < sizeof(WTCExceptionRequest)) {
            WTCExceptionRequest fallback;
            memset(&fallback, 0, sizeof(fallback));
            memcpy(&fallback.Head, header, sizeof(mach_msg_header_t));
            WTCReplyToException(&fallback, KERN_FAILURE);
            continue;
        }

        WTCExceptionRequest *request = (WTCExceptionRequest *)buffer;
        kern_return_t replyCode = KERN_FAILURE;

        if (request->exception == EXC_BREAKPOINT && request->thread.name != MACH_PORT_NULL && WTCWatusiBase != 0) {
            thread_t thread = (thread_t)request->thread.name;
            arm_thread_state64_t state;
            mach_msg_type_number_t stateCount = ARM_THREAD_STATE64_COUNT;
            if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state, &stateCount) == KERN_SUCCESS) {
                uint64_t base = (uint64_t)WTCWatusiBase;
                uint64_t helper = base + WTC_SENTINEL_HELPER_OFFSET;
                uint64_t pc = state.__pc;
                arm_debug_state64_t debugState;
                bool haveDebugState = false;
                mach_msg_type_number_t debugCount = ARM_DEBUG_STATE64_COUNT;
                if (thread_get_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&debugState, &debugCount) == KERN_SUCCESS) {
                    haveDebugState = true;
                }

                if (pc == helper) {
                    uint64_t lr = state.__lr;
                    const WTCSentinelBypassEntry *entry = NULL;
                    if (lr > base && (lr - base) <= 0xffffffffULL) {
                        entry = WTCSentinelBypassLookup((uint32_t)(lr - base));
                    }
                    if (haveDebugState) {
                        for (int slot = 1; slot <= WTC_MAX_COMPARE_SLOTS; slot++) {
                            debugState.__bvr[slot] = 0;
                            debugState.__bcr[slot] = 0;
                        }
                        if (entry != NULL) {
                            uint32_t armCount = entry->compareCount;
                            if (armCount > WTC_MAX_COMPARE_SLOTS) {
                                armCount = WTC_MAX_COMPARE_SLOTS;
                            }
                            for (uint32_t index = 0; index < armCount; index++) {
                                uint32_t offset = entry->compareOffset[index];
                                if (offset != 0) {
                                    debugState.__bvr[1 + index] = base + offset;
                                    debugState.__bcr[1 + index] = 0x1e5u;
                                }
                            }
                        }
                        // Move slot 0 to the helper's return address so the real
                        // helper executes (including its keystream/decryption role)
                        // and we trap again when control returns to the caller.
                        debugState.__bvr[0] = lr;
                        debugState.__bcr[0] = 0x1e5u;
                        thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&debugState, ARM_DEBUG_STATE64_COUNT);
                        replyCode = KERN_SUCCESS;
                    } else {
                        state.__x[0] = 0;
                        state.__pc = lr;
                        if (thread_set_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state, ARM_THREAD_STATE64_COUNT) == KERN_SUCCESS) {
                            replyCode = KERN_SUCCESS;
                        }
                    }
                } else if (haveDebugState && (((debugState.__bcr[0] & 1u) != 0 && debugState.__bvr[0] == pc) || pc == state.__lr)) {
                    // Returned from the Sentinel helper; restore slot 0 to the
                    // helper entry and rebuild the compare slots for this call
                    // site so they survive even if the kernel reports stale
                    // debug state after a transient breakpoint move.
                    for (int slot = 1; slot <= WTC_MAX_COMPARE_SLOTS; slot++) {
                        debugState.__bvr[slot] = 0;
                        debugState.__bcr[slot] = 0;
                    }
                    if (pc > base && (pc - base) <= 0xffffffffULL) {
                        const WTCSentinelBypassEntry *entry = WTCSentinelBypassLookup((uint32_t)(pc - base));
                        if (entry != NULL) {
                            uint32_t armCount = entry->compareCount;
                            if (armCount > WTC_MAX_COMPARE_SLOTS) {
                                armCount = WTC_MAX_COMPARE_SLOTS;
                            }
                            for (uint32_t index = 0; index < armCount; index++) {
                                uint32_t offset = entry->compareOffset[index];
                                if (offset != 0) {
                                    debugState.__bvr[1 + index] = base + offset;
                                    debugState.__bcr[1 + index] = 0x1e5u;
                                }
                            }
                        }
                    }
                    debugState.__bvr[0] = helper;
                    debugState.__bcr[0] = 0x1e5u;
                    if (thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&debugState, ARM_DEBUG_STATE64_COUNT) == KERN_SUCCESS) {
                        replyCode = KERN_SUCCESS;
                    }
                } else if (haveDebugState) {
                    int matchedSlot = 0;
                    for (int slot = 1; slot <= WTC_MAX_COMPARE_SLOTS; slot++) {
                        if ((debugState.__bcr[slot] & 1u) != 0 && debugState.__bvr[slot] == pc) {
                            matchedSlot = slot;
                            break;
                        }
                    }
                    if (matchedSlot != 0) {
                        uint32_t cpsr = (uint32_t)state.__cpsr;
                        cpsr = (cpsr & ~0xF0000000u) | 0x60000000u;
                        state.__cpsr = cpsr;
                        state.__pc = pc + 4;
                        debugState.__bvr[matchedSlot] = 0;
                        debugState.__bcr[matchedSlot] = 0;

                        if (pc >= base && (pc - base) <= 0xffffffffULL) {
                            const WTCSentinelBypassEntry *entry = WTCSentinelBypassEntryForCompare((uint32_t)(pc - base));
                            if (entry != NULL) {
                                for (uint32_t index = 0; index < entry->compareCount; index++) {
                                    uint32_t offset = entry->compareOffset[index];
                                    if (offset == 0 || offset == (uint32_t)(pc - base)) {
                                        continue;
                                    }
                                    if (WTCCompareAlreadyArmed(&debugState, base, offset)) {
                                        continue;
                                    }
                                    int freeSlot = 0;
                                    for (int slot = 1; slot <= WTC_MAX_COMPARE_SLOTS; slot++) {
                                        if ((debugState.__bcr[slot] & 1u) == 0) {
                                            freeSlot = slot;
                                            break;
                                        }
                                    }
                                    if (freeSlot == 0) {
                                        break;
                                    }
                                    debugState.__bvr[freeSlot] = base + offset;
                                    debugState.__bcr[freeSlot] = 0x1e5u;
                                }
                            }
                        }

                        thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&debugState, ARM_DEBUG_STATE64_COUNT);
                        if (thread_set_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state, ARM_THREAD_STATE64_COUNT) == KERN_SUCCESS) {
                            replyCode = KERN_SUCCESS;
                        }
                    }
                }
            }
        }

        WTCReplyToException(request, replyCode);
        if (request->thread.name != MACH_PORT_NULL) {
            mach_port_deallocate(mach_task_self(), request->thread.name);
        }
        if (request->task.name != MACH_PORT_NULL) {
            mach_port_deallocate(mach_task_self(), request->task.name);
        }
    }
    return NULL;
}

static void WTCApplyBreakpointToThread(thread_t thread) {
    bool isCurrent = (thread == pthread_mach_thread_np(pthread_self()));
    bool suspended = false;
    if (!isCurrent && thread_suspend(thread) == KERN_SUCCESS) {
        suspended = true;
    }

    arm_debug_state64_t debugState;
    mach_msg_type_number_t count = ARM_DEBUG_STATE64_COUNT;
    if (thread_get_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&debugState, &count) != KERN_SUCCESS) {
        if (suspended) {
            thread_resume(thread);
        }
        return;
    }
    uint64_t breakpoint = (uint64_t)WTCWatusiBase + WTC_SENTINEL_HELPER_OFFSET;
    if ((debugState.__bcr[0] & 1u) != 0) {
        if (suspended) {
            thread_resume(thread);
        }
        return;
    }
    arm_debug_state64_t cleared;
    memset(&cleared, 0, sizeof(cleared));
    thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&cleared, ARM_DEBUG_STATE64_COUNT);
    debugState.__bvr[0] = breakpoint;
    debugState.__bcr[0] = 0x1e5u;
    thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&debugState, ARM_DEBUG_STATE64_COUNT);
    if (suspended) {
        thread_resume(thread);
    }
}

static void WTCApplyBreakpointToAllThreads(void) {
    if (!WTCBreakpointRunning || WTCWatusiBase == 0) {
        return;
    }
    thread_act_array_t threads = NULL;
    mach_msg_type_number_t threadCount = 0;
    if (task_threads(mach_task_self(), &threads, &threadCount) != KERN_SUCCESS || threads == NULL) {
        return;
    }
    for (mach_msg_type_number_t index = 0; index < threadCount; index++) {
        WTCApplyBreakpointToThread(threads[index]);
    }
    for (mach_msg_type_number_t index = 0; index < threadCount; index++) {
        mach_port_deallocate(mach_task_self(), threads[index]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)threads, (vm_size_t)threadCount * sizeof(thread_act_t));
}

static void *WTCBreakpointWatcherThread(void *argument) {
    (void)argument;
    for (;;) {
        if (!WTCBreakpointRunning) {
            uintptr_t base = WTCFindWatusiBase();
            if (base != 0) {
                uint32_t variant = *(volatile uint32_t *)(base + WTC_SENTINEL_VARIANT_OFFSET);
                const WTCSentinelBypassEntry *entries = NULL;
                uint32_t count = 0;
                if (variant == WTC_SENTINEL_VARIANT_SIDELOAD) {
                    entries = WTCSentinelBypassSideloadEntries;
                    count = WTCSentinelBypassSideloadCount;
                } else if (variant == WTC_SENTINEL_VARIANT_JB) {
                    entries = WTCSentinelBypassJBEntries;
                    count = WTCSentinelBypassJBCount;
                }
                if (entries != NULL && count > 0) {
                    WTCSentinelEntries = entries;
                    WTCSentinelEntryCount = count;
                    WTCWatusiBase = base;
                    WTCBreakpointRunning = true;
                }
            }
        }
        if (WTCBreakpointRunning) {
            task_set_exception_ports(mach_task_self(),
                EXC_MASK_BREAKPOINT,
                WTCExceptionPort,
                EXCEPTION_DEFAULT,
                ARM_THREAD_STATE64);
            WTCApplyBreakpointToAllThreads();
            usleep(100000);
        } else {
            usleep(10000);
        }
    }
    return NULL;
}

static void WTCDropExceptionPort(mach_port_t port, bool hasSendRight) {
    if (hasSendRight) {
        mach_port_deallocate(mach_task_self(), port);
    }
    mach_port_mod_refs(mach_task_self(), port, MACH_PORT_RIGHT_RECEIVE, -1);
}

void WTCStartSentinelService(void) {
    if (WTCWatcherStarted) {
        return;
    }

    mach_port_t port = MACH_PORT_NULL;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port) != KERN_SUCCESS) {
        return;
    }
    if (mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND) != KERN_SUCCESS) {
        WTCDropExceptionPort(port, false);
        return;
    }
    WTCExceptionPort = port;

    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
    pthread_t handlerThread;
    int createResult = pthread_create(&handlerThread, &attributes, WTCExceptionHandlerThread, NULL);
    if (createResult != 0) {
        WTCDropExceptionPort(WTCExceptionPort, true);
        WTCExceptionPort = MACH_PORT_NULL;
        pthread_attr_destroy(&attributes);
        return;
    }
    pthread_t watcherThread;
    if (pthread_create(&watcherThread, &attributes, WTCBreakpointWatcherThread, NULL) != 0) {
        WTCWatcherStarted = true;
        pthread_attr_destroy(&attributes);
        return;
    }
    pthread_attr_destroy(&attributes);
    WTCWatcherStarted = true;

    task_set_exception_ports(mach_task_self(),
        EXC_MASK_BREAKPOINT,
        WTCExceptionPort,
        EXCEPTION_DEFAULT,
        ARM_THREAD_STATE64);
}
