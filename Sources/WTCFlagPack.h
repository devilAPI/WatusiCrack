#ifndef WATUSICRACK_FLAG_PACK_H
#define WATUSICRACK_FLAG_PACK_H

#import <Foundation/Foundation.h>
#include <stdbool.h>

// Watusi-compatible flag name pack returned to FRFlagsCloud. It contains a
// "flags" dictionary mapping numeric AB-prop codes (as strings) to entries
// with Watusi's single-letter keys ("t" type, "n" name, optional "g" group,
// "a" aliases, "c" category, "d" default, "l" locked, "r" risky, "u" usedIn,
// "x" unnamedUses). The current pack comes from the cached GitHub-hosted table
// when available, otherwise from the embedded table.
NSDictionary *WTCFlagPack(void);

// Stable SHA-256 of the current pack's canonical JSON. Watusi compares this
// value against its cached catalog to decide whether names need reloading.
NSString *WTCFlagPackSHA256(void);

// Load the cached pack (or embedded fallback) synchronously and start a
// throttled conditional download check. WTCFlagPackCheckForUpdates is used at
// launch/foreground and only performs a network request when the refresh
// interval has elapsed.
void WTCFlagPackStart(void);
void WTCFlagPackCheckForUpdates(BOOL force);

#endif
