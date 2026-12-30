#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <dispatch/dispatch.h>
#import <pthread.h>
#import <time.h>

#import "WTCFlagPack.h"
#import "WTCFlagNames.h"

// The table is hosted in this repository so flag additions/corrections can be
// pushed without shipping a new dylib. Requests are conditional (ETag) and
// throttled; the cached copy is used offline and as the launch fallback.
static NSString *const WTCFlagPackRemoteURL =
    @"https://raw.githubusercontent.com/devilAPI/WatusiCrack/main/data/flag-names.json";
static NSString *const WTCFlagPackCacheName = @"flags-pack.json";
static NSString *const WTCFlagPackMetaName = @"flags-pack-meta.json";
static const NSTimeInterval WTCFlagPackRefreshInterval = 300.0;

static pthread_mutex_t WTCFlagPackLock = PTHREAD_MUTEX_INITIALIZER;
static dispatch_once_t WTCFlagPackInitOnce;
static NSDictionary *WTCFlagPackCurrent = nil;
static NSString *WTCFlagPackCurrentSHA = nil;
static NSDictionary *WTCFlagPackMeta = nil;
static BOOL WTCFlagPackInFlight = NO;

static NSString *WTCFlagPackDirectory(void) {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,
                                                        NSUserDomainMask, YES);
    NSString *base = paths.count > 0 ? (NSString *)paths[0] : NSTemporaryDirectory();
    return [base stringByAppendingPathComponent:@"WatusiCrack"];
}

static NSString *WTCFlagPackCachePath(void) {
    return [WTCFlagPackDirectory() stringByAppendingPathComponent:WTCFlagPackCacheName];
}

static NSString *WTCFlagPackMetaPath(void) {
    return [WTCFlagPackDirectory() stringByAppendingPathComponent:WTCFlagPackMetaName];
}

static BOOL WTCFlagPackWriteData(NSData *data, NSString *path) {
    if (data == nil || path == nil) {
        return NO;
    }
    NSString *directory = WTCFlagPackDirectory();
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    return [data writeToFile:path options:NSDataWritingAtomic error:NULL];
}

static NSDictionary *WTCFlagPackReadMeta(void) {
    NSData *data = [NSData dataWithContentsOfFile:WTCFlagPackMetaPath()];
    if (data.length == 0) {
        return [[NSDictionary alloc] init];
    }
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![parsed isKindOfClass:[NSDictionary class]]) {
        return [[NSDictionary alloc] init];
    }
    NSDictionary *source = (NSDictionary *)parsed;
    NSMutableDictionary *meta = [NSMutableDictionary dictionary];
    id etag = source[@"etag"];
    if ([etag isKindOfClass:[NSString class]] && [(NSString *)etag length] > 0) {
        meta[@"etag"] = etag;
    }
    id lastCheck = source[@"lastCheck"];
    if ([lastCheck isKindOfClass:[NSNumber class]]) {
        meta[@"lastCheck"] = lastCheck;
    }
    return [meta copy];
}

static NSString *WTCFlagPackString(id value) {
    return [value isKindOfClass:[NSString class]] ? (NSString *)value : nil;
}

static NSArray *WTCFlagPackStringArray(id value) {
    if (![value isKindOfClass:[NSArray class]]) {
        return nil;
    }
    NSMutableArray *strings = [NSMutableArray array];
    for (id item in (NSArray *)value) {
        if ([item isKindOfClass:[NSString class]] && [(NSString *)item length] > 0) {
            [strings addObject:item];
        }
    }
    return strings.count > 0 ? (NSArray *)[strings copy] : nil;
}

