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

static void *WTCImage = NULL;
static IMP WTCOriginalSnapshot = NULL;
static IMP WTCOriginalLicenceStateChanged = NULL;
static dispatch_source_t WTCStateTimer = NULL;
static id WTCActivationObserver = nil;
static bool WTCHooksInstalled = false;
static bool WTCRetryPending = false;
static bool WTCLoggedFailure = false;

static void WTCTryInstallHooks(unsigned attempt);

static bool WTCImageMatches(const struct mach_header_64 *header) {
    if (header == NULL || header->magic != MH_MAGIC_64 || header->cputype != CPU_TYPE_ARM64) {
        return false;
    }

    uint32_t count = header->ncmds;
    if (count == 0 || count > 0x4000 || header->sizeofcmds < 8 || header->sizeofcmds > 0x1000000) {
        return false;
    }

    const uint8_t *cursor = (const uint8_t *)(header + 1);
    const uint8_t *end = cursor + header->sizeofcmds;
    bool installNameMatches = false;
    bool textSegmentMatches = false;

    while (count-- > 0) {
        if ((size_t)(end - cursor) < 8) {
            return false;
        }
        const struct load_command *command = (const struct load_command *)cursor;
        uint32_t commandSize = command->cmdsize;
        if (commandSize < 8 || (size_t)(end - cursor) < commandSize) {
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
                    if (strcmp(base, "Watusi.dylib") == 0) {
                        installNameMatches = true;
                    }
                }
            }
        } else if (command->cmd == LC_SEGMENT_64 && commandSize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *segment = (const struct segment_command_64 *)command;
            if (strncmp(segment->segname, "__TEXT", 16) == 0 &&
                segment->vmaddr == 0 && segment->vmsize > 0x10000) {
                textSegmentMatches = true;
            }
        }
        cursor += commandSize;
    }

    return cursor == end && installNameMatches && textSegmentMatches;
}

static bool WTCClassOwnedByImage(Class cls, void *image) {
    if (cls == Nil || image == NULL) {
        return false;
    }
    const char *imageName = class_getImageName(cls);
    if (imageName == NULL) {
        return false;
    }
    const char *base = strrchr(imageName, '/');
    base = base != NULL ? base + 1 : imageName;
    return strcmp(base, "Watusi.dylib") == 0;
}

