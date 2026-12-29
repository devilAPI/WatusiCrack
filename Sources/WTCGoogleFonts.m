#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#import <stdint.h>
#import <stdbool.h>
#import <stdatomic.h>

#import "WTCGoogleFonts.h"
#import "WTCDebugLog.h"

// Watusi's Google Fonts flow:
//
//   FRGoogleFontCatalog -installFamily:variants:progress:completion:
//        -> FRFontsCenter +requestWithPath:query:   (account-gated file request)
//        -> installFamily:variants:files:progress:completion:
//
// The catalog is public but the file endpoint requires an account token, so on
// unlicensed installs the request never leaves the device. When the original
// install produces no files, the same styles are fetched from Google's own
// font host and handed to Watusi's importer.
//
// Lifetime rules for the blocks below: the completion block outlives the hooked
// method call, so every value it uses must be captured as an explicitly __strong
// object, or passed by value. Local IMP/SEL/temporary variables must not be
// referenced from a late block.

static NSString *const WTCGoogleStyleSheetURL = @"https://fonts.googleapis.com/css2?family=%@&display=swap";
// A plain browser User-Agent yields TrueType files; mobile agents get woff2,
// which Watusi's importer rejects.
static NSString *const WTCGoogleFontsUserAgent = @"Mozilla/5.0";

static NSMutableDictionary<NSString *, NSValue *> *WTCGoogleFontOriginalIMPs(void) {
    static NSMutableDictionary<NSString *, NSValue *> *table = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = [NSMutableDictionary dictionary];
    });
    return table;
}

static NSString *WTCGoogleFontIMPKey(Class cls, SEL selector) {
    return [NSString stringWithFormat:@"%s/%s", class_getName(cls), sel_getName(selector)];
}

static IMP WTCGoogleFontOriginalIMP(Class cls, SEL selector) {
    return (IMP)WTCGoogleFontOriginalIMPs()[WTCGoogleFontIMPKey(cls, selector)].pointerValue;
}

#pragma mark - Variant helpers

static NSString *WTCGoogleVariantToken(id variant) {
    if (![variant isKindOfClass:[NSString class]]) {
        return @"regular";
    }
    NSString *token = [(NSString *)variant lowercaseString];
    if (token.length == 0 || [token isEqualToString:@"regular"] || [token isEqualToString:@"normal"]) {
        return @"regular";
    }
    return [token copy];
}

static NSInteger WTCGoogleVariantWeight(NSString *variant) {
    NSInteger weight = 0;
    bool haveDigit = false;
    for (NSUInteger index = 0; index < variant.length; index++) {
        unichar character = [variant characterAtIndex:index];
        if (character >= '0' && character <= '9') {
            weight = weight * 10 + (NSInteger)(character - '0');
            haveDigit = true;
        } else if (haveDigit) {
            break;
        }
    }
    return haveDigit ? weight : 400;
}

// Returns the exact variant names Watusi asked for, as independent strings.
static NSArray<NSString *> *WTCGoogleVariantNames(NSArray *variants) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (id rawVariant in variants) {
        if (![rawVariant isKindOfClass:[NSString class]]) {
            continue;
        }
        NSString *name = WTCGoogleVariantToken(rawVariant);
        if (![names containsObject:name]) {
            [names addObject:name];
        }
    }
    if (names.count == 0) {
        [names addObject:@"regular"];
    }
    return [names copy];
}

static NSString *WTCGoogleVariantKey(NSString *variant) {
    NSString *style = [variant containsString:@"italic"] ? @"italic" : @"normal";
    return [NSString stringWithFormat:@"%@,%ld", style, (long)WTCGoogleVariantWeight(variant)];
}

#pragma mark - Google fetch

static NSURL *WTCGoogleFontURLFromStyleSheet(NSString *css) {
    NSRange range = [css rangeOfString:@"url("];
    if (range.location == NSNotFound) {
        return nil;
    }
    NSUInteger start = NSMaxRange(range);
    NSRange closing = [css rangeOfString:@")" options:0 range:NSMakeRange(start, css.length - start)];
    if (closing.location == NSNotFound || closing.location <= start) {
        return nil;
    }
    NSString *raw = [css substringWithRange:NSMakeRange(start, closing.location - start)];
    raw = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    raw = [raw stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\"'"]];
    return raw.length > 0 ? [NSURL URLWithString:raw] : nil;
}