// Builds a Watusi-compatible pack from either the flat code -> name table
// (data/flag-names.json) or an already-pack-shaped JSON object with a "flags"
// dictionary. Returns a retained dictionary (+1) or nil when the input has no
// usable entries.
static NSDictionary *WTCFlagPackCreateFromJSONData(NSData *data) {
    if (data.length == 0) {
        return nil;
    }
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![parsed isKindOfClass:[NSDictionary class]]) {
        return nil;
    }
    NSDictionary *root = (NSDictionary *)parsed;
    NSMutableDictionary *flags = [NSMutableDictionary dictionary];

    id rawFlags = root[@"flags"];
    if ([rawFlags isKindOfClass:[NSDictionary class]]) {
        NSDictionary *sourceFlags = (NSDictionary *)rawFlags;
        for (id rawKey in sourceFlags) {
            NSString *key = WTCFlagPackString(rawKey);
            if (key.length == 0) {
                continue;
            }
            id rawEntry = sourceFlags[rawKey];
            if (![rawEntry isKindOfClass:[NSDictionary class]]) {
                continue;
            }
            NSDictionary *entry = (NSDictionary *)rawEntry;
            NSInteger numericCode = [key integerValue];
            if (numericCode <= 0) {
                continue;
            }

            NSString *name = WTCFlagPackString(entry[@"n"]);
            if (name.length == 0) {
                name = WTCFlagNameForCode((uint32_t)numericCode);
            }
            if (name.length == 0) {
                continue;
            }

            NSMutableDictionary *clean = [NSMutableDictionary dictionary];
            NSString *type = WTCFlagPackString(entry[@"t"]);
            clean[@"t"] = (type.length == 1) ? type : @"b";
            clean[@"n"] = name;

            NSString *group = WTCFlagPackString(entry[@"g"]);
            if (group.length > 0) {
                clean[@"g"] = group;
            }
            NSString *category = WTCFlagPackString(entry[@"c"]);
            if (category.length > 0) {
                clean[@"c"] = category;
            }
            id defaultValue = entry[@"d"];
            if ([defaultValue isKindOfClass:[NSNumber class]] ||
                [defaultValue isKindOfClass:[NSString class]]) {
                clean[@"d"] = defaultValue;
            }
            id locked = entry[@"l"];
            if ([locked isKindOfClass:[NSNumber class]]) {
                clean[@"l"] = locked;
            }
            id risky = entry[@"r"];
            if ([risky isKindOfClass:[NSNumber class]]) {
                clean[@"r"] = risky;
            }
            id unnamedUses = entry[@"x"];
            if ([unnamedUses isKindOfClass:[NSNumber class]]) {
                clean[@"x"] = unnamedUses;
            }
            NSArray *aliases = WTCFlagPackStringArray(entry[@"a"]);
            if (aliases != nil) {
                clean[@"a"] = aliases;
                [aliases release];
            }
            NSArray *usedIn = WTCFlagPackStringArray(entry[@"u"]);
            if (usedIn != nil) {
                clean[@"u"] = usedIn;
                [usedIn release];
            }
            flags[key] = clean;
        }
    } else {
        // Flat table: { "<code>": "<name>", ... }.
        for (id rawKey in root) {
            NSString *key = WTCFlagPackString(rawKey);
            if (key.length == 0) {
                continue;
            }
            NSInteger numericCode = [key integerValue];
            if (numericCode <= 0) {
                continue;
            }
            NSString *name = WTCFlagPackString(root[rawKey]);
            if (name.length == 0) {
                continue;
            }
            flags[key] = @{ @"t": @"b", @"n": name };
        }
    }

    if (flags.count == 0) {
        return nil;
    }

    NSMutableDictionary *pack = [NSMutableDictionary dictionary];
    NSDictionary *flagsCopy = [flags copy];
    pack[@"flags"] = flagsCopy;
    [flagsCopy release];
    id apps = root[@"apps"];
    if ([apps isKindOfClass:[NSDictionary class]]) {
        pack[@"apps"] = apps;
    }
    id gone = root[@"gone"];
    if ([gone isKindOfClass:[NSDictionary class]]) {
        pack[@"gone"] = gone;
    }
    id changes = root[@"changes"];
    if ([changes isKindOfClass:[NSArray class]]) {
        pack[@"changes"] = changes;
    }
    return [pack copy];
}

