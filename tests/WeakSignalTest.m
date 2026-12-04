// WeakSignalTest.m — a macOS self-check of WeakSignal.m, run by CI before the iOS build.
// Foundation's NSURLSession classes are the same on macOS, so the hooks can be tested without a phone.
#import <Foundation/Foundation.h>
#import <arpa/inet.h>
#import <netinet/in.h>
#import <sys/socket.h>
#import <unistd.h>
#import "../WeakSignal.h"

#define CHECK(cond, ...) do { if (!(cond)) { fprintf(stderr, "FAIL line %d: ", __LINE__); \
    fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); exit(1); } } while (0)

static void Wait(BOOL (^done)(void), double seconds) {
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (!done() && until.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
}

static NSString *Text(NSData *d) { return d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil; }

// A one-request HTTP server on 127.0.0.1. Returns its port; *sent gets what the client sent.
static int Serve(NSString *__strong *sent) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = {0};
    a.sin_len = sizeof a;
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    CHECK(bind(fd, (struct sockaddr *)&a, sizeof a) == 0, "bind");
    CHECK(listen(fd, 1) == 0, "listen");
    socklen_t len = sizeof a;
    getsockname(fd, (struct sockaddr *)&a, &len);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        int c = accept(fd, NULL, NULL);
        char buf[4096];
        ssize_t n = read(c, buf, sizeof buf - 1);
        NSString *got = n > 0 ? [[NSString alloc] initWithBytes:buf length:(NSUInteger)n encoding:NSUTF8StringEncoding] : @"";
        const char *reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok";
        write(c, reply, strlen(reply));
        close(c);
        close(fd);
        dispatch_async(dispatch_get_main_queue(), ^{ *sent = got; });
    });
    return ntohs(a.sin_port);
}

static NSInteger Stat(NSString *column, NSString *key) { return [WSSnapshot()[column][key] integerValue]; }

#pragma mark - Stand-ins for Instagram's classes (same selectors and argument types as its binary)

// Their presence makes WeakSignalInstagram.m install its hooks in this test, so the argument passing, the config
// overrides and the drop handling run for real.
@interface IGTigonNetworkLayer : NSObject {
  @public
    unsigned int timeout;
}
@end
@implementation IGTigonNetworkLayer
- (instancetype)initWithSandboxProvider:(id (^)(void))p totalReqTimeout:(unsigned int)t preconnectList:(id)l
                                 client:(unsigned long long)c {
    if ((self = [super init])) timeout = t;
    return self;
}
// Instagram 445's version, with a logger first.
- (instancetype)initWithLogger:(id)logger andSandboxProvider:(id (^)(void))p totalReqTimeout:(unsigned int)t
                preconnectList:(id)l client:(unsigned long long)c {
    if ((self = [super init])) timeout = t;
    return self;
}
@end

typedef struct {   // {?=q{?=[5{?=cc}]}}, as in Instagram
    long long a;
    struct {
        struct { char b, c; } r[5];
    } ranks;
} TestRanking;

@interface IGFNFMediaPrefetchTigonQueueLayer : NSObject {
  @public
    unsigned long long concurrent, pending;
    long long rankingA;
}
@end
@implementation IGFNFMediaPrefetchTigonQueueLayer
- (instancetype)initWithNextLayer:(id)n maximumConcurrentRequests:(unsigned long long)c
           maximumPendingRequests:(unsigned long long)p rankingConfig:(TestRanking)r {
    if ((self = [super init])) {
        concurrent = c;
        pending = p;
        rankingA = r.a;
    }
    return self;
}
@end

@interface IGNetworkRequestSummary : NSObject
@end
@implementation IGNetworkRequestSummary
- (instancetype)initWithBytesDownExpected:(unsigned long long)a downloaded:(unsigned long long)b
                             responseSize:(unsigned long long)c bytesUpExpected:(unsigned long long)d
                                 uploaded:(unsigned long long)e requestSendTimeMs:(unsigned long long)f
                        timeToFirstByteMs:(unsigned long long)g timeToResponseBodyStartMs:(unsigned long long)h
                         timeToLastByteMs:(unsigned long long)i totalRequestTimeMs:(unsigned long long)j {
    return [super init];
}
@end

static NSMutableArray<NSString *> *g_reach;
@interface FBTigonMNSServiceProvider : NSObject
@end
@implementation FBTigonMNSServiceProvider
- (void)reachabilityStateChangedTo:(unsigned long long)to from:(unsigned long long)from {
    @synchronized(g_reach) { [g_reach addObject:[NSString stringWithFormat:@"%llu<-%llu", to, from]]; }
}
@end

