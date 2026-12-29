#import <Foundation/Foundation.h>
#import <mach-o/loader.h>
#import <mach-o/dyld.h>
#import <mach/machine.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/lock.h>
#import <dispatch/dispatch.h>
#import <dlfcn.h>
#import <string.h>
#import <stdint.h>
#import <stdbool.h>
#import <stddef.h>
#import <mach/mach.h>
#import <mach/message.h>
#import <mach/ndr.h>
#import <mach/thread_act.h>
#import <mach/thread_status.h>
#import <mach/exception_types.h>
#import <pthread.h>
#import <unistd.h>
#import <string.h>

#import "WTCSentinelBypass.h"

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
static volatile bool WTCBreakpointRunning = false;
static volatile bool WTCWatcherStarted = false;
static volatile bool WTCBadVariantLogged = false;
static volatile uint64_t WTCHelperTrapCount = 0;
static volatile uint64_t WTCCompareTrapCount = 0;
static volatile uint64_t WTCUnknownTrapCount = 0;
static volatile uint64_t WTCUnknownHelperCount = 0;

static IMP WTCOriginalSnapshot = NULL;
static IMP WTCOriginalLicenceStateChanged = NULL;
static IMP WTCOriginalAdManagerSetInitialized = NULL;
static IMP WTCOriginalAdManagerSetDelegate = NULL;
static IMP WTCOriginalSettingsBoolForKey = NULL;
static id WTCHiddenJIDsProvider = nil;
static dispatch_source_t WTCStateTimer = NULL;
static id WTCActivationObserver = nil;
static bool WTCHooksInstalled = false;
static bool WTCRetryPending = false;
static bool WTCLoggedFailure = false;
static bool WTCAppActive = false;
static unsigned WTCBoolDiagChecks = 0;
static unsigned WTCBoolBlockedLogs = 0;

static void WTCTryInstallHooks(unsigned attempt);
static void WTCForceLicenceState(void);

static bool WTCIsBooleanEncoding(const char *encoding) {
    return encoding != NULL &&
        (strcmp(encoding, "B") == 0 || strcmp(encoding, "c") == 0 || strcmp(encoding, "C") == 0);
}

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
    size_t high = sizeof(WTCSentinelBypassEntries) / sizeof(WTCSentinelBypassEntries[0]);
    while (low < high) {
        size_t mid = low + ((high - low) >> 1);
        uint32_t value = WTCSentinelBypassEntries[mid].lrOffset;
        if (value < lrOffset) {
            low = mid + 1;
        } else {
            high = mid;
        }
    }
    if (low < sizeof(WTCSentinelBypassEntries) / sizeof(WTCSentinelBypassEntries[0]) &&
        WTCSentinelBypassEntries[low].lrOffset == lrOffset) {
        return &WTCSentinelBypassEntries[low];
    }
    return NULL;
}

