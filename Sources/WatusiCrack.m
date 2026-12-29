#import "WTCSentinelService.h"
#import "WTCRuntimeHooks.h"
#import "WTCStoryDiagnostics.h"

__attribute__((constructor)) static void WatusiCrackInitialize(void) {
    WTCStartSentinelService();
    WTCStartRuntimeHooks();
    WTCStartStoryDiagnostics();
}
