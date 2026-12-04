//
//  WeakSignalInstagram.m
//  Instagram moves almost everything over Meta's own network stack (Tigon, C++), which never passes through
//  NSURLSession, so it gets its own hooks. They install only when Instagram's classes are present; in any other
//  app this file does nothing.
//
//  Read from Instagram's FBSharedFramework, versions 453.0.0 (IGFormat 2.8.0) and 445.0.0 (IGFormat 2.6.0): class
//  names, selectors and type encodings below come from their Objective-C metadata; a hook whose method is missing
//  or whose arguments differ is skipped (see Hook); the reachability bits from its state-to-string function at 0x7774ac
//  (1 "no_connection", 2 "cell", 4 "wifi").
//
//  - Signal drops: a cell -> no connection -> cell blip makes Tigon treat it as a network switch and close its
//    connections (FBTigonMNSServiceProvider -reachabilityStateChangedTo:from:). A drop that comes back to the same
//    state within kDropGrace is swallowed, so the connections survive it; a longer one is passed on late.
//  - Prefetch: the media prefetch queue gets half its concurrent requests, so what is on screen isn't starved.
//  - Total request timeout: doubled, so slow requests on a weak signal aren't cut off and started again.
//  - Measuring: every request's timings arrive in -[IGNetworkRequestSummary initWith...] (ms).
//
//  All of it follows the state the launch started with (WSLaunchOn), since Tigon is set up once at launch.
//

#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import "WeakSignal.h"

#define LOG(fmt, ...) NSLog(@"[WeakSignal/Instagram] " fmt, ##__VA_ARGS__)

#define CONSUMED __attribute__((ns_consumed))
#define RETAINED __attribute__((ns_returns_retained))

static const unsigned long long kNoConnection = 1, kCell = 2;
static const double kDropGrace = 3;

static NSString *g_timeoutInfo = @"timeout ?", *g_prefetchInfo = @"prefetch ?";

static void PublishOverrides(void);
static void PublishInfo(void) { PublishOverrides(); }

#pragma mark - Signal drops

// Per listener: a cell -> no-connection change being held back.
@interface WSHeldDrop : NSObject {
  @public
    BOOL held;
    unsigned long long from;
    NSUInteger generation;
}
@end
@implementation WSHeldDrop
@end

typedef void (*WSReachIMP)(id, SEL, unsigned long long, unsigned long long);
static const void *kHeldDrop = &kHeldDrop;
static os_unfair_lock g_dropLock = OS_UNFAIR_LOCK_INIT;
static dispatch_queue_t g_dropQueue;

static void Reach(WSReachIMP orig, id self, SEL _cmd, unsigned long long to, unsigned long long from) {
    if (!WSLaunchOn()) {
        orig(self, _cmd, to, from);
        return;
    }
    os_unfair_lock_lock(&g_dropLock);
    WSHeldDrop *h = objc_getAssociatedObject(self, kHeldDrop);
    if (!h) {
        h = [WSHeldDrop new];
        objc_setAssociatedObject(self, kHeldDrop, h, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    BOOL drop = (from & kCell) && to == kNoConnection;
    if (drop && !h->held) {
        h->held = YES;
        h->from = from;
        NSUInteger generation = ++h->generation;
        os_unfair_lock_unlock(&g_dropLock);
        // Still gone after the grace period: pass the drop on, late.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kDropGrace * NSEC_PER_SEC)), g_dropQueue, ^{
            os_unfair_lock_lock(&g_dropLock);
            BOOL still = h->held && h->generation == generation;
            if (still) h->held = NO;
            os_unfair_lock_unlock(&g_dropLock);
            if (still) orig(self, _cmd, to, from);
        });
        return;
    }
    if (h->held) {
        unsigned long long heldFrom = h->from;
        h->held = NO;
        h->generation++;
        os_unfair_lock_unlock(&g_dropLock);
        if (from == kNoConnection && to == heldFrom) {   // back where it was: as far as Tigon knows, nothing happened
            LOG(@"signal drop absorbed");
            WSNoteDropAbsorbed();
            return;
        }
        orig(self, _cmd, kNoConnection, heldFrom);   // somewhere else now: the held drop first, then this change
        orig(self, _cmd, to, from);
        return;
    }
    os_unfair_lock_unlock(&g_dropLock);
    orig(self, _cmd, to, from);
}