static const WTCSentinelBypassEntry *WTCSentinelBypassEntryForCompare(uint32_t compareOffset) {
    for (size_t entryIndex = 0; entryIndex < WTCSentinelBypassCount; entryIndex++) {
        const WTCSentinelBypassEntry *entry = &WTCSentinelBypassEntries[entryIndex];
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

                if (pc == helper || pc == helper + 4) {
                    WTCHelperTrapCount++;
                    uint64_t lr = state.__lr;
                    const WTCSentinelBypassEntry *entry = NULL;
                    if (lr > base && (lr - base) <= 0xffffffffULL) {
                        entry = WTCSentinelBypassLookup((uint32_t)(lr - base));
                    }
                    if (entry == NULL) {
                        WTCUnknownHelperCount++;
                    }
                    state.__x[0] = 0;
                    state.__pc = lr;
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
                        thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&debugState, ARM_DEBUG_STATE64_COUNT);
                    }
                    if (thread_set_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state, ARM_THREAD_STATE64_COUNT) == KERN_SUCCESS) {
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
                        WTCCompareTrapCount++;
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
                    } else {
                        WTCUnknownTrapCount++;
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
    if (debugState.__bvr[0] == breakpoint && (debugState.__bcr[0] & 1u) != 0) {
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
                if (variant == WTC_SENTINEL_VARIANT_SIDELOAD) {
                    WTCWatusiBase = base;
                    WTCBreakpointRunning = true;
                } else {
                    WTCBadVariantLogged = true;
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

static void WTCStartBreakpointService(void) {
    if (WTCWatcherStarted) {
        return;
    }

    mach_port_t port = MACH_PORT_NULL;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port) != KERN_SUCCESS) {
        return;
    }
    if (mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND) != KERN_SUCCESS) {
        mach_port_destroy(mach_task_self(), port);
        return;
    }
    WTCExceptionPort = port;

    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
    pthread_t handlerThread;
    int createResult = pthread_create(&handlerThread, &attributes, WTCExceptionHandlerThread, NULL);
    if (createResult != 0) {
        mach_port_destroy(mach_task_self(), WTCExceptionPort);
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

typedef struct {
    ptrdiff_t lockOffset;
    ptrdiff_t enabledOffset;
    ptrdiff_t licensedOffset;
    size_t instanceSize;
} WTCFlagsLayout;

static bool WTCFlagsLayoutForClass(Class cls, WTCFlagsLayout *out) {
    if (cls == Nil || out == NULL) {
        return false;
    }

    size_t instanceSize = class_getInstanceSize(cls);
    if (instanceSize < sizeof(os_unfair_lock)) {
        return false;
    }

    Ivar lockIvar = class_getInstanceVariable(cls, "_lock");
    Ivar enabledIvar = class_getInstanceVariable(cls, "_enabled");
    Ivar licensedIvar = class_getInstanceVariable(cls, "_licensed");
    if (lockIvar == NULL || enabledIvar == NULL || licensedIvar == NULL) {
        return false;
    }

    const char *lockType = ivar_getTypeEncoding(lockIvar);
    if (lockType == NULL || strncmp(lockType, "{os_unfair_lock_s", strlen("{os_unfair_lock_s")) != 0) {
        return false;
    }
    if (!WTCIsBooleanEncoding(ivar_getTypeEncoding(enabledIvar)) ||
        !WTCIsBooleanEncoding(ivar_getTypeEncoding(licensedIvar))) {
        return false;
    }

    ptrdiff_t lockOffset = ivar_getOffset(lockIvar);
    ptrdiff_t enabledOffset = ivar_getOffset(enabledIvar);
    ptrdiff_t licensedOffset = ivar_getOffset(licensedIvar);
    if (lockOffset < 0 || (lockOffset % (ptrdiff_t)sizeof(os_unfair_lock)) != 0 ||
        (size_t)lockOffset + sizeof(os_unfair_lock) > instanceSize) {
        return false;
    }
    if (enabledOffset < 0 || (size_t)enabledOffset >= instanceSize ||
        licensedOffset < 0 || (size_t)licensedOffset >= instanceSize ||
        enabledOffset == licensedOffset) {
        return false;
    }
    for (size_t index = 0; index < sizeof(os_unfair_lock); index++) {
        ptrdiff_t lockByte = lockOffset + (ptrdiff_t)index;
        if (enabledOffset == lockByte || licensedOffset == lockByte) {
            return false;
        }
    }

    out->lockOffset = lockOffset;
    out->enabledOffset = enabledOffset;
    out->licensedOffset = licensedOffset;
    out->instanceSize = instanceSize;
    return true;
}

static bool WTCForceFlagsStoreState(id store) {
    if (store == nil) {
        return false;
    }

    Class cls = object_getClass(store);
    WTCFlagsLayout layout;
    if (!WTCFlagsLayoutForClass(cls, &layout)) {
        return false;
    }

    uint8_t *base = (uint8_t *)store;
    os_unfair_lock *lock = (os_unfair_lock *)(void *)(base + layout.lockOffset);
    os_unfair_lock_lock(lock);

    bool changed = false;
    if (base[layout.enabledOffset] != 1) {
        base[layout.enabledOffset] = 1;
        changed = true;
    }
    if (base[layout.licensedOffset] != 1) {
        base[layout.licensedOffset] = 1;
        changed = true;
    }

    if (changed) {
        SEL publishSelector = sel_registerName("publishLocked");
        if (class_getInstanceMethod(cls, publishSelector) != NULL) {
            ((void (*)(id, SEL))objc_msgSend)(store, publishSelector);
        }
    }

    os_unfair_lock_unlock(lock);
    return true;
}

static void WTCApplyFlagsState(void) {
    if (!WTCHooksInstalled) {
        return;
    }

    WTCForceLicenceState();

    Class storeClass = objc_getClass("WSFlagsStore");
    if (storeClass == Nil) {
        return;
    }

    SEL sharedSelector = sel_registerName("shared");
    if (class_getClassMethod(storeClass, sharedSelector) == NULL) {
        return;
    }

    id store = ((id (*)(id, SEL))objc_msgSend)((id)storeClass, sharedSelector);
    if (store != nil) {
        WTCForceFlagsStoreState(store);
    }
}

static BOOL WTCReturnYes(id self, SEL command) {
    (void)self;
    (void)command;
    return YES;
}

static BOOL WTCReturnNo(id self, SEL command) {
    (void)self;
    (void)command;
    return NO;
}

static id WTCReturnNil(id self, SEL command) {
    (void)self;
    (void)command;
    return nil;
}

static id WTCAdManagerInitWithDelegate(id self, SEL command, id delegate, id packageId) {
    (void)command;
    (void)delegate;
    (void)packageId;
    ((void (*)(id, SEL))objc_msgSend)(self, sel_registerName("release"));
    return nil;
}

static void WTCAdManagerSetInitialized(id self, SEL command, BOOL initialized) {
    (void)initialized;
    if (WTCOriginalAdManagerSetInitialized != NULL) {
        ((void (*)(id, SEL, BOOL))WTCOriginalAdManagerSetInitialized)(self, command, NO);
    }
}

static void WTCAdManagerSetDelegate(id self, SEL command, id delegate) {
    (void)delegate;
    if (WTCOriginalAdManagerSetDelegate != NULL) {
        ((void (*)(id, SEL, id))WTCOriginalAdManagerSetDelegate)(self, command, nil);
    }
}

static void WTCNoOp(id self, SEL command) {
    (void)self;
    (void)command;
}

static long long WTCReturnZeroLongLong(id self, SEL command) {
    (void)self;
    (void)command;
    return 0;
}

static void WTCDiagLog(NSString *message) {
    if (message == nil) {
        return;
    }
    NSLog(@"[WatusiCrack] %@", message);
    static NSString *logPath = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        logPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"watusicrack-diag.log"];
    });
    if (logPath != nil) {
        NSFileManager *manager = [NSFileManager defaultManager];
        if (![manager fileExistsAtPath:logPath]) {
            [manager createFileAtPath:logPath contents:nil attributes:nil];
        }
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:logPath];
        if (handle != nil) {
            NSString *line = [message stringByAppendingString:@"\n"];
            [handle seekToEndOfFile];
            [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [handle closeFile];
        }
    }
}

