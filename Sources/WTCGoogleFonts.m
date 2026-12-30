#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>

#import "WTCGoogleFonts.h"

// Watusi's Google Fonts install asks its own server for font file URLs:
//
//   GET /api/fonts/files?family=<name>          (account token required)
//   -> {"files": {"regular": "https://...", "500": "https://..."}}
//
// and downloads those URLs itself (FRFontsCenter installFamily:variants:files:
// progress:completion: uses downloadTaskWithURL: into a gfonts-<UUID> temp
// directory and imports from there). Without an account the request is
// refused, so installing fonts fails.
//
// This hook intercepts only that request and synthesizes the same response
// from Google's public font host: the family's variant list comes from the
// public catalog endpoint, and each variant's TrueType URL from the css2
// stylesheet. Watusi's own downloader then does all the work. Every other
// request - the public catalog included - is passed to the original
// implementation untouched.
//
// The original IMP is cached exactly once, before the hook is ever installed,
// and is never overwritten: retries can never record the hook itself as the
// original, which is what made an earlier version recurse until the stack
// overflowed.

extern void objc_release(id);
// libsystem_blocks: promote a stack block to the heap (or retain an existing
// heap block) and release it again. Blocks Watusi passes on the stack must be
// copied - not merely retained - before any asynchronous use.
extern void *_Block_copy(const void *);
extern void _Block_release(const void *);

static IMP WTCFontsOriginalIMP = NULL;

#pragma mark - Completion delivery

// Block layout: isa, flags|reserved, invoke, descriptor, captures... The
// completion block has the URLSession handler shape (data, response, error).
// The completion arrives as a stack block from Watusi's installFamily and is
// promoted to the heap by the caller (WTCFontsSendRequestHook) via _Block_copy
// before any asynchronous use; delivery releases that single reference.
static void WTCFontsDeliver(id completion, NSData *data, NSError *error) {
    if (completion != nil) {
        void *invoke = ((void **)completion)[2];
        if (invoke != NULL) {
            ((void (*)(id, NSData *, NSURLResponse *, NSError *))invoke)(completion, data, nil, error);
        }
    }
    _Block_release(completion);
}

static NSError *WTCFontsError(void) {
    return [NSError errorWithDomain:@"FRFontsErrorDomain" code:500 userInfo:nil];
}

#pragma mark - Variant helpers

static void WTCFontsStyleWeightForVariant(NSString *variant, NSInteger *style, NSInteger *weight) {
    NSInteger resolvedStyle = 0;
    NSInteger resolvedWeight = 400;
    if ([variant isKindOfClass:[NSString class]]) {
        NSString *lower = [variant lowercaseString];
        if ([lower hasSuffix:@"italic"]) {
            resolvedStyle = 1;
        }
        NSInteger digits = 0;
        BOOL haveDigits = NO;
        for (NSUInteger index = 0; index < lower.length; index++) {
            unichar character = [lower characterAtIndex:index];
            if (character >= '0' && character <= '9') {
                digits = digits * 10 + (character - '0');
                haveDigits = YES;
            } else if (haveDigits) {
                break;
            }
        }
        if (haveDigits) {
            resolvedWeight = digits;
        }
    }
    *style = resolvedStyle;
    *weight = resolvedWeight;
}

// Percent-encodes a query component without depending on NSMutableCharacterSet
// ownership rules under manual reference counting.
static NSString *WTCFontsEncodeQueryComponent(NSString *value) {
    if (value == nil) {
        return nil;
    }
    const char *utf8 = [value UTF8String];
    if (utf8 == NULL) {
        return nil;
    }
    NSMutableString *encoded = [NSMutableString string];
    for (const char *cursor = utf8; *cursor != '\0'; cursor++) {
        unsigned char byte = (unsigned char)*cursor;
        if ((byte >= 'a' && byte <= 'z') || (byte >= 'A' && byte <= 'Z') ||
            (byte >= '0' && byte <= '9') || byte == '-' || byte == '.' ||
            byte == '_' || byte == '~') {
            [encoded appendFormat:@"%c", byte];
        } else {
            [encoded appendFormat:@"%%%02X", byte];
        }
    }
    return encoded;
}

#pragma mark - Network

static NSURLSession *WTCFontsSession(void) {
    static NSURLSession *session = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        session = [[NSURLSession sessionWithConfiguration:
            [NSURLSessionConfiguration ephemeralSessionConfiguration]] retain];
    });
    return session;
}

// Public catalog, indexed by lowercased family name. Retained for the process
// lifetime on first successful fetch.
static NSDictionary *WTCFontsCatalogIndex = nil;

