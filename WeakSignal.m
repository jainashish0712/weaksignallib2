//
//  WeakSignal.m
//  Makes apps that use NSURLSession cope better with a weak mobile signal, and measures by how much.
//
//  - Fewer round trips: connections are kept through a trip to the background, and requests try HTTP/3 (QUIC) on
//    the first connection instead of only after a reply advertises it.
//  - Don't fail and start again: idle timeouts of at least 60 s, wait for the network instead of failing, and at
//    most 2 HTTP/1.1 connections per host so the request you wait for isn't starved.
//  - Reuse more: a bigger shared cache, and a failed GET answered from the cache when it has a copy.
//    Compression needs no code: NSURLSession already asks for gzip/br and decodes the reply.
//
//  Every request is filed under "with" or "without" (the dylib switched on or off) for the HUD's comparison.
//  Only apps that go through NSURLSession are affected; apps with their own network code are not.
//

#import <Foundation/Foundation.h>
#import <Network/Network.h>
#import <objc/runtime.h>
#import "WeakSignal.h"

#define LOG(fmt, ...) NSLog(@"[WeakSignal] " fmt, ##__VA_ARGS__)

static const NSTimeInterval kRequestTimeout = 60;
static const NSInteger kConnectionsPerHost = 2;
static const NSUInteger kCacheMemory = 50u << 20, kCacheDisk = 500u << 20;
static const NSUInteger kKeptTimings = 200;

static NSString *const kOn = @"weaksignal.on";
static NSString *const kLastLaunchOn = @"weaksignal.lastLaunchOn";
static NSString *const kAB = @"weaksignal.abEveryLaunch";
static NSString *const kCellularOnly = @"weaksignal.cellularOnly";
static NSString *const kStats = @"weaksignal.stats";

enum { WSNone = 0, WSWithout = 1, WSWith = 2 };   // a request's column
enum { WSUntouched = 0, WSTuned = 1, WSOff = 2, WSBackground = 3 };   // a session's state

static BOOL g_on, g_launchOn, g_cellular;
static dispatch_queue_t g_q;              // owns everything below
static NSMutableDictionary *g_stats;
static NSInteger g_sessions, g_drops;
static NSString *g_appName, *g_appInfo;
static NSArray<NSString *> *ColumnNames(void) { return @[@"with", @"without", @"app-with", @"app-without"]; }
static BOOL g_saveQueued;
static nw_path_monitor_t g_monitor;
static const void *kSessionState = &kSessionState, *kTaskColumn = &kTaskColumn;

#pragma mark - Settings

static BOOL BoolSetting(NSString *key, BOOL fallback) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    return [d objectForKey:key] ? [d boolForKey:key] : fallback;
}

static void RaiseCache(void) {
    NSURLCache *c = NSURLCache.sharedURLCache;
    if (c.memoryCapacity < kCacheMemory) c.memoryCapacity = kCacheMemory;
    if (c.diskCapacity < kCacheDisk) c.diskCapacity = kCacheDisk;
}

BOOL WSIsOn(void) { return g_on; }
BOOL WSABEveryLaunch(void) { return BoolSetting(kAB, YES); }
void WSSetABEveryLaunch(BOOL ab) { [NSUserDefaults.standardUserDefaults setBool:ab forKey:kAB]; }
BOOL WSCellularOnly(void) { return BoolSetting(kCellularOnly, YES); }
void WSSetCellularOnly(BOOL only) { [NSUserDefaults.standardUserDefaults setBool:only forKey:kCellularOnly]; }
BOOL WSOnCellular(void) { return g_cellular; }

void WSSetOn(BOOL on) {
    g_on = on;
    if (on) RaiseCache();
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setBool:on forKey:kOn];
    [d setBool:on forKey:kLastLaunchOn];
    [d setBool:NO forKey:kAB];
}

static BOOL Counted(void) { return !WSCellularOnly() || g_cellular; }

#pragma mark - Stats (on g_q)