@interface FBMobileConfigStartupConfigs : NSObject
@end
@implementation FBMobileConfigStartupConfigs
+ (instancetype)getInstance {
    static FBMobileConfigStartupConfigs *i;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ i = [self new]; });
    return i;
}
- (NSString *)convertSpecifierToParamName:(unsigned long long)s {
    return s == 42 ? @"ig_ios_tigon_config.mvfst_enable_pacing"
         : s == 43 ? @"ig_ios_tigon_config.quic_idle_timeout_ms"
         : s == 44 ? @"ig_ios_tigon_config.quic_congestion_control_algorithm"
         : s == 45 ? @"ig_ios_traffic_tasos_bwe_manager.bad_network_quality_high_conf_scale_factor"
         : nil;
}
- (BOOL)getBool:(unsigned long long)s withDefault:(BOOL)d { return d; }
- (long long)getInt64:(unsigned long long)s withDefault:(long long)d { return d; }
- (double)getDouble:(unsigned long long)s withDefault:(double)d { return d; }
- (id)getString:(unsigned long long)s withDefault:(id)d { return d; }
@end

static void TestInstagram(void) {
    if (!WSLaunchOn()) {
        printf("NOTE this launch is an A/B 'off' launch: Instagram checks skipped (run again)\n");
        return;
    }
    // Total request timeout doubled; prefetch concurrency halved, the 24-byte struct passed through intact.
    IGTigonNetworkLayer *layer = [[IGTigonNetworkLayer alloc] initWithSandboxProvider:nil totalReqTimeout:30
                                                                       preconnectList:nil client:7];
    CHECK(layer && layer->timeout == 60, "timeout %u", layer ? layer->timeout : 0);
    IGTigonNetworkLayer *layer445 = [[IGTigonNetworkLayer alloc] initWithLogger:nil andSandboxProvider:nil
                                                                totalReqTimeout:45 preconnectList:nil client:7];
    CHECK(layer445 && layer445->timeout == 90, "445 timeout %u", layer445 ? layer445->timeout : 0);
    TestRanking r = {.a = 1234567};
    IGFNFMediaPrefetchTigonQueueLayer *q = [[IGFNFMediaPrefetchTigonQueueLayer alloc]
        initWithNextLayer:nil maximumConcurrentRequests:6 maximumPendingRequests:9 rankingConfig:r];
    CHECK(q->concurrent == 3 && q->pending == 9 && q->rankingA == 1234567, "prefetch %llu %llu %lld", q->concurrent,
          q->pending, q->rankingA);

    // Config overrides: set, at least, unknown left alone.
    FBMobileConfigStartupConfigs *mc = [FBMobileConfigStartupConfigs getInstance];
    CHECK([mc getBool:42 withDefault:NO], "pacing not forced on");
    CHECK([mc getInt64:43 withDefault:30000] == 60000, "idle timeout not raised");
    CHECK([mc getInt64:43 withDefault:90000] == 90000, "idle timeout lowered");
    CHECK([[mc getString:44 withDefault:@"cubic"] isEqual:@"copa"], "congestion control not copa");
    CHECK([mc getDouble:45 withDefault:0.9] == 0.6, "scale factor not capped");
    CHECK(![mc getBool:99 withDefault:NO], "unknown parameter changed");
    Wait(^{ return (BOOL)[WSSnapshot()[@"appInfo"] containsString:@"mvfst_enable_pacing false→true"]; }, 2);
    NSString *info = WSSnapshot()[@"appInfo"];
    printf("Instagram info:\n%s\n", info.UTF8String);
    CHECK([info containsString:@"mvfst_enable_pacing false→true"], "override not reported");

    // A drop that comes back within the grace period never reaches Tigon; a longer one arrives late.
    g_reach = [NSMutableArray array];
    FBTigonMNSServiceProvider *mns = [FBTigonMNSServiceProvider new];
    [mns reachabilityStateChangedTo:1 from:2];
    [mns reachabilityStateChangedTo:2 from:1];
    CHECK(g_reach.count == 0, "blip passed on: %s", g_reach.description.UTF8String);
    Wait(^{ return (BOOL)([WSSnapshot()[@"drops"] integerValue] >= 1); }, 2);
    CHECK([WSSnapshot()[@"drops"] integerValue] == 1, "drop not counted");
    [mns reachabilityStateChangedTo:1 from:2];
    Wait(^{ BOOL n; @synchronized(g_reach) { n = g_reach.count >= 1; } return n; }, 5);
    CHECK(g_reach.count == 1 && [g_reach[0] isEqual:@"1<-2"], "long drop: %s", g_reach.description.UTF8String);
    [mns reachabilityStateChangedTo:4 from:1];   // then Wi-Fi: passed straight on
    CHECK(g_reach.count == 2 && [g_reach[1] isEqual:@"4<-1"], "change after drop: %s", g_reach.description.UTF8String);

    // Request timings arrive through the summary.
    (void)[[IGNetworkRequestSummary alloc] initWithBytesDownExpected:0 downloaded:0 responseSize:0 bytesUpExpected:0
                                                            uploaded:0 requestSendTimeMs:0 timeToFirstByteMs:300
                                           timeToResponseBodyStartMs:0 timeToLastByteMs:0 totalRequestTimeMs:1200];
    Wait(^{ return (BOOL)(Stat(@"app-with", @"count") >= 1); }, 2);
    CHECK(Stat(@"app-with", @"count") == 1, "summary not recorded");
    CHECK([WSSnapshot()[@"app-with"][@"total"] doubleValue] == 1.2, "summary time wrong");
    printf("Instagram checks OK\n");
}

