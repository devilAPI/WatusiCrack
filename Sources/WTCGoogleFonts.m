#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#import <stdint.h>
#import <stdbool.h>

#import "WTCGoogleFonts.h"

// Watusi's Google Fonts flow:
//
//   FRGoogleFontCatalog -loadWithCompletion:
//        -> FRFontsCenter +sendRequest:authenticated:completion:   (public catalog)
//        -> FRGoogleFontCatalog -applyParsed:                       (build family objects)
//   FRGoogleFontCatalog -installFamily:variants:progress:completion:
//        -> FRFontsCenter +requestWithPath:query:  (authenticated file request)
//        -> FRFontsCenter +sendRequest:authenticated:completion:
//        -> installFamily:variants:files:progress:completion:
//
// On an unlicensed install the catalog is public, but the font *files* request
// requires an account token and never leaves the device. The catalog already
// carries each family's Google Fonts URL and lists the exact variant names, so
// the missing files are rebuilt directly from fonts.gstatic.com and handed to
// Watusi's own importer.

static NSString *const WTCGoogleStyleSheetURL = @"https://fonts.googleapis.com/css2?family=%@&display=swap";
// A plain browser User-Agent yields TrueType files; mobile agents get woff2,
// which Watusi's importer rejects.
static NSString *const WTCGoogleFontsUserAgent = @"Mozilla/5.0";

typedef void (^WTCGoogleFontFilesCompletion)(NSDictionary *files, NSError *error);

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

static NSString *WTCGoogleVariantToken(id variant) {
    if (![variant isKindOfClass:[NSString class]]) {
        return @"regular";
    }
    NSString *token = [(NSString *)variant lowercaseString];
    if ([token isEqualToString:@"regular"] || [token isEqualToString:@"normal"] || token.length == 0) {
        return @"regular";
    }
    return token;
}

static NSInteger WTCGoogleVariantWeight(NSString *variant) {
    NSMutableString *digits = [NSMutableString string];
    for (NSUInteger index = 0; index < variant.length; index++) {
        unichar character = [variant characterAtIndex:index];
        if (character >= '0' && character <= '9') {
            [digits appendFormat:@"%C", character];
        }
    }
    return digits.length > 0 ? digits.integerValue : 400;
}

static NSURL *WTCGoogleFontURLFromStyleSheet(NSString *css) {
    NSRange range = [css rangeOfString:@"url("];
    if (range.location == NSNotFound) {
        return nil;
    }
    NSUInteger start = NSMaxRange(range);
    NSRange closing = [css rangeOfString:@")" options:0 range:NSMakeRange(start, css.length - start)];
    if (closing.location == NSNotFound) {
        return nil;
    }
    NSString *raw = [css substringWithRange:NSMakeRange(start, closing.location - start)];
    raw = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    raw = [raw stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\"'"]];
    return raw.length > 0 ? [NSURL URLWithString:raw] : nil;
}

static NSDictionary<NSString *, NSURL *> *WTCGoogleStyleMapFromStyleSheet(NSString *css) {
    NSMutableDictionary<NSString *, NSURL *> *map = [NSMutableDictionary dictionary];
    for (NSString *block in [css componentsSeparatedByString:@"@font-face"]) {
        NSURL *fontURL = WTCGoogleFontURLFromStyleSheet(block);
        if (fontURL == nil) {
            continue;
        }
        NSString *style = ([block containsString:@"font-style: italic"] || [block containsString:@"font-style:italic"]) ? @"italic" : @"normal";
        NSRange weightRange = [block rangeOfString:@"font-weight:"];
        NSString *weight = @"400";
        if (weightRange.location != NSNotFound) {
            NSString *tail = [block substringFromIndex:NSMaxRange(weightRange)];
            NSMutableString *digits = [NSMutableString string];
            for (NSUInteger index = 0; index < tail.length; index++) {
                unichar character = [tail characterAtIndex:index];
                if (character >= '0' && character <= '9') {
                    [digits appendFormat:@"%C", character];
                } else if (digits.length > 0) {
                    break;
                }
            }
            if (digits.length > 0) {
                weight = digits;
            }
        }
        map[[NSString stringWithFormat:@"%@,%@", style, weight]] = fontURL;
    }
    return map;
}

// One css2 request returns a face per (style, weight) tuple. Requesting the
// family's full variant list in a single call covers every style the catalog
// offers and avoids Google's per-request URL style variants.
static void WTCGoogleFetchStyleMap(NSURLSession *session, NSString *family, NSArray *variants, void (^completion)(NSDictionary<NSString *, NSURL *> *map)) {
    NSMutableArray<NSString *> *tuples = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (id rawVariant in variants.count > 0 ? variants : @[ @"regular" ]) {
        NSString *variant = WTCGoogleVariantToken(rawVariant);
        NSString *style = [variant containsString:@"italic"] ? @"italic" : @"normal";
        NSString *tuple = [NSString stringWithFormat:@"%@,%@", style, @(WTCGoogleVariantWeight(variant))];
        if ([seen containsObject:tuple]) {
            continue;
        }
        [seen addObject:tuple];
        [tuples addObject:tuple];
    }

    // css2 expects the axis tuples as part of the family segment:
    // family=Roboto:ital,wght@0,400;0,700;1,400
    NSMutableCharacterSet *familyCharacters = [[NSCharacterSet URLQueryAllowedCharacterSet] mutableCopy];
    [familyCharacters removeCharactersInString:@"&=?#:+;@,"];
    NSString *encodedFamily = [family stringByAddingPercentEncodingWithAllowedCharacters:familyCharacters];
    if (tuples.count > 0) {
        encodedFamily = [encodedFamily stringByAppendingFormat:@":ital,wght@%@", [tuples componentsJoinedByString:@";"]];
    }
    NSString *urlString = [NSString stringWithFormat:WTCGoogleStyleSheetURL, encodedFamily];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                       timeoutInterval:30];
    [request setValue:WTCGoogleFontsUserAgent forHTTPHeaderField:@"User-Agent"];

    [[session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSString *css = data.length > 0 ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        completion(css.length > 0 ? WTCGoogleStyleMapFromStyleSheet(css) : @{});
    }] resume];
}