static WSReachIMP orig_mnsReach, orig_minimalReach;
static void hook_mnsReach(id self, SEL _cmd, unsigned long long to, unsigned long long from) {
    Reach(orig_mnsReach, self, _cmd, to, from);
}
static void hook_minimalReach(id self, SEL _cmd, unsigned long long to, unsigned long long from) {
    Reach(orig_minimalReach, self, _cmd, to, from);
}

#pragma mark - Prefetch and timeout

// rankingConfig, {?=q{?=[5{?=cc}]}}: 18 bytes padded to 24, so it travels by reference like the original's.
typedef struct {
    long long a;
    struct { char b, c; } ranks[5];
} WSRankingConfig;

static unsigned long long Halve(unsigned long long n) { return n > 1 ? n / 2 : n; }

// The 4-argument init may call the 5-argument one; the limit is halved once, by whichever runs first.
static __thread BOOL g_inPrefetch4;

static unsigned long long PrefetchLimit(unsigned long long concurrent) {
    if (!WSLaunchOn() || g_inPrefetch4) return concurrent;
    g_prefetchInfo = [NSString stringWithFormat:@"prefetch %llu→%llu", concurrent, Halve(concurrent)];
    PublishInfo();
    return Halve(concurrent);
}

typedef id (*WSPrefetch4)(CONSUMED id, SEL, id, unsigned long long, unsigned long long, WSRankingConfig) RETAINED;
static WSPrefetch4 orig_prefetch4;
static RETAINED id hook_prefetch4(CONSUMED id self, SEL _cmd, id next, unsigned long long concurrent,
                                  unsigned long long pending, WSRankingConfig ranking) {
    concurrent = PrefetchLimit(concurrent);
    g_inPrefetch4 = YES;
    id layer = orig_prefetch4(self, _cmd, next, concurrent, pending, ranking);
    g_inPrefetch4 = NO;
    return layer;
}

typedef id (*WSPrefetch5)(CONSUMED id, SEL, id, unsigned long long, unsigned long long, WSRankingConfig, id) RETAINED;
static WSPrefetch5 orig_prefetch5;
static RETAINED id hook_prefetch5(CONSUMED id self, SEL _cmd, id next, unsigned long long concurrent,
                                  unsigned long long pending, WSRankingConfig ranking, id testing) {
    return orig_prefetch5(self, _cmd, next, PrefetchLimit(concurrent), pending, ranking, testing);
}

static unsigned int LongerTimeout(unsigned int timeout) {
    unsigned int longer = timeout && timeout < UINT_MAX / 2 ? timeout * 2 : timeout;   // 0 may mean "none"
    if (!WSLaunchOn()) longer = timeout;
    g_timeoutInfo = [NSString stringWithFormat:@"timeout %u→%u", timeout, longer];
    PublishInfo();
    return longer;
}

// Instagram 453: initWithSandboxProvider:totalReqTimeout:preconnectList:client:
typedef id (*WSLayerInit)(CONSUMED id, SEL, id, unsigned int, id, unsigned long long) RETAINED;
static WSLayerInit orig_layer;
static RETAINED id hook_layer(CONSUMED id self, SEL _cmd, id sandbox, unsigned int timeout, id preconnect,
                              unsigned long long client) {
    return orig_layer(self, _cmd, sandbox, LongerTimeout(timeout), preconnect, client);
}

// Instagram 445: initWithLogger:andSandboxProvider:totalReqTimeout:preconnectList:client:
typedef id (*WSLayerInitLogger)(CONSUMED id, SEL, id, id, unsigned int, id, unsigned long long) RETAINED;
static WSLayerInitLogger orig_layerLogger;
static RETAINED id hook_layerLogger(CONSUMED id self, SEL _cmd, id logger, id sandbox, unsigned int timeout,
                                    id preconnect, unsigned long long client) {
    return orig_layerLogger(self, _cmd, logger, sandbox, LongerTimeout(timeout), preconnect, client);
}

#pragma mark - Measuring