static void WTCFontsFetchCatalog(void (^completion)(NSDictionary *index)) {
    NSDictionary *cached = WTCFontsCatalogIndex;
    if (cached != nil) {
        completion(cached);
        return;
    }

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://fouadraheb.com/api/fonts/catalog"]];
    [request setValue:@"8" forHTTPHeaderField:@"X-Tweak-Product-ID"];
    [request setValue:@"2.0" forHTTPHeaderField:@"X-Tweak-Version"];

    [[WTCFontsSession() dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSDictionary *index = nil;
        if (data.length > 0) {
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            if ([json isKindOfClass:[NSDictionary class]]) {
                id families = ((NSDictionary *)json)[@"families"];
                if ([families isKindOfClass:[NSArray class]]) {
                    NSMutableDictionary *built = [NSMutableDictionary dictionary];
                    for (id entry in (NSArray *)families) {
                        if (![entry isKindOfClass:[NSDictionary class]]) {
                            continue;
                        }
                        NSString *name = ((NSDictionary *)entry)[@"family"];
                        if (![name isKindOfClass:[NSString class]] || name.length == 0) {
                            continue;
                        }
                        built[name.lowercaseString] = entry;
                    }
                    // alloc-init yields a +1 reference owned by the static;
                    // the copy retains all leaf objects, so it stays valid
                    // after the parsed response is released.
                    index = [[NSDictionary alloc] initWithDictionary:built];
                    WTCFontsCatalogIndex = index;
                }
            }
        }
        completion(index);
    }] resume];
}

static NSURL *WTCFontsURLFromCSSBlock(NSString *block) {
    NSRange open = [block rangeOfString:@"url("];
    if (open.location == NSNotFound) {
        return nil;
    }
    NSUInteger start = NSMaxRange(open);
    if (start >= block.length) {
        return nil;
    }
    NSRange close = [block rangeOfString:@")" options:0 range:NSMakeRange(start, block.length - start)];
    if (close.location == NSNotFound) {
        return nil;
    }
    NSString *raw = [block substringWithRange:NSMakeRange(start, close.location - start)];
    raw = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    raw = [raw stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\"'"]];
    if (raw.length == 0) {
        return nil;
    }
    return [NSURL URLWithString:raw];
}

// css2 weights may be a single value or a "100 900" range for variable fonts.
static void WTCFontsParseFace(NSString *block, NSInteger *style, NSInteger *minWeight, NSInteger *maxWeight) {
    NSInteger resolvedStyle = 0;
    NSInteger resolvedMin = 400;
    NSInteger resolvedMax = 400;

    if ([block containsString:@"font-style: italic"] || [block containsString:@"font-style:italic"]) {
        resolvedStyle = 1;
    }
    NSRange weightRange = [block rangeOfString:@"font-weight:"];
    if (weightRange.location != NSNotFound) {
        NSString *tail = [block substringFromIndex:NSMaxRange(weightRange)];
        NSInteger numbers[2] = { 0, 0 };
        NSUInteger found = 0;
        BOOL building = NO;
        for (NSUInteger index = 0; index < tail.length && found < 2; index++) {
            unichar character = [tail characterAtIndex:index];
            if (character >= '0' && character <= '9') {
                numbers[found] = numbers[found] * 10 + (character - '0');
                building = YES;
            } else {
                if (building) {
                    found++;
                    building = NO;
                }
                if (character == ';' || character == '}') {
                    break;
                }
            }
        }
        if (building) {
            found++;
        }
        if (found >= 1) {
            resolvedMin = numbers[0];
            resolvedMax = found >= 2 ? numbers[1] : numbers[0];
        }
    }
    *style = resolvedStyle;
    *minWeight = resolvedMin;
    *maxWeight = resolvedMax;
}

static void WTCFontsFetchFaces(NSString *family, NSArray *variants, void (^completion)(NSArray *faces)) {
    NSMutableArray *tuples = [NSMutableArray array];
    for (id rawVariant in variants) {
        NSInteger style = 0;
        NSInteger weight = 400;
        WTCFontsStyleWeightForVariant(rawVariant, &style, &weight);
        NSString *tuple = [NSString stringWithFormat:@"%ld,%ld", (long)style, (long)weight];
        if (![tuples containsObject:tuple]) {
            [tuples addObject:tuple];
        }
    }

    NSString *encoded = WTCFontsEncodeQueryComponent(family);
    if (encoded == nil) {
        completion(nil);
        return;
    }
    if (tuples.count > 0) {
        encoded = [encoded stringByAppendingFormat:@":ital,wght@%@", [tuples componentsJoinedByString:@";"]];
    }
    NSURL *url = [NSURL URLWithString:
        [NSString stringWithFormat:@"https://fonts.googleapis.com/css2?family=%@&display=swap", encoded]];
    if (url == nil) {
        completion(nil);
        return;
    }

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    // A plain browser user agent yields TrueType URLs; mobile agents receive
    // woff2, which Watusi's importer rejects.
    [request setValue:@"Mozilla/5.0" forHTTPHeaderField:@"User-Agent"];

    [[WTCFontsSession() dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (data.length == 0) {
            completion(nil);
            return;
        }
        NSString *css = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        NSMutableArray *faces = nil;
        if (css != nil) {
            faces = [NSMutableArray array];
            for (NSString *block in [css componentsSeparatedByString:@"@font-face"]) {
                NSURL *fontURL = WTCFontsURLFromCSSBlock(block);
                if (fontURL == nil) {
                    continue;
                }
                NSInteger style = 0;
                NSInteger minWeight = 400;
                NSInteger maxWeight = 400;
                WTCFontsParseFace(block, &style, &minWeight, &maxWeight);
                [faces addObject:@{
                    @"style": @(style),
                    @"min": @(minWeight),
                    @"max": @(maxWeight),
                    @"url": fontURL.absoluteString,
                }];
            }
            objc_release(css);
        }
        completion(faces);
    }] resume];
}

