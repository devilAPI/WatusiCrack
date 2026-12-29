#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <sys/stat.h>
#import <string.h>

#import "WTCStoryDiagnostics.h"
#import "WTCSentinelService.h"

// Temporary story-viewer diagnostics: swizzles the WSStatusesBarManager /
// WSStatusManager story chain with pass-through logging hooks so the point of
// failure can be identified without any debugger. The report is copied to the
// clipboard ~2.5s after the last diagnostic event and also written to
// LiveContainer's Documents root (visible in the Files app) plus the app's
// own Documents directory.

static IMP WTCOrigDidTap = NULL;
static IMP WTCOrigDisplay = NULL;
static IMP WTCOrigPresent = NULL;
static IMP WTCOrigModelForInfo = NULL;
static IMP WTCOrigPrefetch = NULL;
static IMP WTCOrigCellTap = NULL;
static IMP WTCOrigBarTap = NULL;
static IMP WTCOrigViewerInit = NULL;
static bool WTCStoryDiagInstalled = false;

static NSMutableString *WTCReport = nil;
static dispatch_source_t WTCFlushTimer = NULL;

static void WTCFlushReport(void) {
    if (WTCReport == nil || WTCReport.length == 0) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (WTCReport == nil || WTCReport.length == 0) {
            return;
        }
        id pasteboard = ((id (*)(id, SEL))objc_msgSend)((id)NSClassFromString(@"UIPasteboard"),
            sel_registerName("generalPasteboard"));
        if (pasteboard != nil) {
            NSString *report = [NSString stringWithString:WTCReport];
            ((void (*)(id, SEL, id))objc_msgSend)(pasteboard, sel_registerName("setString:"), report);
        }
    });
}

static void WTCWriteFile(NSString *path, NSString *line) {
    if (path == nil) {
        return;
    }
    @try {
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
        if (handle == nil) {
            [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            return;
        }
        [handle seekToEndOfFile];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (data != nil) {
            [handle writeData:data];
        }
        [handle closeFile];
        NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
        if ([attributes fileSize] > 512 * 1024) {
            [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
        }
    } @catch (NSException *exception) {
        NSLog(@"[WatusiCrackDiag] file write failed: %@", exception);
    }
}

static NSString *WTCContainerDocumentsPath(void) {
    static NSString *path = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bundlePath = [NSBundle mainBundle].bundlePath;
        if (bundlePath == nil) {
            return;
        }
        NSRange range = [bundlePath rangeOfString:@"/Documents/Applications/"];
        if (range.location != NSNotFound) {
            path = [[bundlePath substringToIndex:range.location + [@"Documents" length]]
                stringByAppendingPathComponent:@"WatusiCrackDiag.log"];
        }
    });
    return path;
}

static NSString *WTCAppDocumentsPath(void) {
    static NSString *path = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        NSString *documents = dirs.firstObject;
        if (documents != nil) {
            path = [documents stringByAppendingPathComponent:@"WatusiCrackDiag.log"];
        }
    });
    return path;
}

void WTCLogStoryDiag(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);

    NSString *line = [NSString stringWithFormat:@"%@ %@\n",
        [NSDate dateWithTimeIntervalSinceNow:0].description, message];
    NSLog(@"[WatusiCrackDiag] %@", message);

    if (WTCReport == nil) {
        WTCReport = [NSMutableString new];
    }
    if (WTCReport.length > 64 * 1024) {
        [WTCReport deleteCharactersInRange:NSMakeRange(0, WTCReport.length / 2)];
    }
    [WTCReport appendString:line];

    WTCWriteFile(WTCAppDocumentsPath(), line);
    WTCWriteFile(WTCContainerDocumentsPath(), line);

    // Debounced flush: copy the accumulated report to the clipboard 2.5s
    // after the most recent diagnostic event.
    if (WTCFlushTimer == NULL) {
        WTCFlushTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(WTCFlushTimer, ^{
            WTCFlushReport();
        });
        dispatch_resume(WTCFlushTimer);
    }
    dispatch_source_set_timer(WTCFlushTimer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2500 * NSEC_PER_MSEC)),
        DISPATCH_TIME_FOREVER, 0);
}

static id WTCClassInstance(NSString *className, NSString *selectorName) {
    Class cls = NSClassFromString(className);
    if (cls == Nil) {
        return nil;
    }
    SEL selector = sel_registerName(selectorName.UTF8String);
    if (class_getClassMethod(cls, selector) == NULL) {
        return nil;
    }
    return ((id (*)(id, SEL))objc_msgSend)((id)cls, selector);
}

