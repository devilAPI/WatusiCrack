#ifndef WATUSICRACK_DEBUG_LOG_H
#define WATUSICRACK_DEBUG_LOG_H

#import <Foundation/Foundation.h>

// Temporary on-device diagnostic log. Writes to Documents/WatusiCrack.log in the
// WhatsApp container so it can be pulled through the Files app.
void WTCDiagLog(NSString *format, ...);

#endif
