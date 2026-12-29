#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <sys/stat.h>
#import <string.h>

#import "WTCStoryDiagnostics.h"

// Temporary story-viewer diagnostics: swizzles the WSStatusesBarManager /
// WSStatusManager story chain with pass-through logging hooks so the point of
// failure can be identified from a device log or Documents/WatusiCrackDiag.log.

static IMP WTCOrigDidTap = NULL;
static IMP WTCOrigDisplay = NULL;
static IMP WTCOrigPresent = NULL;
static IMP WTCOrigModelForInfo = NULL;
static IMP WTCOrigPrefetch = NULL;
static IMP WTCOrigCellTap = NULL;
static IMP WTCOrigBarTap = NULL;
static bool WTCStoryDiagInstalled = false;

static NSString *WTCLogPath(void) {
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

    NSString *path = WTCLogPath();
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
        [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [handle closeFile];
        NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
        if ([attributes fileSize] > 512 * 1024) {
            [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
        }
    } @catch (NSException *exception) {
        NSLog(@"[WatusiCrackDiag] log write failed: %@", exception);
    }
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
        if (name != NULL && strcmp(strrchr(name, '/') ? strrchr(name, '/') + 1 : name, "Watusi.dylib") == 0) {
            base = (uintptr_t)_dyld_get_image_header(index);
            break;
        }
    }
    if (base == 0) {
        WTCLogStoryDiag(@"sentinel: Watusi.dylib not loaded");
        return;
    }
    uint32_t variant = *(volatile uint32_t *)(base + 0x4525c0u);
    uint32_t flag = *(volatile uint32_t *)(base + 0x110459cu);
    WTCLogStoryDiag(@"sentinel: base=%p variant=0x%08x helperFlag=%u", (void *)base, variant, flag);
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
        WTCLogStoryDiag(@"didTap indexPath=NIL map=%@ mapCount=%lu", map,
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

static void WTCStoryDiagPresent(id self, SEL command, id initialStatusInfo, id statusInfoItems) {
    WTCLogStoryDiag(@"presentStatusViewer initial=%@ items=%lu",
        initialStatusInfo != nil ? NSStringFromClass([initialStatusInfo class]) : @"(nil)",
        statusInfoItems != nil ? (unsigned long)[statusInfoItems count] : (unsigned long)0);
    WTCLogViewerClassState();
    WTCLogSentinelState();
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
    bool ok = true;
    ok &= WTCSwizzleInstanceMethod("WSStatusesBarItemViewCell", "didTapPhoto", (IMP)WTCStoryDiagCellTap, &WTCOrigCellTap);
    ok &= WTCSwizzleInstanceMethod("WSStatusesBarView", "statusesBarItemCellDidTapPhoto:", (IMP)WTCStoryDiagBarTap, &WTCOrigBarTap);
    ok &= WTCSwizzleInstanceMethod("WSStatusesBarManager", "didTapStatusBarItemWithIdentifier:sourceView:", (IMP)WTCStoryDiagDidTap, &WTCOrigDidTap);
    ok &= WTCSwizzleInstanceMethod("WSStatusesBarManager", "displayStatusViewerControllerAtIndexPath:", (IMP)WTCStoryDiagDisplay, &WTCOrigDisplay);
    ok &= WTCSwizzleInstanceMethod("WSStatusesBarManager", "presentStatusViewerWithInitialStatusInfo:statusInfoItems:", (IMP)WTCStoryDiagPresent, &WTCOrigPresent);
    ok &= WTCSwizzleInstanceMethod("WSStatusManager", "statusInfoModelForInfo:", (IMP)WTCStoryDiagModelForInfo, &WTCOrigModelForInfo);
    ok &= WTCSwizzleInstanceMethod("WSStatusManager", "prefetchRecentStatusesForStatusInfoModels:completion:", (IMP)WTCStoryDiagPrefetch, &WTCOrigPrefetch);

    if (WTCOrigDidTap != NULL || WTCOrigPresent != NULL) {
        WTCStoryDiagInstalled = true;
        WTCLogStoryDiag(@"story diagnostics installed (didTap=%d display=%d present=%d model=%d prefetch=%d)",
            WTCOrigDidTap != NULL, WTCOrigDisplay != NULL, WTCOrigPresent != NULL,
            WTCOrigModelForInfo != NULL, WTCOrigPrefetch != NULL);
        WTCLogViewerClassState();
        WTCLogSentinelState();
        id manager = WTCClassInstance(@"WSStatusesBarManager", @"sharedInstance");
        WTCLogStoryDiag(@"statusesBarManager=%p", (void *)manager);
    }
    if (!ok) {
        WTCLogStoryDiag(@"story diagnostics incomplete, some classes missing yet");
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
