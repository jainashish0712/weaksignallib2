//
//  WeakSignalHUD.m
//  A floating panel comparing requests made with the dylib against requests made without it, in %.
//
//  Collapsed it is a small pill ("WS −38%") that can be dragged; tap it to open the panel. A three-finger
//  double-tap anywhere hides or shows the whole thing. It lives in its own window above the app and lets every
//  touch outside the pill or panel through.
//

#import <UIKit/UIKit.h>
#import <CoreTelephony/CTTelephonyNetworkInfo.h>
#import <objc/runtime.h>
#import "WeakSignal.h"

static NSString *const kHidden = @"weaksignal.hud.hidden";
static NSString *const kPillX = @"weaksignal.hud.x", *const kPillY = @"weaksignal.hud.y";

@interface WSHUDWindow : UIWindow
@end

@implementation WSHUDWindow
// Touches that land on nothing of ours go to the app underneath.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self || hit == self.rootViewController.view ? nil : hit;
}
// Private UIKit overrides (as FLEX uses): never take the status bar or the keyboard from the app.
- (BOOL)_canAffectStatusBarAppearance { return NO; }
- (BOOL)_canBecomeKeyWindow { return NO; }
@end

@interface WSHUDController : UIViewController
@end

@implementation WSHUDController {
    UIButton *_pill;
    UIView *_panel;
    UILabel *_table;
    UIButton *_onButton, *_abButton, *_cellButton;
    NSTimer *_timer;
    CTTelephonyNetworkInfo *_telephony;
    CGSize _placedFor;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    _telephony = [CTTelephonyNetworkInfo new];

    _pill = [UIButton buttonWithType:UIButtonTypeCustom];
    _pill.backgroundColor = [UIColor colorWithWhite:0 alpha:0.72];
    _pill.layer.cornerRadius = 15;
    _pill.titleLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    _pill.contentEdgeInsets = UIEdgeInsetsMake(0, 10, 0, 10);
    [_pill setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    _pill.accessibilityLabel = @"Weak signal stats";
    [_pill addTarget:self action:@selector(open) forControlEvents:UIControlEventTouchUpInside];
    [_pill addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)]];
    [self.view addSubview:_pill];

    _panel = [UIView new];
    _panel.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.9];
    _panel.layer.cornerRadius = 14;
    _panel.hidden = YES;
    [self.view addSubview:_panel];

    _table = [UILabel new];
    _table.numberOfLines = 0;
    _table.textColor = UIColor.whiteColor;
    _table.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    _table.adjustsFontSizeToFitWidth = YES;
    _table.minimumScaleFactor = 0.7;

    _onButton = [self button:@selector(toggleOn)];
    _abButton = [self button:@selector(toggleAB)];
    _cellButton = [self button:@selector(toggleCellular)];
    UIButton *reset = [self button:@selector(reset)], *close = [self button:@selector(close)];
    [reset setTitle:@"Reset" forState:UIControlStateNormal];
    [close setTitle:@"Close" forState:UIControlStateNormal];

    UIStackView *row1 = [self row:@[_onButton, _abButton]], *row2 = [self row:@[_cellButton, reset, close]];
    // The table scrolls once it is taller than 60 % of the screen (an app's override list can be long).
    UIScrollView *scroll = [UIScrollView new];
    scroll.indicatorStyle = UIScrollViewIndicatorStyleWhite;
    _table.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:_table];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[scroll, row1, row2]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 8;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [_panel addSubview:stack];
    NSLayoutConstraint *fit = [scroll.heightAnchor constraintEqualToAnchor:_table.heightAnchor];
    fit.priority = UILayoutPriorityDefaultLow;
    [NSLayoutConstraint activateConstraints:@[
        [_table.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [_table.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [_table.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [_table.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [_table.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
        fit,
        [scroll.heightAnchor constraintLessThanOrEqualToAnchor:self.view.heightAnchor multiplier:0.6],
        [stack.topAnchor constraintEqualToAnchor:_panel.topAnchor constant:12],
        [stack.bottomAnchor constraintEqualToAnchor:_panel.bottomAnchor constant:-12],
        [stack.leadingAnchor constraintEqualToAnchor:_panel.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:_panel.trailingAnchor constant:-12],
    ]];
    _panel.translatesAutoresizingMaskIntoConstraints = NO;
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    NSLayoutConstraint *width = [_panel.widthAnchor constraintEqualToConstant:340];
    width.priority = UILayoutPriorityDefaultHigh;   // narrower screens: the next line wins
    [NSLayoutConstraint activateConstraints:@[
        [_panel.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [_panel.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        width,
        [_panel.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-16],
    ]];
    [self refresh];
}

- (UIButton *)button:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    b.titleLabel.adjustsFontSizeToFitWidth = YES;
    b.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12];
    b.layer.cornerRadius = 8;
    [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [b.heightAnchor constraintEqualToConstant:30].active = YES;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (UIStackView *)row:(NSArray<UIView *> *)views {
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:views];
    row.spacing = 6;
    row.distribution = UIStackViewDistributionFillEqually;
    return row;
}

// Placed from the saved spot only when the screen size changes, so a refresh mid-drag doesn't snap it back.
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (CGSizeEqualToSize(_placedFor, self.view.bounds.size)) return;
    _placedFor = self.view.bounds.size;
    [self placePill];
}

// The pill's spot is kept as a fraction of the screen, so it survives rotation; default near the top right.
- (void)placePill {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    CGFloat fx = [d objectForKey:kPillX] ? [d doubleForKey:kPillX] : 0.85;
    CGFloat fy = [d objectForKey:kPillY] ? [d doubleForKey:kPillY] : 0.12;
    CGRect b = self.view.bounds;
    [self sizePill];
    _pill.center = [self clamp:CGPointMake(fx * b.size.width, fy * b.size.height)];
}

- (void)sizePill {
    [_pill sizeToFit];
    _pill.bounds = CGRectMake(0, 0, MAX(_pill.bounds.size.width, 60), 30);
}

- (CGPoint)clamp:(CGPoint)p {
    CGRect area = UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets);
    CGSize half = CGSizeMake(_pill.bounds.size.width / 2, _pill.bounds.size.height / 2);
    p.x = MIN(MAX(p.x, CGRectGetMinX(area) + half.width), CGRectGetMaxX(area) - half.width);
    p.y = MIN(MAX(p.y, CGRectGetMinY(area) + half.height), CGRectGetMaxY(area) - half.height);
    return p;
}

- (void)drag:(UIPanGestureRecognizer *)pan {
    CGPoint t = [pan translationInView:self.view];
    _pill.center = [self clamp:CGPointMake(_pill.center.x + t.x, _pill.center.y + t.y)];
    [pan setTranslation:CGPointZero inView:self.view];
    if (pan.state == UIGestureRecognizerStateEnded) {
        CGSize s = self.view.bounds.size;
        [NSUserDefaults.standardUserDefaults setDouble:_pill.center.x / s.width forKey:kPillX];
        [NSUserDefaults.standardUserDefaults setDouble:_pill.center.y / s.height forKey:kPillY];
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self startTimer];
}

- (void)startTimer {
    [_timer invalidate];
    __weak typeof(self) weakSelf = self;
    _timer = [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) { [weakSelf refresh]; }];
}

- (void)open {
    _panel.hidden = NO;
    _pill.hidden = YES;
    [self refresh];
}

- (void)close {
    _panel.hidden = YES;
    _pill.hidden = NO;
}

- (void)toggleOn { WSSetOn(!WSIsOn()); [self refresh]; }
- (void)toggleAB { WSSetABEveryLaunch(!WSABEveryLaunch()); [self refresh]; }
- (void)toggleCellular { WSSetCellularOnly(!WSCellularOnly()); [self refresh]; }
- (void)reset { WSResetStats(); [self refresh]; }

#pragma mark - Text

// Columns padded by hand (the font is monospaced): format widths on %@ aren't something to rely on.
static NSString *Pad(NSString *s, NSUInteger width, BOOL right) {
    if (s.length >= width) return s;
    NSString *fill = [@"" stringByPaddingToLength:width - s.length withString:@" " startingAtIndex:0];
    return right ? [fill stringByAppendingString:s] : [s stringByAppendingString:fill];
}

static NSString *Seconds(double s) { return s < 0 ? @"–" : [NSString stringWithFormat:@"%.2f s", s]; }
static NSString *Percent(double p) { return p < 0 ? @"–" : [NSString stringWithFormat:@"%.0f%%", p]; }

// The change from without to with, in %; "–" until both columns have enough requests or when there is no base.
static NSString *Change(double without, double with, BOOL enough) {
    if (!enough || without <= 0 || with < 0) return enough ? @"–" : @"need data";
    double c = (with - without) / without * 100;
    if (fabs(c) < 0.5) return @"0%";
    return [NSString stringWithFormat:@"%@%.0f%%", c < 0 ? @"−" : @"+", fabs(c)];
}

static double Share(NSDictionary *c, NSString *key, BOOL lessRescued) {
    double n = [c[@"count"] doubleValue];
    if (n <= 0) return -1;
    double v = [c[key] doubleValue] - (lessRescued ? [c[@"rescued"] doubleValue] : 0);
    return MAX(0, v) / n * 100;
}

- (NSString *)network {
    if (!WSOnCellular()) return @"Wi-Fi / other";
    NSString *tech = _telephony.serviceCurrentRadioAccessTechnology.allValues.firstObject;
    NSString *name = !tech ? @"?"
        : [tech hasSuffix:@"NR"] || [tech hasSuffix:@"NRNSA"] ? @"5G"
        : [tech hasSuffix:@"LTE"] ? @"LTE"
        : [tech hasSuffix:@"Edge"] || [tech hasSuffix:@"GPRS"] ? @"2G"
        : @"3G";
    return [@"Cellular · " stringByAppendingString:name];
}

- (void)refresh {
    if (self.view.window.hidden) return;
    NSDictionary *snap = WSSnapshot();
    NSDictionary *wo = snap[@"without"], *wi = snap[@"with"];
    NSInteger nWo = [wo[@"count"] integerValue], nWi = [wi[@"count"] integerValue];
    BOOL enough = nWo >= WSMinSample && nWi >= WSMinSample;
    double tWo = [wo[@"total"] doubleValue], tWi = [wi[@"total"] doubleValue];

    // An app's own stack (Instagram's Tigon) carries most of its traffic, so its numbers lead when it has them.
    NSString *appName = snap[@"appName"];
    NSDictionary *ao = snap[@"app-without"], *ai = snap[@"app-with"];
    NSInteger aWo = [ao[@"count"] integerValue], aWi = [ai[@"count"] integerValue];
    BOOL appEnough = aWo >= WSMinSample && aWi >= WSMinSample;
    double atWo = [ao[@"total"] doubleValue], atWi = [ai[@"total"] doubleValue];

    NSString *headline = appName && appEnough && atWo > 0 && atWi >= 0 ? Change(atWo, atWi, YES)
                         : enough && tWo > 0 && tWi >= 0 ? Change(tWo, tWi, YES)
                         : [NSString stringWithFormat:@"%@ %ld/%ld", WSIsOn() ? @"on" : @"off",
                            (long)(appName ? aWo : nWo), (long)(appName ? aWi : nWi)];
    [_pill setTitle:[@"WS " stringByAppendingString:headline] forState:UIControlStateNormal];
    CGPoint centre = _pill.center;
    [self sizePill];
    _pill.center = [self clamp:centre];
    if (_panel.hidden) return;

    double fWo = Share(wo, @"failed", NO), fWi = Share(wi, @"failed", YES);
    double cWo = Share(wo, @"fresh", NO), cWi = Share(wi, @"fresh", NO);
    NSString *(^line)(NSString *, NSString *, NSString *, NSString *) =
        ^(NSString *name, NSString *a, NSString *b, NSString *c) {
            return [NSString stringWithFormat:@"%@%@%@%@", Pad(name, 16, NO), Pad(a, 9, YES), Pad(b, 9, YES),
                                              Pad(c, 10, YES)];
        };
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:[NSString stringWithFormat:@"Weak signal · %@", [self network]]];
    [lines addObject:[NSString stringWithFormat:@"This launch: %@%@", WSIsOn() ? @"ON" : @"OFF",
                      WSABEveryLaunch() ? (WSIsOn() ? @" · next launch OFF" : @" · next launch ON") : @""]];
    [lines addObject:@""];
    [lines addObject:line(@"", @"Without", @"With", @"Change")];
    [lines addObject:line(@"Request time", Seconds(tWo), Seconds(tWi), Change(tWo, tWi, enough))];
    double bWo = [wo[@"ttfb"] doubleValue], bWi = [wi[@"ttfb"] doubleValue];
    [lines addObject:line(@"First byte", Seconds(bWo), Seconds(bWi), Change(bWo, bWi, enough))];
    [lines addObject:line(@"Failed", Percent(fWo), Percent(fWi), Change(fWo, fWi, enough))];
    [lines addObject:line(@"New connections", Percent(cWo), Percent(cWi), Change(cWo, cWi, enough))];
    [lines addObject:line(@"Saved by cache", @"–", [wi[@"rescued"] stringValue], @"")];
    [lines addObject:line(@"Requests", [@(nWo) stringValue], [@(nWi) stringValue], @"")];
    if (appName) {
        double abWo = [ao[@"ttfb"] doubleValue], abWi = [ai[@"ttfb"] doubleValue];
        [lines addObject:@""];
        [lines addObject:line(appName, @"", @"", @"")];
        [lines addObject:line(@"Request time", Seconds(atWo), Seconds(atWi), Change(atWo, atWi, appEnough))];
        [lines addObject:line(@"First byte", Seconds(abWo), Seconds(abWi), Change(abWo, abWi, appEnough))];
        [lines addObject:line(@"Requests", [@(aWo) stringValue], [@(aWi) stringValue], @"")];
        [lines addObject:[NSString stringWithFormat:@"Signal drops absorbed this launch: %ld",
                          [snap[@"drops"] longValue]]];
        if (snap[@"appInfo"]) [lines addObject:snap[@"appInfo"]];
        [lines addObject:@"The top table is the app's NSURLSession traffic, usually a small share."];
    }
    [lines addObject:@""];
    [lines addObject:[NSString stringWithFormat:@"Medians of successful requests%@. %ld sessions tuned.",
                      WSCellularOnly() ? @" on cellular" : @"", [snap[@"sessions"] longValue]]];
    [lines addObject:@"Signal differs between launches: an indication, not a lab result. Switching mid-launch"
                     @" only affects new connections; relaunch for a clean comparison."];
    _table.text = [lines componentsJoinedByString:@"\n"];

    [_onButton setTitle:WSIsOn() ? @"Dylib: ON" : @"Dylib: OFF" forState:UIControlStateNormal];
    [_abButton setTitle:WSABEveryLaunch() ? @"A/B each launch: ON" : @"A/B each launch: OFF"
               forState:UIControlStateNormal];
    [_cellButton setTitle:WSCellularOnly() ? @"Cellular only" : @"All networks" forState:UIControlStateNormal];
}

@end

#pragma mark - Install

static WSHUDWindow *g_window;
static const void *kGestureAdded = &kGestureAdded;

@interface WSHUDToggle : NSObject
@end

@implementation WSHUDToggle
+ (void)toggle:(UITapGestureRecognizer *)tap {
    if (tap.state != UIGestureRecognizerStateEnded || !g_window) return;
    g_window.hidden = !g_window.hidden;
    [NSUserDefaults.standardUserDefaults setBool:g_window.hidden forKey:kHidden];
}
@end

// The three-finger double-tap goes on the app's own windows: ours lets touches through, so it never sees them.
static void AddToggleGesture(UIWindow *w) {
    if (!w || w == g_window || objc_getAssociatedObject(w, kGestureAdded)) return;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:WSHUDToggle.class
                                                                          action:@selector(toggle:)];
    tap.numberOfTouchesRequired = 3;
    tap.numberOfTapsRequired = 2;
    tap.cancelsTouchesInView = NO;
    tap.delaysTouchesEnded = NO;
    [w addGestureRecognizer:tap];
    objc_setAssociatedObject(w, kGestureAdded, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void Install(void) {
    UIWindowScene *scene = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:UIWindowScene.class] && s.activationState == UISceneActivationStateForegroundActive) {
            scene = (UIWindowScene *)s;
            break;
        }
    }
    if (!g_window) {
        g_window = scene ? [[WSHUDWindow alloc] initWithWindowScene:scene]
                         : [[WSHUDWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
        g_window.windowLevel = UIWindowLevelAlert + 1;
        g_window.backgroundColor = UIColor.clearColor;
        g_window.rootViewController = [WSHUDController new];
        g_window.hidden = [NSUserDefaults.standardUserDefaults boolForKey:kHidden];
    } else if (scene && g_window.windowScene != scene) {
        g_window.windowScene = scene;
    }
    for (UIWindow *w in scene ? scene.windows : UIApplication.sharedApplication.windows) AddToggleGesture(w);
}

__attribute__((constructor)) static void WeakSignalHUDInit(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *note) { Install(); }];
}