static void WTCGoogleDownloadFiles(NSURLSession *session, NSString *family, NSDictionary<NSString *, NSURL *> *variantURLs, WTCGoogleFontFilesCompletion completion) {
    NSMutableDictionary *files = [NSMutableDictionary dictionary];
    dispatch_group_t group = dispatch_group_create();
    NSLock *lock = [NSLock new];

    for (NSString *variant in variantURLs) {
        NSURL *url = variantURLs[variant];
        dispatch_group_enter(group);
        [[session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (data.length > 0) {
                NSString *base64 = [data base64EncodedStringWithOptions:0];
                if (base64.length > 0) {
                    [lock lock];
                    files[variant] = base64;
                    [lock unlock];
                }
            } else {
                NSLog(@"[WatusiCrack] Google Fonts download failed for %@ %@: %@", family, variant, error ?: @"empty response");
            }
            dispatch_group_leave(group);
        }] resume];
    }

    dispatch_group_notify(group, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        completion(files.count > 0 ? [files copy] : nil, files.count > 0 ? nil : [NSError errorWithDomain:@"FRFontsErrorDomain" code:-1 userInfo:nil]);
    });
}

#pragma mark - Install hook

static void WTCGoogleInstallFamily(id self, SEL command, id family, id variants, id progress, id completion) {
    Class cls = object_getClass((id)self);
    IMP original = WTCGoogleFontOriginalIMP(cls, command);
    if (original == NULL) {
        if (completion != NULL) {
            ((void (*)(id, id))completion)(nil, nil);
        }
        return;
    }

    NSString *familyName = [family isKindOfClass:[NSString class]]
        ? [family copy]
        : [family isKindOfClass:[NSDictionary class]] ? [family[@"family"] copy] : nil;
    if (![familyName isKindOfClass:[NSString class]] || familyName.length == 0) {
        ((void (*)(id, SEL, id, id, id, id))original)(self, command, family, variants, progress, completion);
        return;
    }

    // The blocks below outlive this call, so every argument they use must be
    // captured explicitly. Only __strong object captures are retained by the
    // compiler; IMPs, SELs and arrays referenced through variables would
    // otherwise dangle once this frame returns.
    NSArray *variantList = [variants isKindOfClass:[NSArray class]] && [(NSArray *)variants count] > 0
        ? [variants copy]
        : @[ @"regular" ];
    id familyArgument = family;
    id variantsArgument = variants;
    id progressArgument = progress;
    id completionArgument = completion;
    id target = self;
    IMP originalIMP = original;
    SEL commandSelector = command;

    // Give the server a chance first; only replace it when it yields no files.
    void (^completionBlock)(id, id) = ^(id files, id error) {
        if (files != nil) {
            if (completionArgument != NULL) {
                ((void (*)(id, id))completionArgument)(files, error);
            }
            return;
        }
        NSLog(@"[WatusiCrack] Google Fonts server install failed for %@; downloading from Google", familyName);
        NSURLSession *session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]];
        WTCGoogleFetchStyleMap(session, familyName, variantList, ^(NSDictionary<NSString *, NSURL *> *styleMap) {
            NSMutableDictionary<NSString *, NSURL *> *variantURLs = [NSMutableDictionary dictionary];
            for (id rawVariant in variantList) {
                NSString *variant = WTCGoogleVariantToken(rawVariant);
                NSString *token = [NSString stringWithFormat:@"%@,%@", [variant containsString:@"italic"] ? @"italic" : @"normal", @(WTCGoogleVariantWeight(variant))];
                NSURL *url = styleMap[token];
                if (url != nil) {
                    variantURLs[variant] = url;
                }
            }
            if (variantURLs.count == 0) {
                NSLog(@"[WatusiCrack] Google Fonts stylesheet had no usable faces for %@", familyName);
                if (completionArgument != NULL) {
                    ((void (*)(id, id))completionArgument)(nil, error);
                }
                return;
            }
            WTCGoogleDownloadFiles(session, familyName, variantURLs, ^(NSDictionary *files, NSError *downloadError) {
                [session finishTasksAndInvalidate];
                if (files == nil) {
                    NSLog(@"[WatusiCrack] Google Fonts download failed for %@: %@", familyName, downloadError ?: error);
                    if (completionArgument != NULL) {
                        ((void (*)(id, id))completionArgument)(nil, downloadError ?: error);
                    }
                    return;
                }
                NSLog(@"[WatusiCrack] Downloaded %lu Google Font file(s) for %@", (unsigned long)files.count, familyName);
                ((void (*)(id, SEL, id, id, id, id, id))originalIMP)(target, commandSelector, familyArgument, variantsArgument, files, progressArgument, completionArgument);
            });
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
    if (method == NULL) {
        return;
    }
    NSMutableDictionary<NSString *, NSValue *> *table = WTCGoogleFontOriginalIMPs();
    NSString *key = WTCGoogleFontIMPKey(cls, selector);
    IMP current = method_getImplementation(method);
    if ((IMP)table[key].pointerValue == current) {
        return;
    }
    table[key] = [NSValue valueWithPointer:(void *)current];
    method_setImplementation(method, (IMP)WTCGoogleInstallFamily);
    NSLog(@"[WatusiCrack] Google Fonts install fallback installed");
}