static NSInteger WTCIntegerOf(id object, const char *selectorName) {
    if (object == nil) {
        return -1;
    }
    return ((NSInteger (*)(id, SEL))objc_msgSend)(object, sel_registerName(selectorName));
}

static void WTCLogSentinelState(void) {
    uintptr_t base = 0;
    uint32_t imageCount = _dyld_image_count();
    for (uint32_t index = 0; index < imageCount; index++) {
        const char *name = _dyld_get_image_name(index);
        const char *last = name != NULL ? strrchr(name, '/') : NULL;
        if (name != NULL && strcmp(last != NULL ? last + 1 : name, "Watusi.dylib") == 0) {
            base = (uintptr_t)_dyld_get_image_header(index);
            break;
        }
    }
    if (base == 0) {
        WTCLogStoryDiag(@"sentinel: Watusi.dylib not loaded");
        return;
    }
    uint32_t variant = *(volatile uint32_t *)(base + 0x4525c0u);
    uint32_t helperFlag = *(volatile uint32_t *)(base + 0x110459cu);
    const uint8_t *state = (const uint8_t *)(base + 0x11045a8u);
    NSMutableString *hex = [NSMutableString new];
    for (int index = 0; index < 16; index++) {
        [hex appendFormat:@"%02x", state[index]];
    }
    WTCLogStoryDiag(@"sentinel: base=%p variant=0x%08x helperFlag=%u state=%@",
        (void *)base, variant, helperFlag, hex);
}

static void WTCLogViewerClassState(void) {
    Class viewer = NSClassFromString(@"WAStatusViewerViewController");
    if (viewer == Nil) {
        WTCLogStoryDiag(@"viewer class: NOT FOUND");
        return;
    }
    BOOL responds = ((BOOL (*)(id, SEL, SEL))objc_msgSend)(
        (id)viewer,
        sel_registerName("instancesRespondToSelector:"),
        sel_registerName("initWithStatus:initialStatusInfo:statusInfoItems:chainedStatusInfoItems:autoAdvanceChatSession:fromOrigin:originIndex:disableAds:shownFromStatusDetailScreen:userContext:"));
    WTCLogStoryDiag(@"viewer class: found=%p respondsTo10ArgInit=%d", (void *)viewer, responds);
}

static const char *WTCViewerInitSelector = "initWithStatus:initialStatusInfo:statusInfoItems:chainedStatusInfoItems:autoAdvanceChatSession:fromOrigin:originIndex:disableAds:shownFromStatusDetailScreen:userContext:";

static id WTCStoryDiagViewerInit(id self, SEL command, id status, id initialStatusInfo, id statusInfoItems, id chainedStatusInfoItems, BOOL autoAdvanceChatSession, long long fromOrigin, long long originIndex, BOOL disableAds, BOOL shownFromStatusDetailScreen, id userContext) {
    WTCLogStoryDiag(@"viewerInit enter self=%p status=%@ initial=%@ items=%lu chained=%lu autoAdvance=%d fromOrigin=%lld originIndex=%lld disableAds=%d shownFromDetail=%d userContext=%@",
        (void *)self,
        status != nil ? NSStringFromClass([status class]) : @"(nil)",
        initialStatusInfo != nil ? NSStringFromClass([initialStatusInfo class]) : @"(nil)",
        statusInfoItems != nil ? (unsigned long)[statusInfoItems count] : (unsigned long)0,
        chainedStatusInfoItems != nil ? (unsigned long)[chainedStatusInfoItems count] : (unsigned long)0,
        autoAdvanceChatSession, (long long)fromOrigin, (long long)originIndex, disableAds, shownFromStatusDetailScreen,
        userContext != nil ? NSStringFromClass([userContext class]) : @"(nil)");
    id result = WTCOrigViewerInit != NULL
        ? ((id (*)(id, SEL, id, id, id, id, BOOL, long long, long long, BOOL, BOOL, id))WTCOrigViewerInit)(
            self, command, status, initialStatusInfo, statusInfoItems, chainedStatusInfoItems,
            autoAdvanceChatSession, fromOrigin, originIndex, disableAds, shownFromStatusDetailScreen, userContext)
        : nil;
    WTCLogStoryDiag(@"viewerInit returned %@", result != nil ? NSStringFromClass([result class]) : @"(nil)");
    if (result == nil) {
        // Retry once with identical arguments: distinguishes deterministic
        // argument/state rejection from a transient first-call failure.
        result = ((id (*)(id, SEL, id, id, id, id, BOOL, long long, long long, BOOL, BOOL, id))objc_msgSend)(
            self, command, status, initialStatusInfo, statusInfoItems, chainedStatusInfoItems,
            autoAdvanceChatSession, fromOrigin, originIndex, disableAds, shownFromStatusDetailScreen, userContext);
        WTCLogStoryDiag(@"viewerInit retry returned %@", result != nil ? NSStringFromClass([result class]) : @"(nil)");
    }
    return result;
}