static NSMutableDictionary *NewColumn(id saved) {
    NSDictionary *s = [saved isKindOfClass:NSDictionary.class] ? saved : nil;
    NSMutableDictionary *c = [NSMutableDictionary dictionary];
    for (NSString *k in @[@"count", @"failed", @"rescued", @"fresh"])
        c[k] = [s[k] isKindOfClass:NSNumber.class] ? s[k] : @0;
    for (NSString *k in @[@"total", @"ttfb"])
        c[k] = [s[k] isKindOfClass:NSArray.class] ? [s[k] mutableCopy] : [NSMutableArray array];
    return c;
}

static void LoadStats(NSDictionary *saved) {
    g_stats = [NSMutableDictionary dictionary];
    for (NSString *name in ColumnNames()) g_stats[name] = NewColumn(saved[name]);
}

static NSMutableDictionary *Column(int column) { return g_stats[column == WSWith ? @"with" : @"without"]; }
static void Bump(NSMutableDictionary *c, NSString *key) { c[key] = @([c[key] integerValue] + 1); }

static void Keep(NSMutableArray *a, double v) {
    [a addObject:@(v)];
    if (a.count > kKeptTimings) [a removeObjectAtIndex:0];
}

static void SaveSoon(void) {
    if (g_saveQueued) return;
    g_saveQueued = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), g_q, ^{
        g_saveQueued = NO;
        [NSUserDefaults.standardUserDefaults setObject:g_stats forKey:kStats];
    });
}

static double Median(NSArray<NSNumber *> *a) {
    if (!a.count) return -1;
    NSArray<NSNumber *> *s = [a sortedArrayUsingSelector:@selector(compare:)];
    return s[s.count / 2].doubleValue;
}

NSDictionary *WSSnapshot(void) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    dispatch_sync(g_q, ^{
        for (NSString *k in ColumnNames()) {
            NSDictionary *c = g_stats[k];
            out[k] = @{@"count": c[@"count"], @"failed": c[@"failed"], @"rescued": c[@"rescued"],
                       @"fresh": c[@"fresh"], @"total": @(Median(c[@"total"])), @"ttfb": @(Median(c[@"ttfb"]))};
        }
        out[@"sessions"] = @(g_sessions);
        out[@"drops"] = @(g_drops);
        if (g_appName) out[@"appName"] = g_appName;
        if (g_appInfo) out[@"appInfo"] = g_appInfo;
    });
    return out;
}

BOOL WSLaunchOn(void) { return g_launchOn; }

void WSRecordAppRequest(double total, double ttfb) {
    if (!Counted()) return;
    NSString *name = g_launchOn ? @"app-with" : @"app-without";
    dispatch_async(g_q, ^{
        NSMutableDictionary *c = g_stats[name];
        Bump(c, @"count");
        if (total >= 0) Keep(c[@"total"], total);
        if (ttfb >= 0) Keep(c[@"ttfb"], ttfb);
        SaveSoon();
    });
}

void WSNoteDropAbsorbed(void) { dispatch_async(g_q, ^{ g_drops++; }); }

void WSSetAppInfo(NSString *name, NSString *info) {
    NSString *n = [name copy], *i = [info copy];
    dispatch_async(g_q, ^{
        g_appName = n;
        g_appInfo = i;
    });
}

void WSResetStats(void) {
    dispatch_sync(g_q, ^{
        LoadStats(nil);
        [NSUserDefaults.standardUserDefaults setObject:g_stats forKey:kStats];
    });
}

// A request's timings, from its metrics (see WSTaskSpy). Cancelled requests are left out; a request with no reply
// is a failure, and only successes give timings, so slow successes and quick failures don't mix.
static void Record(NSURLSessionTask *task, NSURLSessionTaskMetrics *metrics) {
    int column = [objc_getAssociatedObject(task, kTaskColumn) intValue];
    if (column == WSNone || !Counted()) return;
    NSError *e = task.error;
    if ([e.domain isEqualToString:NSURLErrorDomain] && e.code == NSURLErrorCancelled) return;
    NSURLSessionTaskTransactionMetrics *last = metrics.transactionMetrics.lastObject;
    BOOL ok = last.response != nil;
    BOOL fresh = last.resourceFetchType == NSURLSessionTaskMetricsResourceFetchTypeNetworkLoad && !last.reusedConnection;
    double total = metrics.taskInterval.duration;
    NSDate *start = metrics.transactionMetrics.firstObject.fetchStartDate, *first = last.responseStartDate;
    double ttfb = start && first ? [first timeIntervalSinceDate:start] : -1;
    dispatch_async(g_q, ^{
        NSMutableDictionary *c = Column(column);
        Bump(c, @"count");
        if (!ok) Bump(c, @"failed");
        if (fresh) Bump(c, @"fresh");
        if (ok) {
            Keep(c[@"total"], total);
            if (ttfb >= 0) Keep(c[@"ttfb"], ttfb);
        }
        SaveSoon();
    });
}

