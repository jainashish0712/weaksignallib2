// WeakSignal.h — what the HUD and the self-test read from WeakSignal.m.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Requests needed in each column before the HUD shows a % change.
static const NSInteger WSMinSample = 20;

FOUNDATION_EXTERN BOOL WSIsOn(void);              // tuning new sessions and requests now
FOUNDATION_EXTERN void WSSetOn(BOOL on);          // the manual switch; it also turns A/B off
FOUNDATION_EXTERN BOOL WSABEveryLaunch(void);     // alternate on/off each launch (default YES)
FOUNDATION_EXTERN void WSSetABEveryLaunch(BOOL ab);
FOUNDATION_EXTERN BOOL WSCellularOnly(void);      // count only requests made on cellular (default YES)
FOUNDATION_EXTERN void WSSetCellularOnly(BOOL only);
FOUNDATION_EXTERN BOOL WSOnCellular(void);        // the current path uses cellular

// @{@"with": bucket, @"without": bucket, @"sessions": tuned sessions this launch}. A bucket holds the counts
// @"count", @"failed", @"rescued" (failures answered from the cache), @"fresh" (requests that needed a new
// connection) and the medians in seconds @"total", @"ttfb" (-1 with no samples).
FOUNDATION_EXTERN NSDictionary *WSSnapshot(void);
FOUNDATION_EXTERN void WSResetStats(void);

// For an app's own network stack (WeakSignalInstagram.m). Its settings are made once at launch, so its requests go
// in the column of the state the launch started with.
FOUNDATION_EXTERN void WSStart(void);   // idempotent; call before anything else from another constructor
FOUNDATION_EXTERN BOOL WSLaunchOn(void);
// One request on the app's stack: seconds, -1 when unknown. Snapshot columns @"app-with" / @"app-without".
FOUNDATION_EXTERN void WSRecordAppRequest(double total, double ttfb);
FOUNDATION_EXTERN void WSNoteDropAbsorbed(void);                       // snapshot @"drops" (this launch)
FOUNDATION_EXTERN void WSSetAppInfo(NSString *name, NSString *info);   // snapshot @"appName", @"appInfo"

NS_ASSUME_NONNULL_END