static void WTCLogViewerInitImplementation(void) {
    Class viewer = NSClassFromString(@"WAStatusViewerViewController");
    if (viewer == Nil) {
        return;
    }
    Method method = class_getInstanceMethod(viewer, sel_registerName(WTCViewerInitSelector));
    if (method == NULL) {
        WTCLogStoryDiag(@"viewerInit IMP: method missing");
        return;
    }
    uintptr_t imp = (uintptr_t)method_getImplementation(method);
    uintptr_t watusiBase = 0;
    uintptr_t watusiEnd = 0;
    uint32_t imageCount = _dyld_image_count();
    for (uint32_t index = 0; index < imageCount; index++) {
        const char *name = _dyld_get_image_name(index);
        const char *last = name != NULL ? strrchr(name, '/') : NULL;
        if (name != NULL && strcmp(last != NULL ? last + 1 : name, "Watusi.dylib") == 0) {
            const struct mach_header *header = _dyld_get_image_header(index);
            watusiBase = (uintptr_t)header;
            watusiEnd = watusiBase + 0xf04000u;
            break;
        }
    }
    WTCLogStoryDiag(@"viewerInit IMP=%p watusi=%p..%p inWatusi=%d",
        (void *)imp, (void *)watusiBase, (void *)watusiEnd,
        watusiBase != 0 && imp >= watusiBase && imp < watusiEnd);
}

static void WTCStoryDiagCellTap(id self, SEL command) {
    id delegate = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("delegate"));
    id item = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("item"));
    WTCLogStoryDiag(@"cell didTapPhoto cell=%p item=%@ delegate=%@", (void *)self,
        item != nil ? NSStringFromClass([item class]) : @"(nil)", (void *)delegate);
    if (WTCOrigCellTap != NULL) {
        ((void (*)(id, SEL))WTCOrigCellTap)(self, command);
    }
}

static void WTCStoryDiagBarTap(id self, SEL command, id cell) {
    id identifier = ((id (*)(id, SEL, id))objc_msgSend)(self, sel_registerName("itemIdentifierForCell:"), cell);
    id delegate = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("delegate"));
    WTCLogStoryDiag(@"bar didTapPhoto cell=%p identifier=%@ delegate=%@", (void *)cell,
        identifier != nil ? identifier : @"(nil)", (void *)delegate);
    if (WTCOrigBarTap != NULL) {
        ((void (*)(id, SEL, id))WTCOrigBarTap)(self, command, cell);
    }
}

static void WTCStoryDiagDidTap(id self, SEL command, id identifier, id sourceView) {
    WTCLogStoryDiag(@"didTap identifier=%@ self=%p", identifier, self);
    id indexPath = identifier != nil
        ? ((id (*)(id, SEL, id))objc_msgSend)(self, sel_registerName("indexPathForIdentifier:"), identifier)
        : nil;
    if (indexPath == nil) {
        id map = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("indexPathsByIdentifier"));
        WTCLogStoryDiag(@"didTap indexPath=NIL mapCount=%lu",
            map != nil ? (unsigned long)[map count] : (unsigned long)0);
    } else {
        NSInteger section = WTCIntegerOf(indexPath, "section");
        NSInteger item = WTCIntegerOf(indexPath, "item");
        id displaySection = ((id (*)(id, SEL, NSInteger))objc_msgSend)(self, sel_registerName("displaySectionAtIndex:"), section);
        NSInteger kind = WTCIntegerOf(displaySection, "kind");
        id ownInfo = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("ownInfo"));
        NSInteger totalCount = WTCIntegerOf(ownInfo, "totalCount");
        id playlist = ((id (*)(id, SEL, NSInteger))objc_msgSend)(self, sel_registerName("playlistForSectionAtIndex:"), section);
        WTCLogStoryDiag(@"didTap section=%lld item=%lld kind=%lld totalCount=%lld playlistCount=%lu",
            (long long)section, (long long)item, (long long)kind, (long long)totalCount,
            playlist != nil ? (unsigned long)[playlist count] : (unsigned long)0);
    }
    if (WTCOrigDidTap != NULL) {
        ((void (*)(id, SEL, id, id))WTCOrigDidTap)(self, command, identifier, sourceView);
    }
}

