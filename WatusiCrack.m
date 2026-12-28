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
#import <stdlib.h>
#import <unistd.h>
#import <libkern/OSCacheControl.h>

#import "WTCSentinelPatches.h"

static IMP WTCOriginalSnapshot = NULL;
static IMP WTCOriginalLicenceStateChanged = NULL;
static IMP WTCOriginalAdManagerSetInitialized = NULL;
static IMP WTCOriginalAdManagerSetDelegate = NULL;
static dispatch_source_t WTCStateTimer = NULL;
static id WTCActivationObserver = nil;
static bool WTCHooksInstalled = false;
static bool WTCRetryPending = false;
static bool WTCLoggedFailure = false;
static bool WTCSentinelPatchesApplied = false;
static void *WTCWatusiHeader = NULL;
static bool WTCSentinelRetryPending = false;

static void WTCTryInstallHooks(unsigned attempt);
static void WTCTryApplySentinelPatches(unsigned attempt);

typedef void (*WTCMSHookMemoryFn)(void *target, const void *data, size_t size);

static WTCMSHookMemoryFn WTCResolveHookMemory(void) {
    void *symbol = dlsym(RTLD_DEFAULT, "MSHookMemory");
    if (symbol != NULL) {
        return (WTCMSHookMemoryFn)symbol;
    }

    static const char *const paths[] = {
        "/usr/lib/libsubstrate.dylib",
        "/var/jb/usr/lib/libsubstrate.dylib",
        "/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate",
        "/var/jb/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate",
    };
    for (size_t index = 0; index < sizeof(paths) / sizeof(paths[0]); index++) {
        void *handle = dlopen(paths[index], RTLD_NOW | RTLD_GLOBAL);
        if (handle != NULL) {
            symbol = dlsym(handle, "MSHookMemory");
            if (symbol != NULL) {
                return (WTCMSHookMemoryFn)symbol;
            }
        }
    }
    return NULL;
}

static bool WTCImageIsWatusi(const struct mach_header *header) {
    if (header == NULL || header->magic != MH_MAGIC_64 || header->cputype != CPU_TYPE_ARM64) {
        return false;
    }
    const struct mach_header_64 *header64 = (const struct mach_header_64 *)header;
    uint32_t count = header64->ncmds;
    if (count == 0 || count > 0x4000 || header64->sizeofcmds < 8 || header64->sizeofcmds > 0x1000000) {
        return false;
    }
    const uint8_t *cursor = (const uint8_t *)(header64 + 1);
    const uint8_t *end = cursor + header64->sizeofcmds;
    while (count-- > 0) {
        if ((size_t)(end - cursor) < sizeof(struct load_command)) {
            return false;
        }
        const struct load_command *command = (const struct load_command *)cursor;
        uint32_t commandSize = command->cmdsize;
        if (commandSize < sizeof(struct load_command) || (size_t)(end - cursor) < commandSize) {
            return false;
        }
        if (command->cmd == LC_ID_DYLIB && commandSize >= sizeof(struct dylib_command)) {
            const struct dylib_command *dylib = (const struct dylib_command *)command;
            uint32_t nameOffset = dylib->dylib.name.offset;
            if (nameOffset < commandSize) {
                const char *name = (const char *)command + nameOffset;
                size_t maxLength = (size_t)(commandSize - nameOffset);
                if (memchr(name, '\0', maxLength) != NULL) {
                    const char *base = strrchr(name, '/');
                    base = base != NULL ? base + 1 : name;
                    return strcmp(base, "Watusi.dylib") == 0;
                }
            }
        }
        cursor += commandSize;
    }
    return false;
}

static bool WTCApplySentinelPatches(void *image, WTCMSHookMemoryFn hookMemory) {
    if (image == NULL || hookMemory == NULL) {
        return false;
    }
    uint8_t *base = (uint8_t *)image;
    uint32_t variant = 0;
    memcpy(&variant, base + 0x4525c0, sizeof(variant));

    const uint32_t (*table)[2] = NULL;
    size_t count = 0;
    if (variant == 0xf9453908u) {
        table = WTCSentinelPatchesJB;
        count = sizeof(WTCSentinelPatchesJB) / sizeof(WTCSentinelPatchesJB[0]);
    } else if (variant == 0xf942d508u) {
        table = WTCSentinelPatchesSideload;
        count = sizeof(WTCSentinelPatchesSideload) / sizeof(WTCSentinelPatchesSideload[0]);
    } else {
        NSLog(@"[WatusiCrack] Unknown Watusi 2.0 build; sentinel patches skipped");
        return false;
    }

    // Validate the whole build first so we never partially patch a different binary.
    for (size_t index = 0; index < count; index++) {
        uint32_t current = 0;
        memcpy(&current, base + table[index][0], sizeof(current));
        if (current != table[index][1]) {
            NSLog(@"[WatusiCrack] Watusi 2.0 build mismatch at 0x%x; sentinel patches skipped",
                  table[index][0]);
            return false;
        }
    }

    size_t pageSize = (size_t)getpagesize();
    if (pageSize == 0) {
        return false;
    }

    const uint32_t replacement = 0xeb1f03ffu; // cmp xzr, xzr
    size_t patched = 0;
    size_t index = 0;
    while (index < count) {
        uintptr_t pageStart = (uintptr_t)(base + table[index][0]) & ~(uintptr_t)(pageSize - 1);
        size_t pageIndex = index;
        while (pageIndex < count &&
               ((uintptr_t)(base + table[pageIndex][0]) & ~(uintptr_t)(pageSize - 1)) == pageStart) {
            pageIndex++;
        }

        uint8_t *pageCopy = (uint8_t *)malloc(pageSize);
        if (pageCopy == NULL) {
            break;
        }
        memcpy(pageCopy, (const void *)pageStart, pageSize);
        for (size_t patchIndex = index; patchIndex < pageIndex; patchIndex++) {
            size_t pageOffset = (size_t)((base + table[patchIndex][0]) - (uint8_t *)pageStart);
            memcpy(pageCopy + pageOffset, &replacement, sizeof(replacement));
            patched++;
        }
        hookMemory((void *)pageStart, pageCopy, pageSize);
        sys_icache_invalidate((void *)pageStart, pageSize);
        free(pageCopy);
        index = pageIndex;
    }

    if (patched == count) {
        WTCSentinelPatchesApplied = true;
        NSLog(@"[WatusiCrack] Bypassed %zu/%zu Watusi 2.0 sentinel checks", patched, count);
        return true;
    }

    NSLog(@"[WatusiCrack] Sentinel patching incomplete (%zu/%zu)", patched, count);
    return false;
}