#pragma mark - Per-task delegate (metrics)

// Set as a task's own delegate (iOS 15+) when the app hasn't set one. It only implements the metrics callback, so
// every other callback still goes to the app's session delegate; the metrics are passed on to it too.
@interface WSTaskSpy : NSObject <NSURLSessionTaskDelegate>
@end

@implementation WSTaskSpy
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    didFinishCollectingMetrics:(NSURLSessionTaskMetrics *)metrics {
    Record(task, metrics);
    id<NSURLSessionTaskDelegate> app = (id<NSURLSessionTaskDelegate>)session.delegate;
    if ((id)app != self && [app respondsToSelector:_cmd])
        [app URLSession:session task:task didFinishCollectingMetrics:metrics];
}
@end

static WSTaskSpy *Spy(void) {
    static WSTaskSpy *spy;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ spy = [WSTaskSpy new]; });
    return spy;
}

#pragma mark - Tuning

static int SessionState(NSURLSession *s) { return [objc_getAssociatedObject(s, kSessionState) intValue]; }

// A copy of the app's configuration with the weak-signal values; the app's own object is left as it was.
static NSURLSessionConfiguration *Tune(NSURLSessionConfiguration *c, int *state) {
    *state = WSUntouched;
    if (!c) return c;
    if (c.identifier) { *state = WSBackground; return c; }   // runs in another process; left alone
    if (!g_on) { *state = WSOff; return c; }
    NSURLSessionConfiguration *t = [c copy];
    t.shouldUseExtendedBackgroundIdleMode = YES;
    t.timeoutIntervalForRequest = MAX(t.timeoutIntervalForRequest, kRequestTimeout);
    t.waitsForConnectivity = YES;
    t.HTTPMaximumConnectionsPerHost = MIN(t.HTTPMaximumConnectionsPerHost, kConnectionsPerHost);
    *state = WSTuned;
    return t;
}