static void WTCStoryDiagDisplay(id self, SEL command, id indexPath) {
    NSInteger section = indexPath != nil ? WTCIntegerOf(indexPath, "section") : -1;
    NSInteger item = indexPath != nil ? WTCIntegerOf(indexPath, "item") : -1;
    id playlist = section >= 0
        ? ((id (*)(id, SEL, NSInteger))objc_msgSend)(self, sel_registerName("playlistForSectionAtIndex:"), section)
        : nil;
    NSUInteger count = playlist != nil ? [playlist count] : 0;
    BOOL opening = WTCIntegerOf(self, "openingStatusViewer") != 0;
    WTCLogStoryDiag(@"displayStatusViewer section=%lld item=%lld playlistCount=%lu alreadyOpening=%d",
        (long long)section, (long long)item, (unsigned long)count, opening);
    if (WTCOrigDisplay != NULL) {
        ((void (*)(id, SEL, id))WTCOrigDisplay)(self, command, indexPath);
    }
    WTCLogStoryDiag(@"displayStatusViewer returned, openingStatusViewer now %d",
        WTCIntegerOf(self, "openingStatusViewer") != 0);
}

static void WTCLogDecryptedViewerClassName(void) {
    uintptr_t base = 0;
    uint32_t imageCount = _dyld_image_count();
    for (uint32_t index = 0; index < imageCount; index++) {
        const char *name = _dyld_get_image_name(index);
        const char *last = name != NULL ? strrchr(name, '/') : NULL;
        if (name != NULL && strcmp(last != NULL ? last + 1 : name, "Watusi.dylib") == 0) {
            base = (uintptr_t)_dyld_get_image_header(index);
            break;
        }
    }
    if (base == 0) {
        return;
    }
    typedef uint64_t (*WTCHelperFn)(uint64_t seed);
    WTCHelperFn helper = (WTCHelperFn)(base + 0x45259cu);
    const uint8_t *encrypted = (const uint8_t *)(base + 0xd82f80u);
    const uint64_t seedBase = 0x1be4d23f1645d528ull;

    uint32_t helperFlagBefore = *(volatile uint32_t *)(base + 0x110459cu);
    uint8_t plaintext[29];
    memset(plaintext, 0, sizeof(plaintext));
    uint64_t outputs[4] = {0, 0, 0, 0};
    for (int round = 0; round < 4; round++) {
        outputs[round] = helper(seedBase | (uint64_t)round);
    }
    for (int index = 0; index < 28; index++) {
        uint64_t output = outputs[index / 8];
        int shift = (index % 8) * 8;
        uint8_t keyByte = (uint8_t)(output >> shift);
        plaintext[index] = (uint8_t)(encrypted[index] ^ keyByte);
    }
    uint32_t helperFlagAfter = *(volatile uint32_t *)(base + 0x110459cu);
    WTCLogStoryDiag(@"decrypt: helper outputs %016llx %016llx %016llx %016llx flag %u->%u",
        (unsigned long long)outputs[0], (unsigned long long)outputs[1],
        (unsigned long long)outputs[2], (unsigned long long)outputs[3],
        helperFlagBefore, helperFlagAfter);
    WTCLogStoryDiag(@"decrypt: plaintext='%s' (expected 'WAStatusViewerViewController')", (const char *)plaintext);
    Class resolved = NSClassFromString([NSString stringWithUTF8String:(const char *)plaintext]);
    WTCLogStoryDiag(@"decrypt: NSClassFromString -> %p (real class %p)", (void *)resolved,
        (void *)NSClassFromString(@"WAStatusViewerViewController"));
}

static void WTCStoryDiagPresent(id self, SEL command, id initialStatusInfo, id statusInfoItems) {
    WTCLogStoryDiag(@"presentStatusViewer initial=%@ items=%lu",
        initialStatusInfo != nil ? NSStringFromClass([initialStatusInfo class]) : @"(nil)",
        statusInfoItems != nil ? (unsigned long)[statusInfoItems count] : (unsigned long)0);
    WTCLogViewerClassState();
    WTCLogViewerInitImplementation();
    WTCLogDecryptedViewerClassName();
    WTCLogSentinelState();
    WTCLogStoryDiag(@"sentinel: story keystream served %llu times",
        (unsigned long long)WTCStoryKeystreamServed());
    if (WTCOrigPresent != NULL) {
        ((void (*)(id, SEL, id, id))WTCOrigPresent)(self, command, initialStatusInfo, statusInfoItems);
    }
    id viewer = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("statusViewerViewController"));
    WTCLogStoryDiag(@"presentStatusViewer returned, viewer=%p", (void *)viewer);
}