static BOOL WTCBoolForKey(id self, SEL command, id key) {
    if (key == nil) {
        return NO;
    }

    id saver = self;
    Class cls = objc_getClass("WSSettingsSaver");
    if (cls != Nil) {
        SEL sharedSelector = sel_registerName("sharedInstance");
        if (class_getClassMethod(cls, sharedSelector) != NULL) {
            id shared = ((id (*)(id, SEL))objc_msgSend)((id)cls, sharedSelector);
            if (shared != nil) {
                saver = shared;
            }
        }
    }
    if (saver == nil) {
        return NO;
    }

    SEL objectSelector = sel_registerName("objectForKey:");
    id value = ((id (*)(id, SEL, id))objc_msgSend)(saver, objectSelector, key);
    if (value == nil) {
        return NO;
    }
    BOOL result = ((BOOL (*)(id, SEL))objc_msgSend)(value, sel_registerName("boolValue"));

    if (result && WTCOriginalSettingsBoolForKey != NULL && WTCBoolDiagChecks < 40) {
        WTCBoolDiagChecks++;
        BOOL original = ((BOOL (*)(id, SEL, id))WTCOriginalSettingsBoolForKey)(saver, command, key);
        if (!original && WTCBoolBlockedLogs < 12) {
            WTCBoolBlockedLogs++;
            WTCDiagLog([NSString stringWithFormat:@"boolForKey Sentinel-blocked key=%@", key]);
        }
    }
    return result;
}

static BOOL WTCReadSavedBool(NSString *key) {
    if (key == nil) {
        return NO;
    }
    Class cls = objc_getClass("WSSettingsSaver");
    if (cls == Nil) {
        return NO;
    }
    SEL sharedSelector = sel_registerName("sharedInstance");
    if (class_getClassMethod(cls, sharedSelector) == NULL) {
        return NO;
    }
    id saver = ((id (*)(id, SEL))objc_msgSend)((id)cls, sharedSelector);
    if (saver == nil) {
        return NO;
    }
    id value = ((id (*)(id, SEL, id))objc_msgSend)(saver, sel_registerName("objectForKey:"), key);
    if (value == nil) {
        return NO;
    }
    return ((BOOL (*)(id, SEL))objc_msgSend)(value, sel_registerName("boolValue"));
}

typedef struct {
    const char *className;
    const char *selectorName;
    bool classMethod;
    const char *key;
    const char *requiredKey;
    bool inverted;
} WTCGateSpec;

static const WTCGateSpec WTCGateSpecs[] = {
    { "ONOnlineListViewController", "showsOffline", false, "wOnlineListShowOffline", NULL, false },
    { "WSUpdatesTrackingPolicy", "trackingEnabled", true, "wUpdatesTrackingEnabled", NULL, false },
    { "WSUpdatesTrackingPolicy", "pictureHistoryEnabled", true, "wUpdatesProfilePictureHistory", "wUpdatesTrackingEnabled", false },
    { "WSChatFilterManager", "isEnabled", false, "wChatListFilter", NULL, false },
    { "WSHiddenChats", "isEnabled", false, "wContactsBlacklist", NULL, false },
    { "WSKeepDisappearing", "isEnabled", true, "wKeepDisappearingMessages", NULL, false },
    { "FRFavoritesViewController", "showsPinnedOnly", true, "wFavoritesShowPinnedOnly", NULL, false },
    { "WSCallButtonHold", "isEnabled", true, "wCallButtonHold", NULL, false },
    { "WSPolls", "insightsEnabled", true, "wPollsInsights", NULL, false },
    { "WSPolls", "resultsNonVotersEnabled", true, "wPollsResultsNonVoters", NULL, false },
    { "WSPolls", "bubbleChipEnabled", true, "wPollsBubbleChip", NULL, false },
    { "WSPolls", "voteLogEnabled", true, "wPollsVoteLog", NULL, false },
    { "WSPolls", "formToolsEnabled", true, "wPollsFormTools", NULL, false },
    { "WSVFolder", "foldersHidden", true, "wMediaVaultHideFolders", NULL, false },
    { "WSVFile", "vaultShowsAllAccounts", true, "wMediaVaultShowAllAccounts", NULL, false },
    { "WSVoiceChanger", "callsEnabled", false, "wVoiceChangerCalls", NULL, false },
    { "WSStatusesBarManager", "isEnabled", true, "wStatusesBarInChatList", NULL, false },
    { "WSStatusViewersSearch", "isEnabled", true, "wStatusViewersSearch", NULL, false },
    { "WSStatusHelper", "canMoveToNextStatusFromViewerViewController:", true, "wStatusDisableAutoAdvance", NULL, true },
    { "WSMediaQuality", "alwaysSendHD", true, "wMediaQualityAlwaysHD", NULL, false },
    { "WSMediaQuality", "isEnabled", true, "wMediaQuality", NULL, false },
    { "WSMediaQuality", "wifiOnly", true, "wMediaQualityWiFiOnly", NULL, false },
};