static bool WTCMethodInImage(Method method, void *image) {
    if (method == NULL || image == NULL) {
        return false;
    }
    IMP implementation = method_getImplementation(method);
    Dl_info info;
    if (implementation == NULL || dladdr((const void *)implementation, &info) == 0) {
        return false;
    }
    return info.dli_fbase == image;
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
    if (!WTCHooksInstalled || WTCImage == NULL) {
        return;
    }

    Class storeClass = objc_getClass("WSFlagsStore");
    if (storeClass == Nil || !WTCClassOwnedByImage(storeClass, WTCImage)) {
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
    const char *types;
    IMP replacement;
    IMP *original;
    bool required;
} WTCHookSpec;

static const WTCHookSpec WTCHookSpecs[] = {
    { "WSThemesUI", "isLicensed", true, "B16@0:8", (IMP)WTCReturnYes, NULL, true },
    { "WSThemesUI", "requireLicenseFromController:", true, "B24@0:8@16", (IMP)WTCReturnYes, NULL, true },
    { "WSThemesUI", "requireLicenseFromController:messageKey:", true, "B32@0:8@16@24", (IMP)WTCReturnYes, NULL, true },
    { "WSThemeSnapshot", "snapshotWithTheme:selection:licensed:", true, "@36@0:8@16@24B32", (IMP)WTCSnapshotWithLicense, &WTCOriginalSnapshot, true },
    { "VPfTymKxN", "currentLicenceIssue", true, "q16@0:8", (IMP)WTCReturnZeroLongLong, NULL, true },
    { "WSSettingsHost", "settingsHasValidLicense", false, "B16@0:8", (IMP)WTCReturnYes, NULL, true },
    { "WSSettingsHost", "settingsKeyIsLocked:", false, "B24@0:8@16", (IMP)WTCReturnNo, NULL, true },
    { "WSFlagsCloudHost", "flagsIsLicensed", false, "B16@0:8", (IMP)WTCReturnYes, NULL, true },
    { "WSFlagsCloudHost", "flagsValuesEnabled", false, "B16@0:8", (IMP)WTCReturnYes, NULL, true },
    { "WSFlagsStore", "isEnabled", false, "B16@0:8", (IMP)WTCReturnYes, NULL, true },
    { "WSContentHost", "contentIsLicensed", false, "B16@0:8", (IMP)WTCReturnYes, NULL, true },
    { "VPfTymKxN", "publishedLicensed", false, "B16@0:8", (IMP)WTCReturnYes, NULL, true },
    { "VPfTymKxN", "integrityOK", false, "B16@0:8", (IMP)WTCReturnYes, NULL, true },
    { "VPfTymKxN", "graceStillValid", false, "B16@0:8", (IMP)WTCReturnYes, NULL, true },
    { "VPfTymKxN", "hasTrustedAnchor", false, "B16@0:8", (IMP)WTCReturnYes, NULL, false },
    { "VPfTymKxN", "checkLicensedFit", false, "v16@0:8", (IMP)WTCNoOp, NULL, false },
    { "FRContentUI", "isLicensed", true, "B16@0:8", (IMP)WTCReturnYes, NULL, false },
    { "WSThemesUI", "showLicenseMessage:fromController:", true, "v32@0:8@16@24", (IMP)WTCNoOp, NULL, false },
    { "WSFontsHost", "fontsPresentLicensePromptForError:fromController:", false, "v32@0:8@16@24", (IMP)WTCNoOp, NULL, false },
    { "WSFontsHost", "fontsPresentLicensePromptFromController:", false, "v24@0:8@16", (IMP)WTCNoOp, NULL, false },
    { "WSSettingsSectionHelper", "showPurchaseAlertFromController:", true, "v24@0:8@16", (IMP)WTCNoOp, NULL, false },
};

static bool WTCResolveHookSpec(const WTCHookSpec *spec, void *image, Class *outClass, Method *outMethod) {
    if (spec == NULL || image == NULL || outClass == NULL || outMethod == NULL) {
        return false;
    }

    Class cls = objc_getClass(spec->className);
    if (cls == Nil || !WTCClassOwnedByImage(cls, image)) {
        return false;
    }

    SEL selector = sel_registerName(spec->selectorName);
    Method method = spec->classMethod ? class_getClassMethod(cls, selector) : class_getInstanceMethod(cls, selector);
    if (method == NULL) {
        return false;
    }

    const char *types = method_getTypeEncoding(method);
    if (types == NULL || strcmp(types, spec->types) != 0) {
        return false;
    }
    if (!WTCMethodInImage(method, image)) {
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
    if (WTCHooksInstalled || WTCImage == NULL) {
        return;
    }
    if (!WTCImageMatches((const struct mach_header_64 *)WTCImage)) {
        return;
    }

    const size_t specCount = sizeof(WTCHookSpecs) / sizeof(WTCHookSpecs[0]);
    if (specCount > 32) {
        return;
    }

    Class resolvedClasses[32];
    Method resolvedMethods[32];
    bool valid[32];
    bool requiredOK = true;

    for (size_t index = 0; index < specCount; index++) {
        valid[index] = WTCResolveHookSpec(&WTCHookSpecs[index], WTCImage, &resolvedClasses[index], &resolvedMethods[index]);
        if (!valid[index] && WTCHookSpecs[index].required) {
            requiredOK = false;
            break;
        }
    }

    if (!requiredOK) {
        if (attempt < 80) {
            WTCScheduleRetry(attempt + 1);
        } else if (!WTCLoggedFailure) {
            WTCLoggedFailure = true;
            NSLog(@"[WatusiCrack] Unsupported Watusi image, method signatures or existing wrappers; hooks skipped");
        }
        return;
    }

    for (size_t index = 0; index < specCount; index++) {
        if (!valid[index]) {
            continue;
        }
        Method method = resolvedMethods[index];
        IMP current = method_getImplementation(method);
        IMP *original = WTCHookSpecs[index].original;
        if (original != NULL && *original == NULL) {
            *original = current;
        }
        if (current != WTCHookSpecs[index].replacement) {
            method_setImplementation(method, WTCHookSpecs[index].replacement);
        }
    }

    Class flagsClass = objc_getClass("WSFlagsStore");
    if (flagsClass != Nil && WTCClassOwnedByImage(flagsClass, WTCImage)) {
        SEL selector = sel_registerName("licenceStateChanged");
        Method method = class_getInstanceMethod(flagsClass, selector);
        const char *licenceTypes = method != NULL ? method_getTypeEncoding(method) : NULL;
        WTCFlagsLayout layout;
        if (method != NULL && licenceTypes != NULL && strcmp(licenceTypes, "v16@0:8") == 0 &&
            WTCMethodInImage(method, WTCImage) && WTCFlagsLayoutForClass(flagsClass, &layout)) {
            IMP current = method_getImplementation(method);
            WTCOriginalLicenceStateChanged = current;
            if (current != (IMP)WTCLicenceStateChanged) {
                method_setImplementation(method, (IMP)WTCLicenceStateChanged);
            }
        }
    }

    WTCHooksInstalled = true;
    NSLog(@"[WatusiCrack] Installed runtime license hooks");
}

static void WTCImageAdded(const struct mach_header *header, intptr_t slide) {
    (void)slide;
    void *image = (void *)header;
    if (!WTCImageMatches((const struct mach_header_64 *)image)) {
        return;
    }
    WTCImage = image;
    dispatch_async(dispatch_get_main_queue(), ^{
        WTCTryInstallHooks(0);
    });
}

static void WTCImageRemoved(const struct mach_header *header, intptr_t slide) {
    (void)slide;
    void *image = (void *)header;
    __sync_bool_compare_and_swap(&WTCImage, image, NULL);
}

__attribute__((constructor)) static void WTCInitializeCrack(void) {
    _dyld_register_func_for_add_image(WTCImageAdded);
    _dyld_register_func_for_remove_image(WTCImageRemoved);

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
        if (WTCImage != NULL && !WTCHooksInstalled) {
            WTCTryInstallHooks(0);
        }
    });
}