static id WTCStoryDiagModelForInfo(id self, SEL command, id info) {
    id model = WTCOrigModelForInfo != NULL
        ? ((id (*)(id, SEL, id))WTCOrigModelForInfo)(self, command, info)
        : nil;
    WTCLogStoryDiag(@"statusInfoModelForInfo info=%@ -> %@",
        info != nil ? NSStringFromClass([info class]) : @"(nil)",
        model == nil ? @"(nil)" : NSStringFromClass([model class]));
    return model;
}

static void WTCStoryDiagPrefetch(id self, SEL command, id models, id completion) {
    WTCLogStoryDiag(@"prefetchRecentStatuses models=%lu completion=%d",
        models != nil ? (unsigned long)[models count] : (unsigned long)0, completion != nil);
    if (WTCOrigPrefetch != NULL) {
        ((void (*)(id, SEL, id, id))WTCOrigPrefetch)(self, command, models, completion);
    }
}

static bool WTCSwizzleInstanceMethod(const char *className, const char *selectorName, IMP replacement, IMP *originalOut) {
    Class cls = objc_getClass(className);
    if (cls == Nil) {
        return false;
    }
    SEL selector = sel_registerName(selectorName);
    Method method = class_getInstanceMethod(cls, selector);
    if (method == NULL) {
        return false;
    }
    IMP current = method_getImplementation(method);
    if (current == replacement) {
        return true;
    }
    *originalOut = current;
    method_setImplementation(method, replacement);
    return true;
}

static void WTCTryInstallStoryDiagnostics(void) {
    if (WTCStoryDiagInstalled) {
        return;
    }
    WTCSwizzleInstanceMethod("WSStatusesBarItemViewCell", "didTapPhoto", (IMP)WTCStoryDiagCellTap, &WTCOrigCellTap);
    WTCSwizzleInstanceMethod("WSStatusesBarView", "statusesBarItemCellDidTapPhoto:", (IMP)WTCStoryDiagBarTap, &WTCOrigBarTap);
    WTCSwizzleInstanceMethod("WSStatusesBarManager", "didTapStatusBarItemWithIdentifier:sourceView:", (IMP)WTCStoryDiagDidTap, &WTCOrigDidTap);
    WTCSwizzleInstanceMethod("WSStatusesBarManager", "displayStatusViewerControllerAtIndexPath:", (IMP)WTCStoryDiagDisplay, &WTCOrigDisplay);
    WTCSwizzleInstanceMethod("WSStatusesBarManager", "presentStatusViewerWithInitialStatusInfo:statusInfoItems:", (IMP)WTCStoryDiagPresent, &WTCOrigPresent);
    WTCSwizzleInstanceMethod("WSStatusManager", "statusInfoModelForInfo:", (IMP)WTCStoryDiagModelForInfo, &WTCOrigModelForInfo);
    WTCSwizzleInstanceMethod("WSStatusManager", "prefetchRecentStatusesForStatusInfoModels:completion:", (IMP)WTCStoryDiagPrefetch, &WTCOrigPrefetch);
    WTCSwizzleInstanceMethod("WAStatusViewerViewController", WTCViewerInitSelector, (IMP)WTCStoryDiagViewerInit, &WTCOrigViewerInit);

    if (WTCOrigDidTap != NULL || WTCOrigPresent != NULL) {
        WTCStoryDiagInstalled = true;
        WTCLogStoryDiag(@"story diagnostics installed (cell=%d bar=%d didTap=%d display=%d present=%d model=%d prefetch=%d viewerInit=%d)",
            WTCOrigCellTap != NULL, WTCOrigBarTap != NULL, WTCOrigDidTap != NULL, WTCOrigDisplay != NULL,
            WTCOrigPresent != NULL, WTCOrigModelForInfo != NULL, WTCOrigPrefetch != NULL, WTCOrigViewerInit != NULL);
        WTCLogViewerClassState();
        WTCLogSentinelState();
        id manager = WTCClassInstance(@"WSStatusesBarManager", @"sharedInstance");
        WTCLogStoryDiag(@"statusesBarManager=%p", (void *)manager);
    }
}

void WTCStartStoryDiagnostics(void) {
    WTCTryInstallStoryDiagnostics();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!WTCStoryDiagInstalled) {
            WTCTryInstallStoryDiagnostics();
        }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!WTCStoryDiagInstalled) {
            WTCTryInstallStoryDiagnostics();
        }
    });
}
