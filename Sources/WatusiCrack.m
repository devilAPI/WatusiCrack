#import "WTCSentinelService.h"
#import "WTCRuntimeHooks.h"

__attribute__((constructor)) static void WatusiCrackInitialize(void) {
    WTCStartSentinelService();
    WTCStartRuntimeHooks();
}
