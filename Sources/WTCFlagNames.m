#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>

#import "WTCFlagNames.h"
#import "WTCFlagNamesData.h"

// The generated header holds a single JSON object mapping WhatsApp's numeric
// AB-prop codes (as strings) to the identifiers WhatsApp uses for them.
static const char WTCFlagNamesJSON[] = WTC_FLAG_NAMES_JSON;

static NSDictionary *WTCFlagNamesTable = nil;
static dispatch_once_t WTCFlagNamesOnce;

static NSDictionary *WTCFlagNamesDictionary(void) {
    dispatch_once(&WTCFlagNamesOnce, ^{
        NSData *data = [NSData dataWithBytes:WTCFlagNamesJSON
                                      length:sizeof(WTCFlagNamesJSON) - 1];
        id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if (![parsed isKindOfClass:[NSDictionary class]]) {
            return;
        }
        NSDictionary *root = (NSDictionary *)parsed;
        NSDictionary *source = root;
        id rawFlags = root[@"flags"];
        if ([rawFlags isKindOfClass:[NSDictionary class]]) {
            source = (NSDictionary *)rawFlags;
        }
        NSMutableDictionary *table = [[NSMutableDictionary alloc] initWithCapacity:source.count];
        for (id rawKey in source) {
            if (![rawKey isKindOfClass:[NSString class]]) {
                continue;
            }
            id rawValue = source[rawKey];
            NSString *name = nil;
            if ([rawValue isKindOfClass:[NSString class]]) {
                name = (NSString *)rawValue;
            } else if ([rawValue isKindOfClass:[NSDictionary class]]) {
                id rawName = ((NSDictionary *)rawValue)[@"n"];
                if ([rawName isKindOfClass:[NSString class]]) {
                    name = (NSString *)rawName;
                }
            }
            if (name.length == 0) {
                continue;
            }
            NSNumber *code = @([(NSString *)rawKey integerValue]);
            table[code] = name;
        }
        // alloc-init yields +1; the immutable copy owns its leaf objects and
        // is kept for the lifetime of the process.
        WTCFlagNamesTable = [table copy];
        [table release];
    });
    return WTCFlagNamesTable;
}

NSString *WTCFlagNameForCode(uint32_t code) {
    NSDictionary *table = WTCFlagNamesDictionary();
    if (table == nil) {
        return nil;
    }
    id name = table[@(code)];
    return [name isKindOfClass:[NSString class]] ? (NSString *)name : nil;
}

NSData *WTCFlagNamesEmbeddedJSON(void) {
    return [NSData dataWithBytes:WTCFlagNamesJSON
                          length:sizeof(WTCFlagNamesJSON) - 1];
}
