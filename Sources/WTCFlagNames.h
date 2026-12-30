#ifndef WATUSICRACK_FLAG_NAMES_H
#define WATUSICRACK_FLAG_NAMES_H

#import <Foundation/Foundation.h>
#include <stdint.h>

// Offline fallback for Watusi's flag names. Watusi normally downloads the
// human-readable names from its licensed cloud pack; when that pack is not
// available (licence bypassed, offline, or signature rejected) every flag is
// shown as "Flag #<code>". This returns WhatsApp's own identifier for a config
// code from the embedded AB-prop catalogue, or nil when the code is unknown.
NSString *WTCFlagNameForCode(uint32_t code);

// The embedded JSON table as raw UTF-8 data, used to build the offline pack.
NSData *WTCFlagNamesEmbeddedJSON(void);

#endif
