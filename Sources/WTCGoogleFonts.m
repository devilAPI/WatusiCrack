#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#import <stdint.h>
#import <stdbool.h>

#import "WTCGoogleFonts.h"

// Watusi builds its Google Fonts requests through
// `FRFontsCenter +requestWithPath:query:`. When no account session is active
// (unlicensed/cracked installs) that method returns nil, so the request is
// never sent and the UI reports a login problem. The font catalog is public,
// so instead of dropping the request it is rebuilt with the same base URL and
// tweak headers the client uses for its public endpoints.

static NSString *const WTCFontsServerBaseURL = @"https://fouadraheb.com";

static NSMutableDictionary<NSString *, NSValue *> *WTCFontOriginalIMPs(void) {
    static NSMutableDictionary<NSString *, NSValue *> *table = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = [NSMutableDictionary dictionary];
    });
    return table;
}

static NSString *WTCFontIMPKey(Class cls, SEL selector) {
    return [NSString stringWithFormat:@"%s/%s", class_getName(cls), sel_getName(selector)];
}

static IMP WTCFontOriginalIMP(Class cls, SEL selector) {
    return (IMP)WTCFontOriginalIMPs()[WTCFontIMPKey(cls, selector)].pointerValue;
}

static NSString *WTCPercentEncoded(NSString *value) {
    return [value stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
}

static NSString *WTCFontQueryString(id query) {
    NSMutableArray<NSString *> *pairs = [NSMutableArray array];
    if ([query isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dictionary = query;
        for (NSString *name in dictionary) {
            if (![name isKindOfClass:[NSString class]] || name.length == 0) {
                continue;
            }
            id rawValue = dictionary[name];
            NSString *value = nil;
            if ([rawValue isKindOfClass:[NSString class]]) {
                value = rawValue;
            } else if ([rawValue isKindOfClass:[NSNumber class]]) {
                value = [rawValue stringValue];
            } else if ([rawValue isKindOfClass:[NSArray class]]) {
                NSMutableArray<NSString *> *parts = [NSMutableArray array];
                for (id item in (NSArray *)rawValue) {
                    [parts addObject:[item isKindOfClass:[NSString class]] ? item : [item description]];
                }
                value = [parts componentsJoinedByString:@","];
            }
            if (value.length == 0) {
                continue;
            }
            [pairs addObject:[NSString stringWithFormat:@"%@=%@", WTCPercentEncoded(name), WTCPercentEncoded(value)]];
        }
    } else if ([query isKindOfClass:[NSString class]]) {
        for (NSString *pair in [(NSString *)query componentsSeparatedByString:@"&"]) {
            NSRange separator = [pair rangeOfString:@"="];
            if (separator.location == NSNotFound || separator.location == 0) {
                continue;
            }
            NSString *name = [pair substringToIndex:separator.location];
            NSString *value = [pair substringFromIndex:NSMaxRange(separator)];
            if (value.length == 0) {
                continue;
            }
            [pairs addObject:[NSString stringWithFormat:@"%@=%@",
                WTCPercentEncoded(name),
                WTCPercentEncoded([value stringByRemovingPercentEncoding] ?: value)]];
        }
    }
    return pairs.count > 0 ? [pairs componentsJoinedByString:@"&"] : nil;
}

// FRFontsCenter +requestWithPath:query: — the host session decides whether a
// request can be built at all. Always build it and let the server answer.
static id WTCFontsRequestWithPath(id self, SEL command, NSString *path, id query) {
    if ([path isKindOfClass:[NSString class]] && path.length > 0) {
        NSString *requestPath = [path hasPrefix:@"/"] ? path : [@"/" stringByAppendingString:path];
        while ([requestPath hasSuffix:@"/"] && requestPath.length > 1) {
            requestPath = [requestPath substringToIndex:requestPath.length - 1];
        }
        NSMutableString *urlString = [NSMutableString stringWithString:[WTCFontsServerBaseURL stringByAppendingString:requestPath]];
        NSString *queryString = WTCFontQueryString(query);
        if (queryString != nil) {
            [urlString appendFormat:@"?%@", queryString];
        }
        NSURL *url = [NSURL URLWithString:urlString];
        if (url != nil) {
            NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
                                                                   cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                               timeoutInterval:30];
            [request setHTTPMethod:@"GET"];
            [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
            [request setValue:@"8" forHTTPHeaderField:@"X-Tweak-Product-ID"];
            [request setValue:@"2.0" forHTTPHeaderField:@"X-Tweak-Version"];
            return request;
        }
    }

    Class cls = object_getClass(self);
    IMP original = cls != Nil ? WTCFontOriginalIMP(cls, command) : NULL;
    if (original != NULL) {
        return ((id (*)(id, SEL, id, id))original)(self, command, path, query);
    }
    return nil;
}

void WTCInstallGoogleFontsFallback(void) {
    Class cls = objc_getClass("FRFontsCenter");
    if (cls == Nil) {
        return;
    }
    SEL selector = sel_registerName("requestWithPath:query:");
    Method method = class_getClassMethod(cls, selector);
    if (method == NULL) {
        return;
    }
    NSMutableDictionary<NSString *, NSValue *> *table = WTCFontOriginalIMPs();
    NSString *key = WTCFontIMPKey(cls, selector);
    IMP current = method_getImplementation(method);
    if ((IMP)table[key].pointerValue == current) {
        return;
    }
    table[key] = [NSValue valueWithPointer:(void *)current];
    method_setImplementation(method, (IMP)WTCFontsRequestWithPath);
    NSLog(@"[WatusiCrack] Google Fonts request builder installed");
}