static NSString *WTCGoogleWeightFromBlock(NSString *block) {
    NSRange range = [block rangeOfString:@"font-weight:"];
    if (range.location == NSNotFound) {
        return @"400";
    }
    NSUInteger position = NSMaxRange(range);
    NSMutableString *digits = [NSMutableString string];
    bool started = false;
    while (position < block.length) {
        unichar character = [block characterAtIndex:position];
        if (character >= '0' && character <= '9') {
            [digits appendFormat:@"%C", character];
            started = true;
        } else if (started) {
            break;
        }
        position++;
    }
    return digits.length > 0 ? [digits copy] : @"400";
}

static NSDictionary<NSString *, NSURL *> *WTCGoogleStyleMapFromStyleSheet(NSString *css) {
    NSMutableDictionary<NSString *, NSURL *> *map = [NSMutableDictionary dictionary];
    for (NSString *block in [css componentsSeparatedByString:@"@font-face"]) {
        NSURL *fontURL = WTCGoogleFontURLFromStyleSheet(block);
        if (fontURL == nil) {
            continue;
        }
        NSString *style = ([block containsString:@"font-style: italic"] || [block containsString:@"font-style:italic"]) ? @"italic" : @"normal";
        NSString *key = [NSString stringWithFormat:@"%@,%@", style, WTCGoogleWeightFromBlock(block)];
        map[key] = fontURL;
    }
    return [map copy];
}

static NSString *WTCGoogleStyleSheetURLForFamily(NSString *family, NSArray<NSString *> *variants) {
    // css2 expects the axis tuples as part of the family segment:
    // family=Roboto:ital,wght@0,400;0,700;1,400
    NSMutableArray<NSString *> *tuples = [NSMutableArray array];
    for (NSString *variant in variants) {
        NSString *tuple = WTCGoogleVariantKey(variant);
        if (![tuples containsObject:tuple]) {
            [tuples addObject:tuple];
        }
    }

    NSMutableCharacterSet *familyCharacters = [[NSCharacterSet URLQueryAllowedCharacterSet] mutableCopy];
    [familyCharacters removeCharactersInString:@"&=?#:+;@,"];
    NSString *encodedFamily = [family stringByAddingPercentEncodingWithAllowedCharacters:familyCharacters];
    if (encodedFamily.length == 0) {
        return nil;
    }
    if (tuples.count > 0) {
        encodedFamily = [encodedFamily stringByAppendingFormat:@":ital,wght@%@", [tuples componentsJoinedByString:@";"]];
    }
    return [NSString stringWithFormat:WTCGoogleStyleSheetURL, encodedFamily];
}

static void WTCGoogleFetchFiles(NSString *family, NSArray<NSString *> *variants, void (^completion)(NSDictionary *files)) {
    NSString *urlString = WTCGoogleStyleSheetURLForFamily(family, variants);
    NSURL *url = urlString != nil ? [NSURL URLWithString:urlString] : nil;
    if (url == nil) {
        completion(nil);
        return;
    }

    NSURLSession *session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                       timeoutInterval:30];
    [request setValue:WTCGoogleFontsUserAgent forHTTPHeaderField:@"User-Agent"];

    [[session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSString *css = data.length > 0 ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        NSDictionary<NSString *, NSURL *> *styleMap = css.length > 0 ? WTCGoogleStyleMapFromStyleSheet(css) : @{};
        if (styleMap.count == 0) {
            NSLog(@"[WatusiCrack] Google Fonts style sheet unusable for %@: %@", family, error ?: @"no faces");
            [session finishTasksAndInvalidate];
            completion(nil);
            return;
        }

        NSMutableDictionary<NSString *, NSURL *> *urls = [NSMutableDictionary dictionary];
        for (NSString *variant in variants) {
            NSURL *fontURL = styleMap[WTCGoogleVariantKey(variant)];
            if (fontURL != nil) {
                urls[variant] = fontURL;
            }
        }
        if (urls.count == 0) {
            NSLog(@"[WatusiCrack] Google Fonts had no faces matching the requested styles for %@", family);
            [session finishTasksAndInvalidate];
            completion(nil);
            return;
        }

        NSMutableDictionary *files = [NSMutableDictionary dictionary];
        NSLock *lock = [NSLock new];
        dispatch_group_t group = dispatch_group_create();
        for (NSString *variant in urls) {
            NSURL *fontURL = urls[variant];
            dispatch_group_enter(group);
            [[session dataTaskWithURL:fontURL completionHandler:^(NSData *fileData, NSURLResponse *fileResponse, NSError *fileError) {
                NSString *base64 = fileData.length > 0 ? [fileData base64EncodedStringWithOptions:0] : nil;
                if (base64.length > 0) {
                    [lock lock];
                    files[variant] = base64;
                    [lock unlock];
                } else {
                    NSLog(@"[WatusiCrack] Google Fonts download failed for %@ %@: %@",
                          family, variant, fileError ?: @"empty response");
                }
                dispatch_group_leave(group);
            }] resume];
        }
        dispatch_group_notify(group, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            [session finishTasksAndInvalidate];
            completion(files.count > 0 ? [files copy] : nil);
        });
    }] resume];
}

