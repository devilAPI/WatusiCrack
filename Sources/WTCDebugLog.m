#import <Foundation/Foundation.h>
#import <stdarg.h>
#import <string.h>
#import <stdlib.h>
#import <unistd.h>
#import <fcntl.h>
#import <pthread.h>

#import "WTCDebugLog.h"

// Deliberately dependency-free: no dispatch blocks, no Objective-C captures and
// no NSFileHandle. A failing diagnostic must never take the app down, which is
// what happened when a block-based writer sent a bad selector on a worker queue.
// The log is appended with POSIX write(2) under a mutex.

static pthread_mutex_t WTCDiagLock = PTHREAD_MUTEX_INITIALIZER;
static char *WTCDiagFilePath = NULL;

static void WTCDiagPreparePath(void) {
    if (WTCDiagFilePath != NULL) {
        return;
    }
    NSArray *directories = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if (directories.count == 0) {
        return;
    }
    NSString *path = [directories[0] stringByAppendingPathComponent:@"WatusiCrack.log"];
    if (path.length == 0) {
        return;
    }
    const char *fileSystemPath = [path fileSystemRepresentation];
    if (fileSystemPath != NULL) {
        WTCDiagFilePath = strdup(fileSystemPath);
    }
}

void WTCDiagLog(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);

    if (message == nil) {
        return;
    }
    // Only log to the file: NSLog can call back into Watusi's obfuscated hooks
    // and deadlock/abort when a font completion block is running.

    WTCDiagPreparePath();
    if (WTCDiagFilePath == NULL) {
        return;
    }

    // Concatenate rather than format: the caller's arguments have already been
    // expanded once, and re-formatting them here would interpret stray "%"
    // sequences a second time.
    NSString *line = [[[NSDate date].description stringByAppendingString:@"  "] stringByAppendingString:message];
    line = [line stringByAppendingString:@"\n"];
    const char *utf8 = [line UTF8String];
    if (utf8 == NULL) {
        return;
    }
    size_t remaining = strlen(utf8);
    const char *cursor = utf8;

    pthread_mutex_lock(&WTCDiagLock);
    int descriptor = open(WTCDiagFilePath, O_WRONLY | O_APPEND | O_CREAT, 0644);
    if (descriptor >= 0) {
        while (remaining > 0) {
            ssize_t written = write(descriptor, cursor, remaining);
            if (written <= 0) {
                break;
            }
            cursor += written;
            remaining -= (size_t)written;
        }
        close(descriptor);
    }
    pthread_mutex_unlock(&WTCDiagLock);
}