static IMP WTCGateIMPs[sizeof(WTCGateSpecs) / sizeof(WTCGateSpecs[0])];

static BOOL WTCGateEvaluate(const WTCGateSpec *spec) {
    if (spec == NULL || spec->key == NULL) {
        return NO;
    }
    NSString *key = [NSString stringWithUTF8String:spec->key];
    BOOL value = WTCReadSavedBool(key);
    if (value && spec->requiredKey != NULL) {
        value = WTCReadSavedBool([NSString stringWithUTF8String:spec->requiredKey]);
    }
    return spec->inverted ? !value : value;
}

static void WTCInstallGateHooks(void) {
    const size_t count = sizeof(WTCGateSpecs) / sizeof(WTCGateSpecs[0]);
    for (size_t index = 0; index < count; index++) {
        const WTCGateSpec *spec = &WTCGateSpecs[index];
        Class cls = objc_getClass(spec->className);
        if (cls == Nil) {
            continue;
        }
        SEL selector = sel_registerName(spec->selectorName);
        Method method = spec->classMethod
            ? class_getClassMethod(cls, selector)
            : class_getInstanceMethod(cls, selector);
        if (method == NULL) {
            continue;
        }
        if (method_getImplementation(method) == WTCGateIMPs[index]) {
            continue;
        }
        IMP imp = imp_implementationWithBlock(^BOOL(id self, SEL command) {
            (void)self;
            (void)command;
            return WTCGateEvaluate(spec);
        });
        if (imp == NULL) {
            continue;
        }
        WTCGateIMPs[index] = imp;
        method_setImplementation(method, imp);
    }
}

static BOOL WTCOnlineAxisEnabled(id self, SEL command, BOOL axis) {
    (void)self;
    (void)command;
    return WTCReadSavedBool(axis ? @"wOnlineHistoryEnabled" : @"wOnlineAlertsEnabled");
}

static BOOL WTCHidesWAStatusesRow(id self, SEL command) {
    (void)command;
    Class saverCls = objc_getClass("WSSettingsSaver");
    id value = nil;
    if (saverCls != Nil) {
        SEL sharedSelector = sel_registerName("sharedInstance");
        if (class_getClassMethod(saverCls, sharedSelector) != NULL) {
            id saver = ((id (*)(id, SEL))objc_msgSend)((id)saverCls, sharedSelector);
            if (saver != nil) {
                value = ((id (*)(id, SEL, id))objc_msgSend)(saver,
                    sel_registerName("objectForKey:"),
                    (id)@"wStatusesBarHideWAStatuses");
            }
        }
    }
    if (value == nil) {
        return ((BOOL (*)(id, SEL))objc_msgSend)(self, sel_registerName("isEnabled"));
    }
    return ((BOOL (*)(id, SEL))objc_msgSend)(value, sel_registerName("boolValue"));
}

static BOOL WTCListContainsUserID(const char *listSelectorName, id jid) {
    if (listSelectorName == NULL || jid == nil) {
        return NO;
    }
    Class providerCls = objc_getClass("WSUsersListProvider");
    if (providerCls == Nil) {
        return NO;
    }
    SEL sharedSelector = sel_registerName("shared");
    if (class_getClassMethod(providerCls, sharedSelector) == NULL) {
        return NO;
    }
    id provider = ((id (*)(id, SEL))objc_msgSend)((id)providerCls, sharedSelector);
    if (provider == nil) {
        return NO;
    }
    id list = ((id (*)(id, SEL))objc_msgSend)(provider, sel_registerName(listSelectorName));
    if (list == nil) {
        return NO;
    }
    return ((BOOL (*)(id, SEL, id))objc_msgSend)(list, sel_registerName("containsUserID:"), jid);
}

static BOOL WTCReceiptsEnabledForJID(id jid, NSString *disableKey, const char *includedList, const char *excludedList) {
    if (WTCReadSavedBool(disableKey)) {
        return WTCListContainsUserID(includedList, jid);
    }
    return !WTCListContainsUserID(excludedList, jid);
}

static BOOL WTCReadReceiptsEnabledForJID(id self, SEL command, id jid) {
    (void)self;
    (void)command;
    return WTCReceiptsEnabledForJID(jid, @"wDisableReadReceipts", "rrIncludedList", "rrExcludedList");
}

static BOOL WTCDeliveryReceiptsEnabledForJID(id self, SEL command, id jid) {
    (void)self;
    (void)command;
    return WTCReceiptsEnabledForJID(jid, @"wDisableDeliveryReceipts", "drIncludedList", "drExcludedList");
}

