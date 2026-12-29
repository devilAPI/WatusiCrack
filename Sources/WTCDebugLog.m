#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#import <stdarg.h>

#import "WTCDebugLog.h"

static dispatch_queue_t WTCDiagQueue(void) {
    static dispatch_queue_t queue = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.devilapi.watusicrack.diag", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static NSString *WTCDiagPath(void) {
    static NSString *path = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *directories = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        NSString *documents = directories.firstObject;
        if (documents != nil) {
            path = [documents stringByAppendingPathComponent:@"WatusiCrack.log"];
        }
    });
    return path;
}

static void WTCDiagWrite(NSString *line) {
    NSString *path = WTCDiagPath();
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (path == nil || data == nil) {
        return;
    }

    NSFileManager *manager = [NSFileManager defaultManager];
    if (![manager fileExistsAtPath:path]) {
        [manager createFileAtPath:path contents:data attributes:nil];
        return;
    }

    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (handle == nil) {
        return;
    }
    @try {
        [handle seekToEndOfFile];
        [handle writeData:data];
        [handle synchronizeFile];
    } @catch (NSException *exception) {
        NSLog(@"[WatusiCrackDiag] write failed: %@", exception);
    }
    [handle closeFile];
}

void WTCDiagLog(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);

    NSLog(@"[WatusiCrackDiag] %@", message);

    NSString *line = [NSString stringWithFormat:@"%@  %@\n", [NSDate date].description, message];
    dispatch_async(WTCDiagQueue(), ^{
        WTCDiagWrite(line);
    });

    // Some hosts cache Documents aggressively; re-sync the file periodically
    // while diagnostics are active so the contents are visible in Files.
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, WTCDiagQueue());
        if (timer == NULL) {
            return;
        }
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), 10 * NSEC_PER_SEC, NSEC_PER_SEC);
        dispatch_source_set_event_handler(timer, ^{
            NSString *path = WTCDiagPath();
            NSFileHandle *handle = path != nil ? [NSFileHandle fileHandleForUpdatingAtPath:path] : nil;
            if (handle != nil) {
                [handle synchronizeFile];
                [handle closeFile];
            }
        });
        dispatch_resume(timer);
    });
}