int main(void) {
    @autoreleasepool {
        WSSetCellularOnly(NO);   // the runner is on ethernet
        WSResetStats();
        TestInstagram();
        WSSetOn(YES);

        // 1. A session gets the weak-signal values; the app's own configuration is untouched.
        NSURLSessionConfiguration *cfg = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        cfg.timeoutIntervalForRequest = 10;
        cfg.HTTPMaximumConnectionsPerHost = 6;
        cfg.URLCache = [[NSURLCache alloc] initWithMemoryCapacity:1 << 20 diskCapacity:0 directoryURL:nil];
        NSURLSession *s = [NSURLSession sessionWithConfiguration:cfg];
        NSURLSessionConfiguration *got = s.configuration;
        CHECK(got.timeoutIntervalForRequest == 60, "timeout %.0f", got.timeoutIntervalForRequest);
        CHECK(got.waitsForConnectivity, "waitsForConnectivity off");
        CHECK(got.HTTPMaximumConnectionsPerHost == 2, "connections per host %ld", (long)got.HTTPMaximumConnectionsPerHost);
        CHECK(got.shouldUseExtendedBackgroundIdleMode, "extended idle off");
        CHECK(cfg.timeoutIntervalForRequest == 10, "the app's configuration was changed");

        // 2. A request is marked for HTTP/3, goes through, and is counted under "with".
        static NSString *sent;
        int port = Serve(&sent);
        NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%d/ok", port]];
        __block NSData *body;
        __block NSError *error;
        __block BOOL done = NO;
        NSURLSessionDataTask *t = [s dataTaskWithRequest:[NSURLRequest requestWithURL:url]
                                       completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            body = d;
            error = e;
            done = YES;
        }];
        if (@available(macOS 11.3, *)) CHECK(t.originalRequest.assumesHTTP3Capable, "assumesHTTP3Capable not set");
        [t resume];
        Wait(^{ return done; }, 10);
        CHECK(done && !error && [Text(body) isEqualToString:@"ok"], "local request: %s", error.description.UTF8String);
        Wait(^{ return (BOOL)(sent != nil); }, 5);
        printf("Headers NSURLSession sent:\n%s\n", sent.UTF8String);
        NSString *lower = sent.lowercaseString;
        printf("NOTE Accept-Encoding has gzip: %s, br: %s\n",
               [lower containsString:@"gzip"] ? "yes" : "NO", [lower containsString:@"br"] ? "yes" : "NO");
        if (@available(macOS 12.0, *)) {
            Wait(^{ return (BOOL)(Stat(@"with", @"count") >= 1); }, 5);
            CHECK(Stat(@"with", @"count") == 1, "metrics not recorded: %s", WSSnapshot().description.UTF8String);
            CHECK(Stat(@"without", @"count") == 0, "counted under without");
        }

        // 3. A GET that can't connect gets the cached copy instead of the error.
        NSURL *dead = [NSURL URLWithString:@"http://127.0.0.1:9/cached"];   // port 9: nothing listens
        NSMutableURLRequest *deadRequest = [NSMutableURLRequest requestWithURL:dead];
        NSURLCache *cache = s.configuration.URLCache;
        NSHTTPURLResponse *old = [[NSHTTPURLResponse alloc] initWithURL:dead statusCode:200 HTTPVersion:@"HTTP/1.1"
                                                           headerFields:@{@"Cache-Control": @"max-age=3600"}];
        [cache storeCachedResponse:[[NSCachedURLResponse alloc] initWithResponse:old
                                                                            data:[@"cached" dataUsingEncoding:NSUTF8StringEncoding]]
                        forRequest:deadRequest];
        Wait(^{ return (BOOL)([cache cachedResponseForRequest:deadRequest] != nil); }, 3);
        CHECK([cache cachedResponseForRequest:deadRequest], "test setup: the cache didn't keep the response");
        deadRequest.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;   // make it go to the network
        body = nil;
        error = nil;
        done = NO;
        [[s dataTaskWithRequest:deadRequest completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            body = d;
            error = e;
            done = YES;
        }] resume];
        Wait(^{ return done; }, 30);
        CHECK(done, "the failing request never finished");
        CHECK(!error && [Text(body) isEqualToString:@"cached"], "no cached copy: %s", error.description.UTF8String);
        Wait(^{ return (BOOL)(Stat(@"with", @"rescued") >= 1); }, 3);
        CHECK(Stat(@"with", @"rescued") == 1, "rescue not counted");

        // 4. Switched off, new sessions and requests are left as the app made them.
        WSSetOn(NO);
        NSURLSession *plain = [NSURLSession sessionWithConfiguration:cfg];
        CHECK(plain.configuration.timeoutIntervalForRequest == 10, "tuned while off");
        NSURLSessionDataTask *p = [plain dataTaskWithRequest:[NSURLRequest requestWithURL:url]];
        if (@available(macOS 11.3, *)) CHECK(!p.originalRequest.assumesHTTP3Capable, "HTTP/3 set while off");
        [p cancel];

        printf("OK\n");
    }
    return 0;
}