static BOOL WTCTypingIndicatorEnabledForJID(id self, SEL command, id jid) {
    (void)self;
    (void)command;
    return WTCReceiptsEnabledForJID(jid, @"wDisableTyping", "typingIncludedList", "typingExcludedList");
}

static BOOL WTCRecordingIndicatorEnabledForJID(id self, SEL command, id jid) {
    (void)self;
    (void)command;
    return WTCReceiptsEnabledForJID(jid, @"wDisableRecording", "recordingIncludedList", "recordingExcludedList");
}

static void WTCSetHiddenJIDsProvider(id self, SEL command, id provider) {
    (void)self;
    (void)command;
    id copied = provider != nil
        ? ((id (*)(id, SEL))objc_msgSend)(provider, sel_registerName("copy"))
        : nil;
    id old = WTCHiddenJIDsProvider;
    WTCHiddenJIDsProvider = copied;
    if (old != nil) {
        ((void (*)(id, SEL))objc_msgSend)(old, sel_registerName("release"));
    }
}

static id WTCHiddenChatJIDs(id self, SEL command) {
    (void)self;
    (void)command;
    if (!WTCReadSavedBool(@"wContactsBlacklist")) {
        return nil;
    }

    id result = nil;
    if (WTCHiddenJIDsProvider != nil) {
        result = ((id (*)(id))WTCHiddenJIDsProvider)(WTCHiddenJIDsProvider);
    } else {
        Class providerCls = objc_getClass("WSUsersListProvider");
        if (providerCls != Nil) {
            SEL sharedSelector = sel_registerName("shared");
            if (class_getClassMethod(providerCls, sharedSelector) != NULL) {
                id provider = ((id (*)(id, SEL))objc_msgSend)((id)providerCls, sharedSelector);
                if (provider != nil) {
                    id list = ((id (*)(id, SEL))objc_msgSend)(provider, sel_registerName("hiddenChatsUsersList"));
                    if (list != nil) {
                        result = ((id (*)(id, SEL))objc_msgSend)(list, sel_registerName("toAllJIDs"));
                    }
                }
            }
        }
    }
    if (result == nil) {
        return nil;
    }
    NSUInteger count = ((NSUInteger (*)(id, SEL))objc_msgSend)(result, sel_registerName("count"));
    return count == 0 ? nil : result;
}

static id WTCHiddenStatusChatsFilterPredicate(id self, SEL command) {
    (void)command;
    if (!WTCReadSavedBool(@"wContactsBlacklist")) {
        return nil;
    }
    id jids = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("hiddenStatusJIDs"));
    if (jids == nil) {
        return nil;
    }
    NSUInteger count = ((NSUInteger (*)(id, SEL))objc_msgSend)(jids, sel_registerName("count"));
    if (count == 0) {
        return nil;
    }
    Class predCls = objc_getClass("NSPredicate");
    if (predCls == Nil) {
        return nil;
    }
    return ((id (*)(id, SEL, id, id))objc_msgSend)((id)predCls,
        sel_registerName("predicateWithFormat:"),
        (id)@"NOT (contactJID IN %@)",
        jids);
}

static id WTCSnapshotWithLicense(id self, SEL command, id theme, id selection, BOOL licensed) {
    (void)licensed;
    IMP original = WTCOriginalSnapshot;
    if (original == NULL) {
        return nil;
    }
    return ((id (*)(id, SEL, id, id, BOOL))original)(self, command, theme, selection, YES);
}

static void WTCLicenceStateChanged(id self, SEL command) {
    if (!WTCForceFlagsStoreState(self) && WTCOriginalLicenceStateChanged != NULL) {
        ((void (*)(id, SEL))WTCOriginalLicenceStateChanged)(self, command);
    }
}

static bool WTCWriteBooleanIvar(id object, Class cls, const char *name, uint8_t value) {
    if (object == nil || cls == Nil || name == NULL) {
        return false;
    }
    Ivar ivar = class_getInstanceVariable(cls, name);
    if (ivar == NULL || !WTCIsBooleanEncoding(ivar_getTypeEncoding(ivar))) {
        return false;
    }
    ptrdiff_t offset = ivar_getOffset(ivar);
    if (offset < 0) {
        return false;
    }
    uint8_t *field = (uint8_t *)object + offset;
    if (*field != value) {
        *field = value;
    }
    return true;
}

static void WTCForceLicenceState(void) {
    if (!WTCAppActive) {
        return;
    }
    Class cls = objc_getClass("VPfTymKxN");
    if (cls == Nil) {
        return;
    }
    SEL sharedSelector = sel_registerName("shared");
    if (class_getClassMethod(cls, sharedSelector) == NULL) {
        return;
    }
    id manager = ((id (*)(id, SEL))objc_msgSend)((id)cls, sharedSelector);
    if (manager == nil) {
        return;
    }
    WTCWriteBooleanIvar(manager, cls, "_integrityOK", 1);
    WTCWriteBooleanIvar(manager, cls, "_hasTrustedAnchor", 1);
    WTCWriteBooleanIvar(manager, cls, "_publishedLicensed", 1);
}