typedef unsigned long long Q;
typedef id (*WSSummaryInit)(CONSUMED id, SEL, Q, Q, Q, Q, Q, Q, Q, Q, Q, Q) RETAINED;
static WSSummaryInit orig_summary;
static RETAINED id hook_summary(CONSUMED id self, SEL _cmd, Q downExpected, Q downloaded, Q responseSize,
                                Q upExpected, Q uploaded, Q sendTimeMs, Q firstByteMs, Q bodyStartMs, Q lastByteMs,
                                Q totalMs) {
    if (totalMs > 0) WSRecordAppRequest(totalMs / 1000.0, firstByteMs > 0 ? firstByteMs / 1000.0 : -1);
    return orig_summary(self, _cmd, downExpected, downloaded, responseSize, upExpected, uploaded, sendTimeMs,
                        firstByteMs, bodyStartMs, lastByteMs, totalMs);
}

#pragma mark - Config overrides

// Instagram reads its settings through MobileConfig getters keyed by a 64-bit specifier;
// -[FBMobileConfigStartupConfigs convertSpecifierToParamName:] turns one back into "config.param". These are Meta's
// own knobs for bad networks (names read from the binary). Where the default isn't known, the override is relative
// to Instagram's value: at least / at most. Booleans and strings are set.
typedef enum { WSSet, WSAtLeast, WSAtMost } WSMode;
typedef struct {
    const char *name;
    char type;   // 'b' bool, 'n' number (int64 or double getter), 's' string
    WSMode mode;
    double value;
    const char *string;
} WSOverride;

static const WSOverride kOverrides[] = {
    // Tigon transport: keep connections through a network switch and reconnect at once; pace packets instead of
    // bursting into the cell's buffer; Copa (delay-based) instead of Cubic, which cuts its rate on every random
    // loss; don't cut slow transfers or idle connections short.
    {"ig_ios_tigon_config.disable_close_connections_on_network_switch", 'b', WSSet, 1, NULL},
    {"ig_ios_tigon_config.enable_preconnect_on_network_switch", 'b', WSSet, 1, NULL},
    {"ig_ios_tigon_config.mvfst_enable_pacing", 'b', WSSet, 1, NULL},
    {"ig_ios_tigon_config.quic_congestion_control_algorithm", 's', WSSet, 0, "copa"},
    {"ig_ios_tigon_config.transaction_receive_timeout_ms", 'n', WSAtLeast, 60000, NULL},
    {"ig_ios_tigon_config.transaction_receive_timeout_ms_corrected", 'n', WSAtLeast, 60000, NULL},
    {"ig_ios_tigon_config.quic_idle_timeout_ms", 'n', WSAtLeast, 60000, NULL},
    // Retries wait for the network to come back instead of burning attempts while it is gone.
    {"ig_ios_tigon_retry_v2.enable_connectivity_delay", 'b', WSSet, 1, NULL},
    // On a poor network, what is on screen first: off-screen requests capped, grid prefetch skipped, images that
    // scrolled away cancelled, payload limits that follow the measured bandwidth.
    {"ig_ios_network_queue_size_launcher.enable_dynamic_queue_size", 'b', WSSet, 1, NULL},
    {"ig_ios_network_queue_size_launcher.off_screen_request_count_for_poor", 'n', WSAtMost, 1, NULL},
    {"ig_ios_network_queue_size_launcher.off_screen_request_count_for_moderate", 'n', WSAtMost, 2, NULL},
    // The same idea under the names Instagram 445 has (453 has the queue-size ones above): requests for things
    // that scrolled away are dropped while still waiting, and fewer off-screen requests run at once.
    {"ig_ios_http_prioritizations_launcher.cancel_offscreen_pending_requests", 'b', WSSet, 1, NULL},
    {"ig_ios_http_prioritizations_launcher.max_offscreen_capacity_v2", 'n', WSAtMost, 2, NULL},
    {"ig_ios_new_network_dispatcher.max_concurrent_images_offscreen", 'n', WSAtMost, 2, NULL},
    {"ig_ios_nav_latency_2026.skip_grid_prefetch_on_slow_network", 'b', WSSet, 1, NULL},
    {"ig_ios_http_prioritizations_launcher.cancel_image_request_disappeared", 'b', WSSet, 1, NULL},
    {"ig_ios_new_network_dispatcher.dynamic_bandwidth_payload_enabled", 'b', WSSet, 1, NULL},
    // Video: on a bad network the bandwidth estimate is scaled down harder, so playback picks a bitrate that
    // starts quickly and doesn't stall.
    {"ig_ios_traffic_tasos_bwe_manager.bad_network_quality_high_conf_scale_factor", 'n', WSAtMost, 0.6, NULL},
    {"ig_ios_traffic_tasos_bwe_manager.bad_network_quality_medium_conf_scale_factor", 'n', WSAtMost, 0.6, NULL},
    {"ig_ios_traffic_tasos_bwe_manager.bad_network_quality_low_conf_scale_factor", 'n', WSAtMost, 0.6, NULL},
    // Bigger media caches: more of what was seen once comes back without the network.
    {"ig_ios_media_disk_cache_startup.image_max_mb", 'n', WSAtLeast, 500, NULL},
    {"ig_ios_media_disk_cache_startup.video_prefetch_max_mb", 'n', WSAtLeast, 500, NULL},
};
enum { kOverrideCount = sizeof kOverrides / sizeof kOverrides[0] };