static void WTCScheduleSentinelRetry(unsigned attempt) {
    if (WTCSentinelPatchesApplied || WTCSentinelRetryPending) {
        return;
    }
    WTCSentinelRetryPending = true;
    dispatch_after(dispatch_time(0, 250000000), dispatch_get_main_queue(), ^{
        WTCSentinelRetryPending = false;
        WTCTryApplySentinelPatches(attempt);
    });
}

static void WTCTryApplySentinelPatches(unsigned attempt) {
    if (WTCSentinelPatchesApplied || WTCWatusiHeader == NULL) {
        return;
    }
    WTCMSHookMemoryFn hookMemory = WTCResolveHookMemory();
    if (hookMemory == NULL) {
        if (attempt < 40) {
            WTCScheduleSentinelRetry(attempt + 1);
        } else if (!WTCLoggedFailure) {
            WTCLoggedFailure = true;
            NSLog(@"[WatusiCrack] MSHookMemory unavailable; sentinel patches skipped");
        }
        return;
    }
    WTCApplySentinelPatches(WTCWatusiHeader, hookMemory);
    // The table only targets exact known Watusi 2.0 builds; do not retry mismatches forever.
}

static bool WTCIsBooleanEncoding(const char *encoding) {
    return encoding != NULL &&
        (strcmp(encoding, "B") == 0 || strcmp(encoding, "c") == 0 || strcmp(encoding, "C") == 0);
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
    { "VPfTymKxN", "startForProduct:app:salt:version:scheme:integrityTable:maxRows:fitCheck:", true, (IMP)WTCReturnNil, NULL },
    { "VPfTymKxN", "validateNow", true, (IMP)WTCReturnNil, NULL },
    { "VPfTymKxN", "onForeground", true, (IMP)WTCReturnNil, NULL },
    { "VPfTymKxN", "startWithConfig:", false, (IMP)WTCReturnNil, NULL },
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
    if (WTCHooksInstalled) {
        return;
    }

    const size_t specCount = sizeof(WTCHookSpecs) / sizeof(WTCHookSpecs[0]);
    bool installedAny = false;

    for (size_t index = 0; index < specCount; index++) {
        Class cls = Nil;
        Method method = NULL;
        if (!WTCResolveHookSpec(&WTCHookSpecs[index], &cls, &method)) {
            continue;
        }
        IMP current = method_getImplementation(method);
        IMP *original = WTCHookSpecs[index].original;
        if (original != NULL && *original == NULL) {
            *original = current;
        }
        if (current != WTCHookSpecs[index].replacement) {
            method_setImplementation(method, WTCHookSpecs[index].replacement);
        }
        installedAny = true;
    }

    Class flagsClass = objc_getClass("WSFlagsStore");
    if (flagsClass != Nil) {
        SEL selector = sel_registerName("licenceStateChanged");
        Method method = class_getInstanceMethod(flagsClass, selector);
        WTCFlagsLayout layout;
        if (method != NULL && WTCFlagsLayoutForClass(flagsClass, &layout)) {
            IMP current = method_getImplementation(method);
            WTCOriginalLicenceStateChanged = current;
            if (current != (IMP)WTCLicenceStateChanged) {
                method_setImplementation(method, (IMP)WTCLicenceStateChanged);
            }
            installedAny = true;
        }
    }

    if (!installedAny) {
        if (attempt < 80) {
            WTCScheduleRetry(attempt + 1);
        } else if (!WTCLoggedFailure) {
            WTCLoggedFailure = true;
            NSLog(@"[WatusiCrack] Watusi classes or methods not found; hooks skipped");
        }
        return;
    }

    WTCHooksInstalled = true;
    WTCApplyFlagsState();
    NSLog(@"[WatusiCrack] Installed runtime license hooks");
}

static void WTCImageAdded(const struct mach_header *header, intptr_t slide) {
    (void)slide;
    if (WTCImageIsWatusi(header)) {
        WTCWatusiHeader = (void *)header;
        WTCMSHookMemoryFn hookMemory = WTCResolveHookMemory();
        if (hookMemory != NULL) {
            WTCApplySentinelPatches(WTCWatusiHeader, hookMemory);
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                WTCTryApplySentinelPatches(0);
            });
        }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        WTCTryInstallHooks(0);
    });
}

__attribute__((constructor)) static void WTCInitializeCrack(void) {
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

    dispatch_async(dispatch_get_main_queue(), ^{
        WTCActivationObserver = [[NSNotificationCenter defaultCenter]
            addObserverForName:@"UIApplicationDidBecomeActiveNotification"
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        WTCApplyFlagsState();
                    }];
        if (!WTCHooksInstalled) {
            WTCTryInstallHooks(0);
        }
    });
}
