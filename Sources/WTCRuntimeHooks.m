#import <Foundation/Foundation.h>
#import <mach-o/loader.h>
#import <mach-o/dyld.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/lock.h>
#import <dispatch/dispatch.h>
#import <string.h>
#import <stdint.h>
#import <stdbool.h>
#import <stddef.h>

#import "WTCRuntimeHooks.h"

static IMP WTCOriginalSnapshot = NULL;
static IMP WTCOriginalLicenceStateChanged = NULL;
static IMP WTCOriginalAdManagerSetInitialized = NULL;
static IMP WTCOriginalAdManagerSetDelegate = NULL;
static id WTCHiddenJIDsProvider = nil;
static dispatch_source_t WTCStateTimer = NULL;
static id WTCActivationObserver = nil;
static bool WTCHooksInstalled = false;
static bool WTCRetryPending = false;
static bool WTCLoggedFailure = false;
static bool WTCAppActive = false;

static void WTCTryInstallHooks(unsigned attempt);
static void WTCApplyFlagsState(void);
static void WTCForceLicenceState(void);
static BOOL WTCListContainsUserID(const char *listSelectorName, id jid);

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

static id WTCSharedObject(const char *className, const char *selectorName) {
    Class cls = objc_getClass(className);
    if (cls == Nil) {
        return nil;
    }
    SEL selector = sel_registerName(selectorName);
    if (class_getClassMethod(cls, selector) == NULL) {
        return nil;
    }
    return ((id (*)(id, SEL))objc_msgSend)((id)cls, selector);
}

static BOOL WTCReadSavedBool(NSString *key) {
    if (key == nil) {
        return NO;
    }
    id saver = WTCSharedObject("WSSettingsSaver", "sharedInstance");
    if (saver == nil) {
        return NO;
    }
    id value = ((id (*)(id, SEL, id))objc_msgSend)(saver, sel_registerName("objectForKey:"), key);
    if (value == nil) {
        return NO;
    }
    return ((BOOL (*)(id, SEL))objc_msgSend)(value, sel_registerName("boolValue"));
}

static BOOL WTCBoolForKey(id self, SEL command, id key) {
    (void)command;
    if (key == nil) {
        return NO;
    }
    id saver = WTCSharedObject("WSSettingsSaver", "sharedInstance");
    if (saver == nil) {
        saver = self;
    }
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

static BOOL WTCHidesWAStatusesRow(id self, SEL command) {
    (void)command;
    id saver = WTCSharedObject("WSSettingsSaver", "sharedInstance");
    id value = saver != nil
        ? ((id (*)(id, SEL, id))objc_msgSend)(saver, sel_registerName("objectForKey:"), (id)@"wStatusesBarHideWAStatuses")
        : nil;
    if (value == nil) {
        return ((BOOL (*)(id, SEL))objc_msgSend)(self, sel_registerName("isEnabled"));
    }
    return ((BOOL (*)(id, SEL))objc_msgSend)(value, sel_registerName("boolValue"));
}

static BOOL WTCListContainsUserID(const char *listSelectorName, id jid) {
    if (listSelectorName == NULL || jid == nil) {
        return NO;
    }
    id provider = WTCSharedObject("WSUsersListProvider", "shared");
    if (provider == nil) {
        return NO;
    }
    id list = ((id (*)(id, SEL))objc_msgSend)(provider, sel_registerName(listSelectorName));
    if (list == nil) {
        return NO;
    }
    return ((BOOL (*)(id, SEL, id))objc_msgSend)(list, sel_registerName("containsUserID:"), jid);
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
        id provider = WTCSharedObject("WSUsersListProvider", "shared");
        if (provider != nil) {
            id list = ((id (*)(id, SEL))objc_msgSend)(provider, sel_registerName("hiddenChatsUsersList"));
            if (list != nil) {
                result = ((id (*)(id, SEL))objc_msgSend)(list, sel_registerName("toAllJIDs"));
            }
        }
    }
    if (result == nil) {
        return nil;
    }
    NSUInteger count = ((NSUInteger (*)(id, SEL))objc_msgSend)(result, sel_registerName("count"));
    return count == 0 ? nil : result;
}