typedef struct {
    const char *className;
    const char *selectorName;
    bool classMethod;
    IMP replacement;
    IMP *original;
} WTCHookSpec;

static const WTCHookSpec WTCHookSpecs[] = {
    { "FNrWYJ66", "validateWithCompletion:", false, (IMP)WTCReturnNil, NULL },
    { "FNrWYJ66", "exchangeWithAccessToken:installKey:retryOnAuth:completion:", false, (IMP)WTCReturnNil, NULL },
    { "VPfTymKxN", "validateNow", true, (IMP)WTCReturnNil, NULL },
    { "VPfTymKxN", "onForeground", true, (IMP)WTCReturnNil, NULL },
    { "VPfTymKxN", "observeAppActivation", false, (IMP)WTCReturnNil, NULL },
    { "VPfTymKxN", "observeProtectedDataAvailable", false, (IMP)WTCReturnNil, NULL },
    { "VPfTymKxN", "scheduleWarningTimer", false, (IMP)WTCReturnNil, NULL },
    { "VPfTymKxN", "validateNow", false, (IMP)WTCReturnNil, NULL },
    { "VPfTymKxN", "validateNowForReason:", false, (IMP)WTCReturnNil, NULL },
    { "VPfTymKxN", "validateNowForReason:queueIfBusy:", false, (IMP)WTCReturnNil, NULL },
    { "VPfTymKxN", "scheduleDarkRetry", false, (IMP)WTCReturnNil, NULL },
    { "VPfTymKxN", "scheduleAuthRetry", false, (IMP)WTCReturnNil, NULL },
    { "VPfTymKxN", "onForeground", false, (IMP)WTCReturnNil, NULL },
    { "VPfTymKxN", "scheduleTimer", false, (IMP)WTCReturnNil, NULL },
    { "FRAManager", "delegate", false, (IMP)WTCReturnNil, NULL },
    { "FRAManager", "initialized", false, (IMP)WTCReturnNo, NULL },
    { "FRAManager", "initWithDelegate:packageId:", false, (IMP)WTCAdManagerInitWithDelegate, NULL },
    { "FRAManager", "setInitialized:", false, (IMP)WTCAdManagerSetInitialized, &WTCOriginalAdManagerSetInitialized },
    { "FRAManager", "setDelegate:", false, (IMP)WTCAdManagerSetDelegate, &WTCOriginalAdManagerSetDelegate },
    { "WSThemesUI", "isLicensed", true, (IMP)WTCReturnYes, NULL },
    { "WSThemesUI", "requireLicenseFromController:", true, (IMP)WTCReturnYes, NULL },
    { "WSThemesUI", "requireLicenseFromController:messageKey:", true, (IMP)WTCReturnYes, NULL },
    { "WSThemeSnapshot", "snapshotWithTheme:selection:licensed:", true, (IMP)WTCSnapshotWithLicense, &WTCOriginalSnapshot },
    { "VPfTymKxN", "currentLicenceIssue", true, (IMP)WTCReturnZeroLongLong, NULL },
    { "WSSettingsHost", "settingsHasValidLicense", false, (IMP)WTCReturnYes, NULL },
    { "WSSettingsHost", "settingsKeyIsLocked:", false, (IMP)WTCReturnNo, NULL },
    { "WSFlagsCloudHost", "flagsIsLicensed", false, (IMP)WTCReturnYes, NULL },
    { "WSFlagsCloudHost", "flagsValuesEnabled", false, (IMP)WTCReturnYes, NULL },
    { "WSFlagsStore", "isEnabled", false, (IMP)WTCReturnYes, NULL },
    { "WSFlagsStore", "isActive", false, (IMP)WTCReturnYes, NULL },
    { "WSFlagsStore", "isPaused", false, (IMP)WTCReturnNo, NULL },
    { "WSFlagsStore", "needsRelaunch", false, (IMP)WTCReturnNo, NULL },
    { "WSSettingsSaver", "boolForKey:", false, (IMP)WTCBoolForKey, &WTCOriginalSettingsBoolForKey },
    { "WSHiddenChatsPredicates", "hiddenChatJIDs", true, (IMP)WTCHiddenChatJIDs, NULL },
    { "WSHiddenChatsPredicates", "hiddenStatusChatsFilterPredicate", true, (IMP)WTCHiddenStatusChatsFilterPredicate, NULL },
    { "WSHiddenChatsPredicates", "setHiddenJIDsProvider:", true, (IMP)WTCSetHiddenJIDsProvider, NULL },
    { "ONEventPolicy", "axisEnabled:", true, (IMP)WTCOnlineAxisEnabled, NULL },
    { "WSStatusesBarManager", "hidesWAStatusesRow", true, (IMP)WTCHidesWAStatusesRow, NULL },
    { "WSDirectUpdateHost", "directUpdateIsAvailable", false, (IMP)WTCReturnYes, NULL },
    { "WSThemesHomeViewController", "isAvailable", true, (IMP)WTCReturnYes, NULL },
    { "WSStudioHomeViewController", "isAvailable", true, (IMP)WTCReturnYes, NULL },
    { "WSStickerGalleryViewController", "isAvailable", true, (IMP)WTCReturnYes, NULL },
    { "WSReceiptsHelper", "readReceiptsEnabledForJID:", true, (IMP)WTCReadReceiptsEnabledForJID, NULL },
    { "WSReceiptsHelper", "deliveryReceiptsEnabledForJID:", true, (IMP)WTCDeliveryReceiptsEnabledForJID, NULL },
    { "WSReceiptsHelper", "typingIndicatorEnabledForJID:", true, (IMP)WTCTypingIndicatorEnabledForJID, NULL },
    { "WSReceiptsHelper", "recordingIndicatorEnabledForJID:", true, (IMP)WTCRecordingIndicatorEnabledForJID, NULL },
    { "WSContentHost", "contentIsLicensed", false, (IMP)WTCReturnYes, NULL },
    { "VPfTymKxN", "publishedLicensed", false, (IMP)WTCReturnYes, NULL },
    { "VPfTymKxN", "integrityOK", false, (IMP)WTCReturnYes, NULL },
    { "VPfTymKxN", "graceStillValid", false, (IMP)WTCReturnYes, NULL },
    { "VPfTymKxN", "hasTrustedAnchor", false, (IMP)WTCReturnYes, NULL },
    { "VPfTymKxN", "checkLicensedFit", false, (IMP)WTCReturnYes, NULL },
    { "FRContentUI", "isLicensed", true, (IMP)WTCReturnYes, NULL },
    { "WSThemesUI", "showLicenseMessage:fromController:", true, (IMP)WTCNoOp, NULL },
    { "WSFontsHost", "fontsPresentLicensePromptForError:fromController:", false, (IMP)WTCNoOp, NULL },
    { "WSFontsHost", "fontsPresentLicensePromptFromController:", false, (IMP)WTCNoOp, NULL },
    { "WSSettingsSectionHelper", "showPurchaseAlertFromController:", true, (IMP)WTCNoOp, NULL },
    { "FRSafeMode", "isActive", true, (IMP)WTCReturnNo, NULL },
    { "FRSafeMode", "safeModeBarButtonItem", true, (IMP)WTCReturnNil, NULL },
    { "FRSafeMode", "onApplicationDidFinishLaunching", true, (IMP)WTCNoOp, NULL },
    { "FRSettingsViewController", "presentPurchaseFlow", false, (IMP)WTCNoOp, NULL },
};