static void MarkSession(NSURLSession *s, int state) {
    if (!s || state == WSUntouched) return;
    BOOL counted = SessionState(s) == WSTuned;   // sessionWithConfiguration: may pass through the other hook too
    objc_setAssociatedObject(s, kSessionState, @(state), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (state == WSTuned && !counted) dispatch_async(g_q, ^{ g_sessions++; });
}

static BOOL TaskTuned(NSURLSession *s) { return g_on && SessionState(s) != WSBackground; }

// With only when both the session and the request were tuned, without only when neither was. A session made
// before the switch was flipped gives mixed requests, which aren't counted. Sessions made out of sight
// (sharedSession) only have request-level tuning, so their requests go by that.
static int ColumnFor(NSURLSession *s, BOOL tuned) {
    switch (SessionState(s)) {
        case WSUntouched: return tuned ? WSWith : WSWithout;
        case WSTuned: return tuned ? WSWith : WSNone;
        case WSOff: return tuned ? WSNone : WSWithout;
        default: return WSNone;
    }
}

static NSURLRequest *Prepare(NSURLSession *s, NSURLRequest *r, BOOL *tuned) {
    *tuned = TaskTuned(s);
    if (!*tuned || !r) return r;
    if (@available(iOS 14.5, macOS 11.3, *)) {
        NSMutableURLRequest *m = [r mutableCopy];
        m.assumesHTTP3Capable = YES;
        return m;
    }
    return r;
}

static void Adopt(NSURLSession *s, NSURLSessionTask *t, BOOL tuned) {
    int column = ColumnFor(s, tuned);
    if (!t || column == WSNone) return;
    objc_setAssociatedObject(t, kTaskColumn, @(column), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (@available(iOS 15.0, macOS 12.0, *)) {
        if (!t.delegate) t.delegate = Spy();
    }
}

static BOOL IsNetworkError(NSError *e) {
    if (![e.domain isEqualToString:NSURLErrorDomain]) return NO;
    switch (e.code) {
        case NSURLErrorTimedOut:
        case NSURLErrorNetworkConnectionLost:
        case NSURLErrorCannotConnectToHost:
        case NSURLErrorNotConnectedToInternet:
        case NSURLErrorDataNotAllowed:
        case NSURLErrorCannotFindHost:
        case NSURLErrorDNSLookupFailed:
            return YES;
        default:
            return NO;
    }
}

typedef void (^WSDataDone)(NSData *, NSURLResponse *, NSError *);
typedef void (^WSFileDone)(NSURL *, NSURLResponse *, NSError *);

// A GET that fails for want of network gets the cached copy, if the session's cache has one, instead of the error.
static WSDataDone Rescue(NSURLSession *s, NSURLRequest *r, WSDataDone done) {
    if (!done || !r || ![(r.HTTPMethod ?: @"GET") isEqualToString:@"GET"]) return done;
    NSURLCache *cache = s.configuration.URLCache;
    if (!cache) return done;
    int column = ColumnFor(s, YES);
    NSMutableURLRequest *key = [r mutableCopy];   // looked up as an ordinary request, whatever cache policy it had
    key.cachePolicy = NSURLRequestUseProtocolCachePolicy;
    return ^(NSData *data, NSURLResponse *response, NSError *error) {
        NSCachedURLResponse *cached = error && IsNetworkError(error) ? [cache cachedResponseForRequest:key] : nil;
        if (!cached) {
            done(data, response, error);
            return;
        }
        LOG(@"cached copy for %@ after %@", r.URL.host, error.localizedDescription);
        if (column != WSNone && Counted()) dispatch_async(g_q, ^{
            Bump(Column(column), @"rescued");
            SaveSoon();
        });
        done(cached.data, cached.response, nil);
    };
}

#pragma mark - Hooks

static NSURLSession *(*orig_s1)(id, SEL, NSURLSessionConfiguration *);
static NSURLSession *hook_s1(id self, SEL _cmd, NSURLSessionConfiguration *c) {
    int state;
    NSURLSession *s = orig_s1(self, _cmd, Tune(c, &state));
    MarkSession(s, state);
    return s;
}

static NSURLSession *(*orig_s3)(id, SEL, NSURLSessionConfiguration *, id, NSOperationQueue *);
static NSURLSession *hook_s3(id self, SEL _cmd, NSURLSessionConfiguration *c, id delegate, NSOperationQueue *queue) {
    int state;
    NSURLSession *s = orig_s3(self, _cmd, Tune(c, &state), delegate, queue);
    MarkSession(s, state);
    return s;
}

static id (*orig_dReq)(id, SEL, NSURLRequest *);
static id hook_dReq(NSURLSession *self, SEL _cmd, NSURLRequest *r) {
    BOOL tuned;
    r = Prepare(self, r, &tuned);
    id t = orig_dReq(self, _cmd, r);
    Adopt(self, t, tuned);
    return t;
}

static id (*orig_dReqDone)(id, SEL, NSURLRequest *, WSDataDone);
static id hook_dReqDone(NSURLSession *self, SEL _cmd, NSURLRequest *r, WSDataDone done) {
    BOOL tuned;
    r = Prepare(self, r, &tuned);
    id t = orig_dReqDone(self, _cmd, r, tuned ? Rescue(self, r, done) : done);
    Adopt(self, t, tuned);
    return t;
}

static id (*orig_dURL)(id, SEL, NSURL *);
static id hook_dURL(NSURLSession *self, SEL _cmd, NSURL *u) {
    BOOL tuned = TaskTuned(self);
    id t = orig_dURL(self, _cmd, u);
    Adopt(self, t, tuned);
    return t;
}

static id (*orig_dURLDone)(id, SEL, NSURL *, WSDataDone);
static id hook_dURLDone(NSURLSession *self, SEL _cmd, NSURL *u, WSDataDone done) {
    BOOL tuned = TaskTuned(self);
    WSDataDone d = tuned && u ? Rescue(self, [NSURLRequest requestWithURL:u], done) : done;
    id t = orig_dURLDone(self, _cmd, u, d);
    Adopt(self, t, tuned);
    return t;
}

static id (*orig_fReq)(id, SEL, NSURLRequest *);
static id hook_fReq(NSURLSession *self, SEL _cmd, NSURLRequest *r) {
    BOOL tuned;
    r = Prepare(self, r, &tuned);
    id t = orig_fReq(self, _cmd, r);
    Adopt(self, t, tuned);
    return t;
}

static id (*orig_fReqDone)(id, SEL, NSURLRequest *, WSFileDone);
static id hook_fReqDone(NSURLSession *self, SEL _cmd, NSURLRequest *r, WSFileDone done) {
    BOOL tuned;
    r = Prepare(self, r, &tuned);
    id t = orig_fReqDone(self, _cmd, r, done);
    Adopt(self, t, tuned);
    return t;
}

// Replaces sel on cls itself, adding it there when cls only inherits it, so the superclass is left alone.
static void Hook(Class cls, SEL sel, IMP imp, IMP *orig) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        LOG(@"not found: %s %s", class_getName(cls), sel_getName(sel));
        return;
    }
    IMP inherited = method_getImplementation(m);
    IMP replaced = class_replaceMethod(cls, sel, imp, method_getTypeEncoding(m));
    *orig = replaced ?: inherited;
    LOG(@"hooked %s %s", class_getName(cls), sel_getName(sel));
}