static NSString *g_seen[kOverrideCount];   // "Instagram's value→ours", the first time Instagram read each one
static NSInteger g_namesResolved;
static os_unfair_lock g_mcLock = OS_UNFAIR_LOCK_INIT;

static void PublishOverrides(void) {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    os_unfair_lock_lock(&g_mcLock);
    NSInteger resolved = g_namesResolved;
    for (int i = 0; i < kOverrideCount; i++) {
        if (!g_seen[i]) continue;
        NSString *full = @(kOverrides[i].name);
        [lines addObject:[NSString stringWithFormat:@"· %@ %@", [full componentsSeparatedByString:@"."].lastObject,
                                                    g_seen[i]]];
    }
    os_unfair_lock_unlock(&g_mcLock);
    [lines insertObject:[NSString stringWithFormat:@"%@ · %@ · config: %lu of %d read, %ld names known",
                                                   g_timeoutInfo, g_prefetchInfo, (unsigned long)lines.count,
                                                   (int)kOverrideCount, (long)resolved]
                atIndex:0];
    WSSetAppInfo(@"Instagram (Tigon)", [lines componentsJoinedByString:@"\n"]);
}

// Specifier -> index in kOverrides (or -1), cached: the getters run constantly.
enum { kSlots = 8192 };
static unsigned long long g_slotKey[kSlots];
static int16_t g_slotValue[kSlots];
static NSUInteger g_slotsUsed;
static __thread BOOL g_resolving;

static int IndexForName(NSString *name) {
    if (!name.length) return -1;
    const char *c = name.UTF8String;
    for (int i = 0; i < kOverrideCount; i++)
        if (strcmp(c, kOverrides[i].name) == 0) return i;
    return -1;
}

static int IndexForSpecifier(unsigned long long spec) {
    if (!spec || g_resolving) return -1;
    NSUInteger slot = (NSUInteger)((spec * 0x9E3779B97F4A7C15ull) >> 51) & (kSlots - 1);
    os_unfair_lock_lock(&g_mcLock);
    for (NSUInteger probe = 0; probe < kSlots; probe++) {
        NSUInteger s = (slot + probe) & (kSlots - 1);
        if (g_slotKey[s] == spec) {
            int v = g_slotValue[s];
            os_unfair_lock_unlock(&g_mcLock);
            return v;
        }
        if (!g_slotKey[s]) break;
    }
    os_unfair_lock_unlock(&g_mcLock);

    // Not cached: ask Instagram for the name (its getters may run inside; g_resolving stops the recursion).
    g_resolving = YES;
    NSString *name = nil;
    @try {
        Class cls = NSClassFromString(@"FBMobileConfigStartupConfigs");
        id startup = [cls respondsToSelector:@selector(getInstance)]
            ? ((id (*)(id, SEL))objc_msgSend)(cls, @selector(getInstance)) : nil;
        if ([startup respondsToSelector:@selector(convertSpecifierToParamName:)])
            name = ((id (*)(id, SEL, unsigned long long))objc_msgSend)(startup,
                                                                       @selector(convertSpecifierToParamName:), spec);
    } @catch (__unused NSException *e) {
    }
    g_resolving = NO;
    BOOL known = [name isKindOfClass:NSString.class] && name.length;
    int index = known ? IndexForName(name) : -1;

    os_unfair_lock_lock(&g_mcLock);
    if (known) g_namesResolved++;
    if (g_slotsUsed < kSlots * 3 / 4) {   // shortcut: past 75 % full, new specifiers are resolved every time
        for (NSUInteger probe = 0; probe < kSlots; probe++) {
            NSUInteger s = (slot + probe) & (kSlots - 1);
            if (g_slotKey[s] == spec) break;
            if (!g_slotKey[s]) {
                g_slotKey[s] = spec;
                g_slotValue[s] = (int16_t)index;
                g_slotsUsed++;
                break;
            }
        }
    }
    os_unfair_lock_unlock(&g_mcLock);
    return index;
}