static void WTCStatusPresentViewer(id self, SEL command, id initialStatusInfo, id statusInfoItems) {
    (void)command;
    Class viewerClass = NSClassFromString(@"WAStatusViewerViewController");
    if (viewerClass == Nil) {
        return;
    }
    id viewer = ((id (*)(id, SEL))objc_msgSend)((id)viewerClass, sel_registerName("alloc"));
    if (viewer == nil) {
        return;
    }
    BOOL disableAds = WTCReadSavedBool(@"wStatusHideAds");
    id userContext = WTCSharedObject("WSContext", "mainContext");
    typedef id (*WTCViewerInit)(id, SEL, id, id, id, id, BOOL, long long, long long, BOOL, BOOL, id);
    WTCViewerInit initialize = (WTCViewerInit)objc_msgSend;
    viewer = initialize(
        viewer,
        sel_registerName("initWithStatus:initialStatusInfo:statusInfoItems:chainedStatusInfoItems:autoAdvanceChatSession:fromOrigin:originIndex:disableAds:shownFromStatusDetailScreen:userContext:"),
        nil,
        initialStatusInfo,
        statusInfoItems,
        @[],
        YES,
        0,
        0,
        disableAds,
        NO,
        userContext);
    if (viewer == nil) {
        return;
    }
    ((void (*)(id, SEL, id))objc_msgSend)(self, sel_registerName("setStatusViewerViewController:"), viewer);
    ((void (*)(id, SEL, long long))objc_msgSend)(viewer, sel_registerName("setModalPresentationStyle:"), 0);
    if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(viewer, sel_registerName("respondsToSelector:"), sel_registerName("setDelegate:"))) {
        ((void (*)(id, SEL, id))objc_msgSend)(viewer, sel_registerName("setDelegate:"), self);
    }
    id whatsApp = WTCSharedObject("FRWhatsApp", "sharedInstance");
    id chatList = whatsApp != nil
        ? ((id (*)(id, SEL))objc_msgSend)(whatsApp, sel_registerName("chatListViewController"))
        : nil;
    if (chatList == nil) {
        return;
    }
    ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(
        chatList,
        sel_registerName("presentViewController:animated:completion:"),
        viewer,
        YES,
        nil);
}

static void WTCStatusDisplayAtIndexPath(id self, SEL command, id indexPath) {
    if (indexPath == nil) {
        return;
    }
    NSInteger section = ((NSInteger (*)(id, SEL))objc_msgSend)(indexPath, sel_registerName("section"));
    NSInteger item = ((NSInteger (*)(id, SEL))objc_msgSend)(indexPath, sel_registerName("item"));
    id playlist = ((id (*)(id, SEL, NSInteger))objc_msgSend)(self, sel_registerName("playlistForSectionAtIndex:"), section);
    if (playlist == nil) {
        return;
    }
    NSUInteger count = ((NSUInteger (*)(id, SEL))objc_msgSend)(playlist, sel_registerName("count"));
    if (item < 0 || (NSUInteger)item >= count) {
        return;
    }
    id manager = WTCSharedObject("WSStatusManager", "shared");
    if (manager == nil) {
        return;
    }
    NSMutableArray *models = [NSMutableArray array];
    id initialModel = nil;
    for (NSUInteger index = 0; index < count; index++) {
        id info = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(playlist, sel_registerName("objectAtIndexedSubscript:"), index);
        id model = ((id (*)(id, SEL, id))objc_msgSend)(manager, sel_registerName("statusInfoModelForInfo:"), info);
        if (model != nil) {
            [models addObject:model];
            if ((NSInteger)index == item) {
                initialModel = model;
            }
        }
    }
    if (initialModel != nil) {
        WTCStatusPresentViewer(self, command, initialModel, models);
    }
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
    id manager = WTCSharedObject("VPfTymKxN", "shared");
    if (cls == Nil || manager == nil) {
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
    { "WSSettingsSaver", "boolForKey:", false, (IMP)WTCBoolForKey, NULL },
    { "WSHiddenChatsPredicates", "hiddenChatJIDs", true, (IMP)WTCHiddenChatJIDs, NULL },
    { "WSHiddenChatsPredicates", "hiddenStatusChatsFilterPredicate", true, (IMP)WTCHiddenStatusChatsFilterPredicate, NULL },
    { "WSHiddenChatsPredicates", "setHiddenJIDsProvider:", true, (IMP)WTCSetHiddenJIDsProvider, NULL },
    { "ONEventPolicy", "axisEnabled:", true, (IMP)WTCOnlineAxisEnabled, NULL },
    { "WSStatusesBarManager", "hidesWAStatusesRow", true, (IMP)WTCHidesWAStatusesRow, NULL },
    { "WSStatusesBarManager", "displayStatusViewerControllerAtIndexPath:", false, (IMP)WTCStatusDisplayAtIndexPath, NULL },
    { "WSStatusesBarManager", "presentStatusViewerWithInitialStatusInfo:statusInfoItems:", false, (IMP)WTCStatusPresentViewer, NULL },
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

void WTCStartRuntimeHooks(void) {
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