// Runs once, from whichever of this dylib's constructors comes first (their order across files isn't promised).
void WSStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ @autoreleasepool {
        g_q = dispatch_queue_create("weaksignal", DISPATCH_QUEUE_SERIAL);
        LoadStats([NSUserDefaults.standardUserDefaults dictionaryForKey:kStats]);

        // A/B every launch alternates from the last launch (the first launch is on).
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        g_on = WSABEveryLaunch() ? ![d boolForKey:kLastLaunchOn] : BoolSetting(kOn, YES);
        [d setBool:g_on forKey:kLastLaunchOn];
        g_launchOn = g_on;
        if (g_on) RaiseCache();
        LOG(@"this launch: %@", g_on ? @"on" : @"off");

        g_monitor = nw_path_monitor_create();
        nw_path_monitor_set_queue(g_monitor, g_q);
        nw_path_monitor_set_update_handler(g_monitor, ^(nw_path_t path) {
            g_cellular = nw_path_uses_interface_type(path, nw_interface_type_cellular);
        });
        nw_path_monitor_start(g_monitor);

        Class meta = object_getClass(NSURLSession.class);
        Hook(meta, @selector(sessionWithConfiguration:), (IMP)hook_s1, (IMP *)&orig_s1);
        Hook(meta, @selector(sessionWithConfiguration:delegate:delegateQueue:), (IMP)hook_s3, (IMP *)&orig_s3);

        Class local = NSClassFromString(@"__NSURLSessionLocal") ?: NSURLSession.class;
        Hook(local, @selector(dataTaskWithRequest:), (IMP)hook_dReq, (IMP *)&orig_dReq);
        Hook(local, @selector(dataTaskWithRequest:completionHandler:), (IMP)hook_dReqDone, (IMP *)&orig_dReqDone);
        Hook(local, @selector(dataTaskWithURL:), (IMP)hook_dURL, (IMP *)&orig_dURL);
        Hook(local, @selector(dataTaskWithURL:completionHandler:), (IMP)hook_dURLDone, (IMP *)&orig_dURLDone);
        Hook(local, @selector(downloadTaskWithRequest:), (IMP)hook_fReq, (IMP *)&orig_fReq);
        Hook(local, @selector(downloadTaskWithRequest:completionHandler:), (IMP)hook_fReqDone, (IMP *)&orig_fReqDone);
    } });
}

__attribute__((constructor)) static void WeakSignalInit(void) { WSStart(); }