static void NoteSeen(int i, NSString *app, NSString *ours) {
    os_unfair_lock_lock(&g_mcLock);
    BOOL first = !g_seen[i];
    if (first) g_seen[i] = [NSString stringWithFormat:@"%@→%@", app, ours];
    os_unfair_lock_unlock(&g_mcLock);
    if (first) {
        LOG(@"config %s: %@ -> %@", kOverrides[i].name, app, ours);
        PublishOverrides();
    }
}

static double Adjusted(const WSOverride *o, double app) {
    switch (o->mode) {
        case WSAtLeast: return MAX(app, o->value);
        case WSAtMost: return MIN(app, o->value);
        default: return o->value;
    }
}

static BOOL AdjustBoolAt(int i, BOOL app) {
    if (i < 0 || kOverrides[i].type != 'b') return app;
    BOOL ours = kOverrides[i].value != 0;
    NoteSeen(i, app ? @"true" : @"false", ours ? @"true" : @"false");
    return ours;
}
static long long AdjustIntAt(int i, long long app) {
    if (i < 0 || kOverrides[i].type != 'n') return app;
    long long ours = (long long)Adjusted(&kOverrides[i], (double)app);
    NoteSeen(i, @(app).stringValue, @(ours).stringValue);
    return ours;
}
static double AdjustDoubleAt(int i, double app) {
    if (i < 0 || kOverrides[i].type != 'n') return app;
    double ours = Adjusted(&kOverrides[i], app);
    NoteSeen(i, @(app).stringValue, @(ours).stringValue);
    return ours;
}
static id AdjustStringAt(int i, id app) {
    if (i < 0 || kOverrides[i].type != 's') return app;
    NSString *ours = @(kOverrides[i].string);
    NoteSeen(i, [app isKindOfClass:NSString.class] ? app : @"(none)", ours);
    return ours;
}

static int Index(unsigned long long spec) { return WSLaunchOn() ? IndexForSpecifier(spec) : -1; }
static int IndexNamed(NSString *name) {
    return WSLaunchOn() && [name isKindOfClass:NSString.class] ? IndexForName(name) : -1;
}
static BOOL AdjustBool(unsigned long long spec, BOOL v) { return AdjustBoolAt(Index(spec), v); }
static long long AdjustInt(unsigned long long spec, long long v) { return AdjustIntAt(Index(spec), v); }
static double AdjustDouble(unsigned long long spec, double v) { return AdjustDoubleAt(Index(spec), v); }
static id AdjustString(unsigned long long spec, id v) { return AdjustStringAt(Index(spec), v); }
static BOOL AdjustBoolNamed(NSString *n, BOOL v) { return AdjustBoolAt(IndexNamed(n), v); }
static long long AdjustIntNamed(NSString *n, long long v) { return AdjustIntAt(IndexNamed(n), v); }
static double AdjustDoubleNamed(NSString *n, double v) { return AdjustDoubleAt(IndexNamed(n), v); }
static id AdjustStringNamed(NSString *n, id v) { return AdjustStringAt(IndexNamed(n), v); }