static NSString *WTCFontsURLForVariant(NSArray *faces, NSString *variant) {
    NSInteger style = 0;
    NSInteger weight = 400;
    WTCFontsStyleWeightForVariant(variant, &style, &weight);
    for (NSDictionary *face in faces) {
        if (![face isKindOfClass:[NSDictionary class]]) {
            continue;
        }
        if ([face[@"style"] integerValue] != style) {
            continue;
        }
        NSInteger minWeight = [face[@"min"] integerValue];
        NSInteger maxWeight = [face[@"max"] integerValue];
        if (weight >= minWeight && weight <= maxWeight) {
            return face[@"url"];
        }
    }
    return nil;
}

#pragma mark - Resolution

static void WTCFontsResolveFromGoogle(NSString *family, id completion) {
    WTCFontsFetchCatalog(^(NSDictionary *index) {
        NSArray *variants = nil;
        NSString *menu = nil;
        if (index != nil) {
            NSDictionary *entry = index[family.lowercaseString];
            if ([entry isKindOfClass:[NSDictionary class]]) {
                id rawVariants = entry[@"variants"];
                if ([rawVariants isKindOfClass:[NSArray class]]) {
                    variants = rawVariants;
                }
                id rawMenu = entry[@"menu"];
                if ([rawMenu isKindOfClass:[NSString class]]) {
                    menu = rawMenu;
                }
            }
        }
        if (variants == nil) {
            variants = [NSArray array];
        }

        WTCFontsFetchFaces(family, variants, ^(NSArray *faces) {
            NSMutableDictionary *files = [NSMutableDictionary dictionary];
            if (faces != nil) {
                for (id rawVariant in variants) {
                    if (![rawVariant isKindOfClass:[NSString class]]) {
                        continue;
                    }
                    NSString *url = WTCFontsURLForVariant(faces, rawVariant);
                    if (url != nil) {
                        files[rawVariant] = url;
                    }
                }
            }
            if (files.count == 0 && menu != nil) {
                // Fall back to the catalog's preview URL for the default face.
                files[@"regular"] = menu;
            }
            if (files.count == 0) {
                WTCFontsDeliver(completion, nil, WTCFontsError());
                return;
            }
            NSData *json = [NSJSONSerialization dataWithJSONObject:@{ @"files": files } options:0 error:NULL];
            if (json == nil) {
                WTCFontsDeliver(completion, nil, WTCFontsError());
                return;
            }
            WTCFontsDeliver(completion, json, nil);
        });
    });
}

#pragma mark - Hook

// +[FRFontsCenter sendRequestWithPath:query:etag:authenticated:completion:]
static void WTCFontsSendRequestHook(id self, SEL _cmd, id path, id query, id etag, BOOL authenticated, id completion) {
    if ([path isKindOfClass:[NSString class]] &&
        [(NSString *)path isEqualToString:@"/api/fonts/files"] &&
        [query isKindOfClass:[NSDictionary class]]) {
        NSString *family = ((NSDictionary *)query)[@"family"];
        if ([family isKindOfClass:[NSString class]] && family.length > 0) {
            // Watusi's completion is a stack block in installFamily's frame.
            // The stock flow only survives because NSURLSession copies it
            // synchronously; any asynchronous use must promote it the same
            // way, so take a heap copy now, while that frame is still alive.
            WTCFontsResolveFromGoogle([family copy], (id)_Block_copy(completion));
            return;
        }
    }

    // Everything else, including the public catalog request, runs unchanged.
    if (WTCFontsOriginalIMP != NULL && WTCFontsOriginalIMP != (IMP)WTCFontsSendRequestHook) {
        ((void (*)(id, SEL, id, id, id, BOOL, id))WTCFontsOriginalIMP)(self, _cmd, path, query, etag, authenticated, completion);
    }
}

void WTCInstallGoogleFontsFallback(void) {
    Class cls = objc_getClass("FRFontsCenter");
    if (cls == Nil) {
        return;
    }
    SEL selector = sel_registerName("sendRequestWithPath:query:etag:authenticated:completion:");
    Method method = class_getClassMethod(cls, selector);
    if (method == NULL) {
        return;
    }

    IMP current = method_getImplementation(method);
    if (current == (IMP)WTCFontsSendRequestHook) {
        return;  // already installed; the cached original must never be touched
    }
    if (WTCFontsOriginalIMP == NULL) {
        WTCFontsOriginalIMP = current;  // recorded once, before any hooking
    } else if (WTCFontsOriginalIMP != current) {
        return;  // the method changed since; leave it alone
    }
    method_setImplementation(method, (IMP)WTCFontsSendRequestHook);
}