static bool WTCResolveHookSpec(const WTCHookSpec *spec, Class *outClass, Method *outMethod) {
    if (spec == NULL || outClass == NULL || outMethod == NULL) {
        return false;
    }

    Class cls = objc_getClass(spec->className);
    if (cls == Nil) {
        return false;
    }

    SEL selector = sel_registerName(spec->selectorName);
    Method method = spec->classMethod ? class_getClassMethod(cls, selector) : class_getInstanceMethod(cls, selector);
    if (method == NULL) {
        return false;
    }

    *outClass = cls;
    *outMethod = method;
    return true;
}

static void WTCScheduleRetry(unsigned attempt) {
    if (WTCRetryPending) {
        return;
    }
    WTCRetryPending = true;
    dispatch_after(dispatch_time(0, 250000000), dispatch_get_main_queue(), ^{
        WTCRetryPending = false;
        WTCTryInstallHooks(attempt);
    });
}

static void WTCTryInstallHooks(unsigned attempt) {
    const size_t specCount = sizeof(WTCHookSpecs) / sizeof(WTCHookSpecs[0]);
    size_t resolvedCount = 0;
    size_t missingCount = 0;
    size_t newlyInstalledCount = 0;

    for (size_t index = 0; index < specCount; index++) {
        Class cls = Nil;
        Method method = NULL;
        if (!WTCResolveHookSpec(&WTCHookSpecs[index], &cls, &method)) {
            missingCount++;
            continue;
        }
        resolvedCount++;
        IMP current = method_getImplementation(method);
        IMP *original = WTCHookSpecs[index].original;
        if (current == WTCHookSpecs[index].replacement) {
            continue;
        }
        if (original != NULL && *original == NULL) {
            *original = current;
        }
        method_setImplementation(method, WTCHookSpecs[index].replacement);
        newlyInstalledCount++;
    }

    Class flagsClass = objc_getClass("WSFlagsStore");
    if (flagsClass != Nil) {
        SEL selector = sel_registerName("licenceStateChanged");
        Method method = class_getInstanceMethod(flagsClass, selector);
        WTCFlagsLayout layout;
        if (method != NULL && WTCFlagsLayoutForClass(flagsClass, &layout)) {
            resolvedCount++;
            IMP current = method_getImplementation(method);
            if (current != (IMP)WTCLicenceStateChanged) {
                WTCOriginalLicenceStateChanged = current;
                method_setImplementation(method, (IMP)WTCLicenceStateChanged);
                newlyInstalledCount++;
            }
        } else {
            missingCount++;
        }
    } else {
        missingCount++;
    }

    WTCInstallGateHooks();

    if (newlyInstalledCount > 0) {
        WTCHooksInstalled = true;
        WTCApplyFlagsState();
        NSLog(@"[WatusiCrack] Installed %zu runtime hooks (%zu missing)", newlyInstalledCount, missingCount);
    }

    if (missingCount > 0) {
        if (attempt < 80) {
            WTCScheduleRetry(attempt + 1);
        } else if (!WTCLoggedFailure) {
            WTCLoggedFailure = true;
            NSLog(@"[WatusiCrack] %zu hooks could not be resolved after %zu attempts (%zu/%zu resolved)",
                  missingCount, (size_t)attempt + 1, resolvedCount, specCount + 1);
        }
    }
}