// One hook per getter: call Instagram's, then adjust. `key` is the first argument after _cmd (specifier or name).
#define MC_HOOK(tag, Ret, Adjust, params, args) \
    static Ret (*orig_##tag) params; \
    static Ret hook_##tag params { return Adjust(key, orig_##tag args); }

typedef unsigned long long Spec;
// FBMobileConfigStartupConfigs: getX:withDefault:, getX:withOptions:withDefault: (options: a C pointer)
MC_HOOK(sB, BOOL, AdjustBool, (id self, SEL _cmd, Spec key, BOOL d), (self, _cmd, key, d))
MC_HOOK(sBO, BOOL, AdjustBool, (id self, SEL _cmd, Spec key, void *o, BOOL d), (self, _cmd, key, o, d))
MC_HOOK(sI, long long, AdjustInt, (id self, SEL _cmd, Spec key, long long d), (self, _cmd, key, d))
MC_HOOK(sIO, long long, AdjustInt, (id self, SEL _cmd, Spec key, void *o, long long d), (self, _cmd, key, o, d))
MC_HOOK(sD, double, AdjustDouble, (id self, SEL _cmd, Spec key, double d), (self, _cmd, key, d))
MC_HOOK(sDO, double, AdjustDouble, (id self, SEL _cmd, Spec key, void *o, double d), (self, _cmd, key, o, d))
MC_HOOK(sS, id, AdjustString, (id self, SEL _cmd, Spec key, id d), (self, _cmd, key, d))
MC_HOOK(sSO, id, AdjustString, (id self, SEL _cmd, Spec key, void *o, id d), (self, _cmd, key, o, d))
// ... and the by-name getX_XStackIncompatibleButUsedAcrossFBAndIG:withDefault:
MC_HOOK(nB, BOOL, AdjustBoolNamed, (id self, SEL _cmd, NSString *key, BOOL d), (self, _cmd, key, d))
MC_HOOK(nI, long long, AdjustIntNamed, (id self, SEL _cmd, NSString *key, long long d), (self, _cmd, key, d))
MC_HOOK(nD, double, AdjustDoubleNamed, (id self, SEL _cmd, NSString *key, double d), (self, _cmd, key, d))
MC_HOOK(nS, id, AdjustStringNamed, (id self, SEL _cmd, NSString *key, id d), (self, _cmd, key, d))
// IGMobileConfigContextManager: getX:, getX:withDefault:, getX:withOptions:, getX:withOptions:withDefault:
// (options: an object, passed through untouched)
MC_HOOK(cB, BOOL, AdjustBool, (id self, SEL _cmd, Spec key), (self, _cmd, key))
MC_HOOK(cBD, BOOL, AdjustBool, (id self, SEL _cmd, Spec key, BOOL d), (self, _cmd, key, d))
MC_HOOK(cBO, BOOL, AdjustBool, (id self, SEL _cmd, Spec key, void *o), (self, _cmd, key, o))
MC_HOOK(cBOD, BOOL, AdjustBool, (id self, SEL _cmd, Spec key, void *o, BOOL d), (self, _cmd, key, o, d))
MC_HOOK(cI, long long, AdjustInt, (id self, SEL _cmd, Spec key), (self, _cmd, key))
MC_HOOK(cID, long long, AdjustInt, (id self, SEL _cmd, Spec key, long long d), (self, _cmd, key, d))
MC_HOOK(cIO, long long, AdjustInt, (id self, SEL _cmd, Spec key, void *o), (self, _cmd, key, o))
MC_HOOK(cIOD, long long, AdjustInt, (id self, SEL _cmd, Spec key, void *o, long long d), (self, _cmd, key, o, d))
MC_HOOK(cD, double, AdjustDouble, (id self, SEL _cmd, Spec key), (self, _cmd, key))
MC_HOOK(cDD, double, AdjustDouble, (id self, SEL _cmd, Spec key, double d), (self, _cmd, key, d))
MC_HOOK(cDO, double, AdjustDouble, (id self, SEL _cmd, Spec key, void *o), (self, _cmd, key, o))
MC_HOOK(cDOD, double, AdjustDouble, (id self, SEL _cmd, Spec key, void *o, double d), (self, _cmd, key, o, d))
MC_HOOK(cS, id, AdjustString, (id self, SEL _cmd, Spec key), (self, _cmd, key))
MC_HOOK(cSD, id, AdjustString, (id self, SEL _cmd, Spec key, id d), (self, _cmd, key, d))
MC_HOOK(cSO, id, AdjustString, (id self, SEL _cmd, Spec key, void *o), (self, _cmd, key, o))
MC_HOOK(cSOD, id, AdjustString, (id self, SEL _cmd, Spec key, void *o, id d), (self, _cmd, key, o, d))

#pragma mark - Install

// A method's argument types reduced to what matters for the call: offsets dropped, every pointer or object "P",
// MobileConfig's one-field specifier structs "Q". (arm64 only: BOOL is 'B' there, 'c' on x86_64.)
static NSString *Shape(const char *types) {
    NSMutableString *s = [NSMutableString stringWithUTF8String:types ?: ""];
    [s replaceOccurrencesOfString:@"[0-9]" withString:@"" options:NSRegularExpressionSearch range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"\\{mc_[a-z_]+=Q\\}" withString:@"Q" options:NSRegularExpressionSearch
                            range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"@\\?|\\^\\{\\?\\}|\\^v|@" withString:@"P" options:NSRegularExpressionSearch
                            range:NSMakeRange(0, s.length)];
    return s;
}

// The shapes these hooks were written for, from Instagram 453.0.0. A method whose arguments changed in another
// version is skipped instead of being called with the wrong ones.
static NSString *ExpectedShape(NSString *selector) {
    static NSDictionary<NSString *, NSString *> *shapes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *ranking = @"{?=q{?=[{?=cc}]}}";
        shapes = @{
            @"reachabilityStateChangedTo:from:": @"vP:QQ",
            @"initWithNextLayer:maximumConcurrentRequests:maximumPendingRequests:rankingConfig:":
                [NSString stringWithFormat:@"PP:PQQ%@", ranking],
            @"initWithNextLayer:maximumConcurrentRequests:maximumPendingRequests:rankingConfig:uiRankingEnabledForTesting:":
                [NSString stringWithFormat:@"PP:PQQ%@P", ranking],
            @"initWithSandboxProvider:totalReqTimeout:preconnectList:client:": @"PP:PIPQ",
            @"initWithLogger:andSandboxProvider:totalReqTimeout:preconnectList:client:": @"PP:PPIPQ",
            @"initWithBytesDownExpected:downloaded:responseSize:bytesUpExpected:uploaded:requestSendTimeMs:"
            @"timeToFirstByteMs:timeToResponseBodyStartMs:timeToLastByteMs:totalRequestTimeMs:": @"PP:QQQQQQQQQQ",
            @"getBool:withDefault:": @"BP:QB", @"getBool:withOptions:withDefault:": @"BP:QPB",
            @"getInt64:withDefault:": @"qP:Qq", @"getInt64:withOptions:withDefault:": @"qP:QPq",
            @"getDouble:withDefault:": @"dP:Qd", @"getDouble:withOptions:withDefault:": @"dP:QPd",
            @"getString:withDefault:": @"PP:QP", @"getString:withOptions:withDefault:": @"PP:QPP",
            @"getBool_XStackIncompatibleButUsedAcrossFBAndIG:withDefault:": @"BP:PB",
            @"getInt64_XStackIncompatibleButUsedAcrossFBAndIG:withDefault:": @"qP:Pq",
            @"getDouble_XStackIncompatibleButUsedAcrossFBAndIG:withDefault:": @"dP:Pd",
            @"getString_XStackIncompatibleButUsedAcrossFBAndIG:withDefault:": @"PP:PP",
            @"getBool:": @"BP:Q", @"getBool:withOptions:": @"BP:QP",
            @"getInt64:": @"qP:Q", @"getInt64:withOptions:": @"qP:QP",
            @"getDouble:": @"dP:Q", @"getDouble:withOptions:": @"dP:QP",
            @"getString:": @"PP:Q", @"getString:withOptions:": @"PP:QP",
        };
    });
    return shapes[selector];
}