#pragma mark - Install hook

// Set after a fallback failure that ran on the main thread would have blocked
// the UI; once disabled the original install path runs untouched.
static bool WTCGoogleFontFallbackDisabled = false;

// Reference counting note: Watusi methods can run under Sentinel obfuscation,
// which hides the real retain count. The originals copy/retain stack arguments
// while the block only releases what it owns, so an argument block can arrive
// already released. Format only __strong scalars in blocks that outlive the
// call and never read object arguments back out of a stored block.

// Diagnostic wrapper for FRGoogleFontCatalog -loadWithCompletion:. Logs the
// catalog outcome so a failing font list can be identified from the log file.
static void WTCGoogleLoadWithCompletion(id self, SEL command, id completion) {
    IMP original = WTCGoogleFontOriginalIMP(object_getClass((id)self), command);
    WTCDiagLog(@"catalog load requested");
    if (original == NULL) {
        WTCDiagLog(@"catalog load: original missing");
        return;
    }
    id wrapped = [^(id error) {
        WTCDiagLog(@"catalog load finished (%s)", error != nil ? "error" : "ok");
        if (completion != NULL) {
            ((void (*)(id))completion)(error);
        }
    } copy];
    ((void (*)(id, SEL, id))original)(self, command, wrapped);
}

static void WTCGoogleInstallFamily(id self, SEL command, id family, id variants, id progress, id completion) {
    IMP original = WTCGoogleFontOriginalIMP(object_getClass((id)self), command);
    if (original == NULL) {
        if (completion != NULL) {
            ((void (*)(id, id))completion)(nil, nil);
        }
        return;
    }

    if (WTCGoogleFontFallbackDisabled) {
        ((void (*)(id, SEL, id, id, id, id))original)(self, command, family, variants, progress, completion);
        return;
    }

    NSString *familyName = [family isKindOfClass:[NSString class]]
        ? [(NSString *)family copy]
        : [family isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)family[@"family"] copy] : nil;
    if (familyName.length == 0) {
        ((void (*)(id, SEL, id, id, id, id))original)(self, command, family, variants, progress, completion);
        return;
    }

    // Snapshot everything the late block needs as owned objects.
    NSArray<NSString *> *variantNames = WTCGoogleVariantNames([variants isKindOfClass:[NSArray class]] ? variants : nil);
    id arguments = @[ family, variants ?: (id)[NSNull null], progress ?: (id)[NSNull null], completion ?: (id)[NSNull null] ];
    __block BOOL completed = NO;
    NSLock *stateLock = [NSLock new];

    void (^completionBlock)(id, id) = ^(id files, id error) {
        [stateLock lock];
        BOOL alreadyDone = completed;
        completed = YES;
        [stateLock unlock];
        if (alreadyDone) {
            return;
        }
        id forwardedCompletion = arguments[3] == [NSNull null] ? nil : arguments[3];
        if (files != nil) {
            if (forwardedCompletion != nil) {
                ((void (*)(id, id))forwardedCompletion)(files, error);
            }
            return;
        }
        WTCDiagLog(@"install fallback for %@ variants=%@", familyName, variantNames);
        WTCGoogleFetchFiles(familyName, variantNames, ^(NSDictionary *downloaded) {
            if (downloaded == nil) {
                WTCDiagLog(@"Google download failed for %@", familyName);
                if (forwardedCompletion != nil) {
                    ((void (*)(id, id))forwardedCompletion)(nil, error);
                }
                return;
            }
            WTCDiagLog(@"downloaded %lu file(s) for %@", (unsigned long)downloaded.count, familyName);
            id forwardFamily = arguments[0];
            id forwardVariants = arguments[1] == [NSNull null] ? nil : arguments[1];
            id forwardProgress = arguments[2] == [NSNull null] ? nil : arguments[2];
            IMP imp = WTCGoogleFontOriginalIMP(object_getClass((id)self), sel_registerName("installFamily:variants:files:progress:completion:"));
            if (imp == NULL) {
                if (forwardedCompletion != nil) {
                    ((void (*)(id, id))forwardedCompletion)(nil, error);
                }
                return;
            }
            ((void (*)(id, SEL, id, id, id, id, id))imp)(
                self,
                sel_registerName("installFamily:variants:files:progress:completion:"),
                forwardFamily, forwardVariants, downloaded, forwardProgress, forwardedCompletion);
        });
    };

    ((void (*)(id, SEL, id, id, id, id))original)(self, command, family, variants, progress, (id)completionBlock);
}