static void WTCImageAdded(const struct mach_header *header, intptr_t slide) {
    (void)header;
    (void)slide;
    dispatch_async(dispatch_get_main_queue(), ^{
        WTCTryInstallHooks(0);
    });
}

static void WTCPresentDiagnostics(void) {
    Class appClass = NSClassFromString(@"UIApplication");
    if (appClass == Nil) {
        return;
    }
    id app = ((id (*)(id, SEL))objc_msgSend)((id)appClass, sel_registerName("sharedApplication"));
    if (app == nil) {
        return;
    }
    id keyWindow = nil;
    id scenes = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("connectedScenes"));
    for (id scene in scenes) {
        id windows = ((id (*)(id, SEL))objc_msgSend)(scene, sel_registerName("windows"));
        for (id window in windows) {
            if (((BOOL (*)(id, SEL))objc_msgSend)(window, sel_registerName("isKeyWindow"))) {
                keyWindow = window;
                break;
            }
        }
        if (keyWindow != nil) {
            break;
        }
    }
    if (keyWindow == nil) {
        id windows = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("windows"));
        for (id window in windows) {
            if (((BOOL (*)(id, SEL))objc_msgSend)(window, sel_registerName("isKeyWindow"))) {
                keyWindow = window;
                break;
            }
        }
    }
    if (keyWindow == nil) {
        id windows = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("windows"));
        keyWindow = [windows firstObject];
    }
    id root = keyWindow != nil ? ((id (*)(id, SEL))objc_msgSend)(keyWindow, sel_registerName("rootViewController")) : nil;
    if (root == nil) {
        return;
    }
    for (;;) {
        id presented = ((id (*)(id, SEL))objc_msgSend)(root, sel_registerName("presentedViewController"));
        if (presented == nil) {
            break;
        }
        root = presented;
    }
    uint32_t variant = WTCWatusiBase != 0 ? *(volatile uint32_t *)(WTCWatusiBase + WTC_SENTINEL_VARIANT_OFFSET) : 0;
    NSString *message = [NSString stringWithFormat:
        @"running=%d base=%p variant=0x%08x\nhelperTraps=%llu\ncompareTraps=%llu\nunknownTraps=%llu\nunknownHelpers=%llu\nhooks=%d\n",
        WTCBreakpointRunning ? 1 : 0,
        (void *)WTCWatusiBase,
        variant,
        (unsigned long long)WTCHelperTrapCount,
        (unsigned long long)WTCCompareTrapCount,
        (unsigned long long)WTCUnknownTrapCount,
        (unsigned long long)WTCUnknownHelperCount,
        WTCHooksInstalled ? 1 : 0];

    Class alertClass = NSClassFromString(@"UIAlertController");
    Class actionClass = NSClassFromString(@"UIAlertAction");
    if (alertClass == Nil || actionClass == Nil) {
        return;
    }
    id alert = ((id (*)(id, SEL, id, id, long long))objc_msgSend)(
        (id)alertClass,
        sel_registerName("alertControllerWithTitle:message:preferredStyle:"),
        (id)@"WatusiCrack Diagnostics",
        (id)message,
        1);
    id action = ((id (*)(id, SEL, id, long long, id))objc_msgSend)(
        (id)actionClass,
        sel_registerName("actionWithTitle:style:handler:"),
        (id)@"OK",
        0,
        nil);
    ((void (*)(id, SEL, id))objc_msgSend)(alert, sel_registerName("addAction:"), action);
    ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(
        root,
        sel_registerName("presentViewController:animated:completion:"),
        alert,
        YES,
        nil);
}

__attribute__((constructor)) static void WTCInitializeCrack(void) {
    WTCStartBreakpointService();
    WTCTryInstallHooks(0);
    _dyld_register_func_for_add_image(WTCImageAdded);

    dispatch_queue_t queue = dispatch_queue_create("com.devilapi.watusicrack.state", DISPATCH_QUEUE_SERIAL);
    WTCStateTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    if (WTCStateTimer != NULL) {
        dispatch_source_set_timer(WTCStateTimer, dispatch_time(0, 500000000), 500000000, 50000000);
        dispatch_source_set_event_handler(WTCStateTimer, ^{
            WTCApplyFlagsState();
        });
        dispatch_resume(WTCStateTimer);
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        WTCPresentDiagnostics();
    });

    dispatch_async(dispatch_get_main_queue(), ^{
        WTCActivationObserver = [[NSNotificationCenter defaultCenter]
            addObserverForName:@"UIApplicationDidBecomeActiveNotification"
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        WTCAppActive = true;
                        WTCApplyFlagsState();
                    }];
        if (!WTCHooksInstalled) {
            WTCTryInstallHooks(0);
        }
    });
}