// Returns a retained SHA-256 hex string (+1).
static NSString *WTCFlagPackCreateSHA256(NSDictionary *pack) {
    if (pack == nil) {
        return nil;
    }
    NSData *canonical = [NSJSONSerialization dataWithJSONObject:pack
                                                        options:NSJSONWritingSortedKeys
                                                          error:NULL];
    if (canonical.length == 0) {
        return nil;
    }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(canonical.bytes, (CC_LONG)canonical.length, digest);
    NSMutableString *hex = [[NSMutableString alloc] initWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    static const char digits[] = "0123456789abcdef";
    for (size_t index = 0; index < CC_SHA256_DIGEST_LENGTH; index++) {
        [hex appendFormat:@"%c%c", digits[digest[index] >> 4], digits[digest[index] & 0x0f]];
    }
    return hex;
}

static void WTCFlagPackEnsureLoaded(void) {
    dispatch_once(&WTCFlagPackInitOnce, ^{
        @autoreleasepool {
            NSDictionary *initial = nil;
            NSData *cached = [NSData dataWithContentsOfFile:WTCFlagPackCachePath()];
            if (cached.length > 0) {
                initial = WTCFlagPackCreateFromJSONData(cached);
            }
            if (initial == nil) {
                NSData *embedded = WTCFlagNamesEmbeddedJSON();
                initial = WTCFlagPackCreateFromJSONData(embedded);
            }
            if (initial == nil) {
                initial = [[NSDictionary alloc] initWithObjectsAndKeys:
                    [NSDictionary dictionary], @"flags", nil];
            }

            pthread_mutex_lock(&WTCFlagPackLock);
            WTCFlagPackCurrent = initial;
            WTCFlagPackCurrentSHA = WTCFlagPackCreateSHA256(initial);
            WTCFlagPackMeta = WTCFlagPackReadMeta();
            pthread_mutex_unlock(&WTCFlagPackLock);
        }
    });
}

NSDictionary *WTCFlagPack(void) {
    WTCFlagPackEnsureLoaded();
    pthread_mutex_lock(&WTCFlagPackLock);
    NSDictionary *pack = [WTCFlagPackCurrent retain];
    pthread_mutex_unlock(&WTCFlagPackLock);
    return [pack autorelease];
}

NSString *WTCFlagPackSHA256(void) {
    WTCFlagPackEnsureLoaded();
    pthread_mutex_lock(&WTCFlagPackLock);
    NSString *sha = [WTCFlagPackCurrentSHA retain];
    pthread_mutex_unlock(&WTCFlagPackLock);
    return [sha autorelease];
}

static NSURLSession *WTCFlagPackSession(void) {
    static NSURLSession *session = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *configuration =
            [NSURLSessionConfiguration ephemeralSessionConfiguration];
        configuration.timeoutIntervalForRequest = 20.0;
        configuration.timeoutIntervalForResource = 30.0;
        configuration.HTTPMaximumConnectionsPerHost = 1;
        session = [[NSURLSession sessionWithConfiguration:configuration] retain];
    });
    return session;
}

static void WTCFlagPackPostChanged(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter]
            postNotificationName:@"FRFlagsCloudNamesDidChangeNotification"
                          object:nil];
    });
}