void WTCInstallGoogleFontsFallback(void) {
    Class cls = objc_getClass("FRGoogleFontCatalog");
    if (cls == Nil) {
        return;
    }
    SEL selector = sel_registerName("installFamily:variants:progress:completion:");
    Method method = class_getInstanceMethod(cls, selector);
    Method filesMethod = class_getInstanceMethod(cls, sel_registerName("installFamily:variants:files:progress:completion:"));
    if (method == NULL || filesMethod == NULL) {
        return;
    }
    NSMutableDictionary<NSString *, NSValue *> *table = WTCGoogleFontOriginalIMPs();
    NSString *key = WTCGoogleFontIMPKey(cls, selector);
    IMP current = method_getImplementation(method);
    if ((IMP)table[key].pointerValue == current) {
        return;
    }
    table[key] = [NSValue valueWithPointer:(void *)current];
    // Cache the files importer so the fallback never has to look it up late.
    NSString *filesKey = WTCGoogleFontIMPKey(cls, sel_registerName("installFamily:variants:files:progress:completion:"));
    if (table[filesKey] == nil) {
        table[filesKey] = [NSValue valueWithPointer:(void *)method_getImplementation(filesMethod)];
    }
    method_setImplementation(method, (IMP)WTCGoogleInstallFamily);

    SEL loadSelector = sel_registerName("loadWithCompletion:");
    Method loadMethod = class_getInstanceMethod(cls, loadSelector);
    if (loadMethod != NULL) {
        NSString *loadKey = WTCGoogleFontIMPKey(cls, loadSelector);
        IMP loadCurrent = method_getImplementation(loadMethod);
        if ((IMP)table[loadKey].pointerValue != loadCurrent) {
            table[loadKey] = [NSValue valueWithPointer:(void *)loadCurrent];
            method_setImplementation(loadMethod, (IMP)WTCGoogleLoadWithCompletion);
        }
    }

    static dispatch_once_t once;
    dispatch_once(&once, ^{
        WTCDiagLog(@"font fallback installed (catalog=%d)", loadMethod != NULL);
        // Reachability check for the endpoints involved, logged once per launch.
        NSURLSession *session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]];
        for (NSString *url in @[ @"https://fouadraheb.com/api/fonts/catalog",
                                 @"https://fouadraheb.com/api/fonts/files?family=Roboto&variants=regular" ]) {
            NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
            [request setValue:@"8" forHTTPHeaderField:@"X-Tweak-Product-ID"];
            [request setValue:@"2.0" forHTTPHeaderField:@"X-Tweak-Version"];
            [[session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)response statusCode] : -1;
                NSString *body = data.length > 0 ? [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(0, MIN((NSUInteger)120, data.length))] encoding:NSUTF8StringEncoding] : nil;
                WTCDiagLog(@"probe %@ -> %ld %@ %@", url.lastPathComponent, (long)status, error ?: @"", body ?: @"");
            }] resume];
        }
    });
}
