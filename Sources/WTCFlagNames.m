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
        NSDictionary *source = (NSDictionary *)parsed;
        NSMutableDictionary *table = [[NSMutableDictionary alloc] initWithCapacity:source.count];
        for (id rawKey in source) {
            id rawValue = source[rawKey];
            if (![rawKey isKindOfClass:[NSString class]] ||
                ![rawValue isKindOfClass:[NSString class]]) {
                continue;
            }
            NSString *name = (NSString *)rawValue;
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