void WTCFlagPackCheckForUpdates(BOOL force) {
    WTCFlagPackEnsureLoaded();

    pthread_mutex_lock(&WTCFlagPackLock);
    if (WTCFlagPackInFlight) {
        pthread_mutex_unlock(&WTCFlagPackLock);
        return;
    }
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    id lastValue = WTCFlagPackMeta[@"lastCheck"];
    NSTimeInterval lastCheck = [lastValue isKindOfClass:[NSNumber class]]
        ? [(NSNumber *)lastValue doubleValue]
        : 0.0;
    if (!force && lastCheck > 0.0 && now >= lastCheck &&
        (now - lastCheck) < WTCFlagPackRefreshInterval) {
        pthread_mutex_unlock(&WTCFlagPackLock);
        return;
    }
    NSString *etag = WTCFlagPackString(WTCFlagPackMeta[@"etag"]);
    etag = etag.length > 0 ? [etag copy] : nil;
    WTCFlagPackInFlight = YES;
    pthread_mutex_unlock(&WTCFlagPackLock);

    BOOL hasCache = [[NSFileManager defaultManager] fileExistsAtPath:WTCFlagPackCachePath()];
    NSMutableURLRequest *request =
        [NSMutableURLRequest requestWithURL:[NSURL URLWithString:WTCFlagPackRemoteURL]
                                cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                            timeoutInterval:20.0];
    request.HTTPMethod = @"GET";
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [request setValue:@"WatusiCrack" forHTTPHeaderField:@"User-Agent"];
    if (hasCache && etag.length > 0) {
        [request setValue:etag forHTTPHeaderField:@"If-None-Match"];
    }
    [etag release];

    NSURLSessionDataTask *task = [WTCFlagPackSession()
        dataTaskWithRequest:request
          completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]]
            ? (NSHTTPURLResponse *)response
            : nil;
        NSInteger status = http != nil ? http.statusCode : 0;
        BOOL notModified = (error == nil && status == 304);
        BOOL ok = (error == nil && http != nil && status >= 200 && status < 300);

        NSData *cacheData = nil;
        NSDictionary *downloadPack = nil;
        NSString *downloadSHA = nil;
        if (ok && data.length > 0) {
            NSDictionary *parsed = WTCFlagPackCreateFromJSONData(data);
            if (parsed != nil) {
                NSString *sha = WTCFlagPackCreateSHA256(parsed);
                if (sha != nil) {
                    downloadPack = parsed;
                    downloadSHA = sha;
                    cacheData = [data retain];
                } else {
                    [parsed release];
                }
            }
        }

        NSString *headerEtag = nil;
        if (http != nil) {
            NSDictionary *headers = http.allHeaderFields;
            id candidate = headers[@"Etag"];
            if (candidate == nil) {
                candidate = headers[@"ETag"];
            }
            if (candidate == nil) {
                candidate = headers[@"etag"];
            }
            headerEtag = WTCFlagPackString(candidate);
        }

        NSDictionary *oldPack = nil;
        NSString *oldSHA = nil;
        NSDictionary *oldMeta = nil;
        BOOL changed = NO;

        pthread_mutex_lock(&WTCFlagPackLock);
        if (downloadPack != nil && downloadSHA != nil &&
            ![downloadSHA isEqualToString:WTCFlagPackCurrentSHA]) {
            oldPack = WTCFlagPackCurrent;
            oldSHA = WTCFlagPackCurrentSHA;
            WTCFlagPackCurrent = downloadPack;
            WTCFlagPackCurrentSHA = downloadSHA;
            downloadPack = nil;
            downloadSHA = nil;
            changed = YES;
        }
        NSString *existingEtag = WTCFlagPackString(WTCFlagPackMeta[@"etag"]);
        NSString *nextEtag = nil;
        if (notModified || (!ok && error != nil)) {
            nextEtag = existingEtag.length > 0 ? [existingEtag copy] : nil;
        } else if (ok) {
            nextEtag = headerEtag.length > 0 ? [headerEtag copy] : nil;
        } else {
            nextEtag = existingEtag.length > 0 ? [existingEtag copy] : nil;
        }

        NSMutableDictionary *newMeta = [[NSMutableDictionary alloc] init];
        if (nextEtag.length > 0) {
            newMeta[@"etag"] = nextEtag;
        }
        newMeta[@"lastCheck"] = @([[NSDate date] timeIntervalSince1970]);
        oldMeta = WTCFlagPackMeta;
        WTCFlagPackMeta = [newMeta copy];
        [newMeta release];
        WTCFlagPackInFlight = NO;
        NSDictionary *metaSnapshot = [WTCFlagPackMeta retain];
        pthread_mutex_unlock(&WTCFlagPackLock);

        NSData *metaData = [NSJSONSerialization dataWithJSONObject:metaSnapshot
                                                           options:0
                                                             error:NULL];
        if (metaData != nil) {
            WTCFlagPackWriteData(metaData, WTCFlagPackMetaPath());
        }
        [metaSnapshot release];

        if (cacheData != nil) {
            WTCFlagPackWriteData(cacheData, WTCFlagPackCachePath());
        }

        if (oldPack != nil) {
            [oldPack release];
        }
        if (oldSHA != nil) {
            [oldSHA release];
        }
        if (oldMeta != nil) {
            [oldMeta release];
        }
        if (nextEtag != nil) {
            [nextEtag release];
        }
        if (cacheData != nil) {
            [cacheData release];
        }
        if (downloadPack != nil) {
            [downloadPack release];
        }
        if (downloadSHA != nil) {
            [downloadSHA release];
        }

        if (changed) {
            WTCFlagPackPostChanged();
        }
    }];
    [task resume];
}

void WTCFlagPackStart(void) {
    WTCFlagPackEnsureLoaded();
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            WTCFlagPackCheckForUpdates(NO);
        }
    });
}