static void Hook(Class cls, NSString *selector, IMP imp, IMP *orig) {
    SEL sel = NSSelectorFromString(selector);
    Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
    if (!m) {
        LOG(@"not found: %@ %@", cls ? NSStringFromClass(cls) : @"(no class)", selector);
        return;
    }
    NSString *shape = Shape(method_getTypeEncoding(m)), *expected = ExpectedShape(selector);
    if (expected && ![shape isEqualToString:expected]) {
        LOG(@"skipped %@ %@: arguments %@, written for %@", NSStringFromClass(cls), selector, shape, expected);
        return;
    }
    IMP inherited = method_getImplementation(m);
    IMP replaced = class_replaceMethod(cls, sel, imp, method_getTypeEncoding(m));
    *orig = replaced ?: inherited;
    LOG(@"hooked %@ %@", NSStringFromClass(cls), selector);
}

__attribute__((constructor)) static void WeakSignalInstagramInit(void) {
    @autoreleasepool {
        if (!NSClassFromString(@"IGTigonNetworkLayer")) return;   // not Instagram
        WSStart();
        g_dropQueue = dispatch_queue_create("weaksignal.instagram", DISPATCH_QUEUE_SERIAL);
        PublishInfo();
        Hook(NSClassFromString(@"FBTigonMNSServiceProvider"), @"reachabilityStateChangedTo:from:",
             (IMP)hook_mnsReach, (IMP *)&orig_mnsReach);
        Hook(NSClassFromString(@"MinimalTigonHttpClientReachabilityListener"), @"reachabilityStateChangedTo:from:",
             (IMP)hook_minimalReach, (IMP *)&orig_minimalReach);
        Class prefetch = NSClassFromString(@"IGFNFMediaPrefetchTigonQueueLayer");
        Hook(prefetch, @"initWithNextLayer:maximumConcurrentRequests:maximumPendingRequests:rankingConfig:",
             (IMP)hook_prefetch4, (IMP *)&orig_prefetch4);
        Hook(prefetch,
             @"initWithNextLayer:maximumConcurrentRequests:maximumPendingRequests:rankingConfig:uiRankingEnabledForTesting:",
             (IMP)hook_prefetch5, (IMP *)&orig_prefetch5);
        Hook(NSClassFromString(@"IGTigonNetworkLayer"), @"initWithSandboxProvider:totalReqTimeout:preconnectList:client:",
             (IMP)hook_layer, (IMP *)&orig_layer);
        Hook(NSClassFromString(@"IGTigonNetworkLayer"),
             @"initWithLogger:andSandboxProvider:totalReqTimeout:preconnectList:client:",
             (IMP)hook_layerLogger, (IMP *)&orig_layerLogger);
        Hook(NSClassFromString(@"IGNetworkRequestSummary"),
             @"initWithBytesDownExpected:downloaded:responseSize:bytesUpExpected:uploaded:requestSendTimeMs:"
             @"timeToFirstByteMs:timeToResponseBodyStartMs:timeToLastByteMs:totalRequestTimeMs:",
             (IMP)hook_summary, (IMP *)&orig_summary);
        Class startup = NSClassFromString(@"FBMobileConfigStartupConfigs");
#define H(cls, sel, tag) Hook(cls, sel, (IMP)hook_##tag, (IMP *)&orig_##tag)
        H(startup, @"getBool:withDefault:", sB);
        H(startup, @"getBool:withOptions:withDefault:", sBO);
        H(startup, @"getInt64:withDefault:", sI);
        H(startup, @"getInt64:withOptions:withDefault:", sIO);
        H(startup, @"getDouble:withDefault:", sD);
        H(startup, @"getDouble:withOptions:withDefault:", sDO);
        H(startup, @"getString:withDefault:", sS);
        H(startup, @"getString:withOptions:withDefault:", sSO);
        H(startup, @"getBool_XStackIncompatibleButUsedAcrossFBAndIG:withDefault:", nB);
        H(startup, @"getInt64_XStackIncompatibleButUsedAcrossFBAndIG:withDefault:", nI);
        H(startup, @"getDouble_XStackIncompatibleButUsedAcrossFBAndIG:withDefault:", nD);
        H(startup, @"getString_XStackIncompatibleButUsedAcrossFBAndIG:withDefault:", nS);
        Class context = NSClassFromString(@"IGMobileConfigContextManager");
        H(context, @"getBool:", cB);
        H(context, @"getBool:withDefault:", cBD);
        H(context, @"getBool:withOptions:", cBO);
        H(context, @"getBool:withOptions:withDefault:", cBOD);
        H(context, @"getInt64:", cI);
        H(context, @"getInt64:withDefault:", cID);
        H(context, @"getInt64:withOptions:", cIO);
        H(context, @"getInt64:withOptions:withDefault:", cIOD);
        H(context, @"getDouble:", cD);
        H(context, @"getDouble:withDefault:", cDD);
        H(context, @"getDouble:withOptions:", cDO);
        H(context, @"getDouble:withOptions:withDefault:", cDOD);
        H(context, @"getString:", cS);
        H(context, @"getString:withDefault:", cSD);
        H(context, @"getString:withOptions:", cSO);
        H(context, @"getString:withOptions:withDefault:", cSOD);
#undef H
    }
}
