#import <UIKit/UIKit.h>
#import <MessageUI/MessageUI.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <Preferences/PSTableCell.h>
#include <sys/utsname.h>
#include <sys/sysctl.h>
#include <dlfcn.h>
#include <ifaddrs.h>
#include <net/if.h>
#import "../shared/CPShared.h"
#import "../shared/CPGlyphs.h"

#ifndef CP_VERSION
#define CP_VERSION "1.0"
#endif

static NSString *const kCPEmail = @"mail@drahmed.me";
static NSString *const kCPSourceURL = @"https://github.com/DrAhmedHesham/CarPause";

#pragma mark - Row icons

// Settings style icon: a 29pt rounded square in a solid color with a white
// glyph centered on it.
static UIImage *CPRowIcon(UIColor *background, UIImage *glyph, CGFloat glyphSide) {
    CGSize size = CGSizeMake(29, 29);
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        [background setFill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, 29, 29) cornerRadius:6.5] fill];
        if (!glyph) return;
        CGSize g = glyph.size;
        CGFloat scale = glyphSide / MAX(g.width, g.height);
        CGSize fit = CGSizeMake(g.width * scale, g.height * scale);
        [glyph drawInRect:CGRectMake((29 - fit.width) / 2, (29 - fit.height) / 2, fit.width, fit.height)];
    }];
}

static UIImage *CPSymbol(NSString *name) {
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold];
    return [[UIImage systemImageNamed:name withConfiguration:config] imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
}

#pragma mark - Status

static CPGlyphState CPCurrentState(void) {
    if (CPIsPaused()) return CPGlyphStatePaused;
    if (CPIsConnected()) return CPGlyphStateActive;
    return CPIsReconnecting() ? CPGlyphStateReconnecting : CPGlyphStateInactive;
}

static NSString *CPResumeTime(void) {
    uint64_t state = CPReadState();
    if (!CPStateIsPaused(state) || state == UINT64_MAX) return nil;
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.timeStyle = NSDateFormatterShortStyle;
    formatter.dateStyle = NSDateFormatterNoStyle;
    return [formatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)state]];
}

// The car to show: the connected one, or the last one CarPause saw.
static NSString *CPDisplayCar(void) {
    NSString *live = CPReadCarName();
    if (CPIsConnected() && live) return live;
    CFPreferencesAppSynchronize(kCPPrefsDomain);
    NSString *saved = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("LastCar"), kCPPrefsDomain));
    if ([saved isKindOfClass:NSString.class] && saved.length) return saved;
    return live;
}

// The large icon on the card: the Control Center tile, drawn at 70pt.
static UIImage *CPStatusTile(CPGlyphState state) {
    CGFloat side = 70;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side) format:format];
    UIImage *glyph = CPGlyph(state);
    UIColor *tint = state == CPGlyphStatePaused ? CPOrange() : UIColor.whiteColor;
    glyph = [glyph imageWithTintColor:tint renderingMode:UIImageRenderingModeAlwaysOriginal];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        [[UIColor colorWithRed:0.11 green:0.11 blue:0.118 alpha:1] setFill];
        UIBezierPath *tile = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, side, side) cornerRadius:side * 0.25];
        [tile fill];
        CGFloat g = side * 0.72;
        [glyph drawInRect:CGRectMake((side - g) / 2, (side - g) / 2, g, g)];
    }];
}

// The card at the top of the page: the current state, the car, and the one
// action that makes sense right now.
@interface CPStatusCard : UIView
@property (nonatomic, copy) void (^onAction)(void);
- (void)refresh;
@end

@implementation CPStatusCard {
    UIImageView *_icon;
    UILabel *_title;
    UILabel *_subtitle;
    UIView *_divider;
    UIButton *_button;
    NSLayoutConstraint *_subtitleBottom;
    NSLayoutConstraint *_buttonBottom;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
        self.layer.cornerRadius = 14;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.clipsToBounds = YES;

        _icon = [UIImageView new];
        _title = [UILabel new];
        _title.font = [UIFont systemFontOfSize:19 weight:UIFontWeightSemibold];
        _title.textColor = UIColor.labelColor;
        _title.textAlignment = NSTextAlignmentCenter;
        _title.adjustsFontSizeToFitWidth = YES;
        _title.minimumScaleFactor = 0.8;
        _subtitle = [UILabel new];
        _subtitle.font = [UIFont systemFontOfSize:14];
        _subtitle.textColor = UIColor.secondaryLabelColor;
        _subtitle.textAlignment = NSTextAlignmentCenter;
        _divider = [UIView new];
        _divider.backgroundColor = UIColor.separatorColor;
        _button = [UIButton buttonWithType:UIButtonTypeSystem];
        _button.titleLabel.font = [UIFont systemFontOfSize:17];
        [_button addTarget:self action:@selector(CP_tapped) forControlEvents:UIControlEventTouchUpInside];

        for (UIView *view in @[_icon, _title, _subtitle, _divider, _button]) {
            view.translatesAutoresizingMaskIntoConstraints = NO;
            [self addSubview:view];
        }
        CGFloat hairline = 1.0 / UIScreen.mainScreen.scale;
        _subtitleBottom = [_subtitle.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-20];
        _buttonBottom = [_button.bottomAnchor constraintEqualToAnchor:self.bottomAnchor];
        [NSLayoutConstraint activateConstraints:@[
            [_icon.topAnchor constraintEqualToAnchor:self.topAnchor constant:22],
            [_icon.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [_icon.widthAnchor constraintEqualToConstant:70],
            [_icon.heightAnchor constraintEqualToConstant:70],
            [_title.topAnchor constraintEqualToAnchor:_icon.bottomAnchor constant:12],
            [_title.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:16],
            [_title.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-16],
            [_subtitle.topAnchor constraintEqualToAnchor:_title.bottomAnchor constant:3],
            [_subtitle.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:16],
            [_subtitle.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-16],
            [_divider.topAnchor constraintEqualToAnchor:_subtitle.bottomAnchor constant:18],
            [_divider.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [_divider.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [_divider.heightAnchor constraintEqualToConstant:hairline],
            [_button.topAnchor constraintEqualToAnchor:_divider.bottomAnchor],
            [_button.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [_button.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [_button.heightAnchor constraintEqualToConstant:48],
        ]];
        [self refresh];
    }
    return self;
}

- (void)CP_tapped {
    if (self.onAction) self.onAction();
}

- (void)refresh {
    CPGlyphState state = CPCurrentState();
    NSString *car = CPDisplayCar();
    _icon.image = CPStatusTile(state);

    NSString *title, *subtitle, *action = nil;
    UIColor *actionColor = UIColor.systemBlueColor;
    switch (state) {
        case CPGlyphStateActive:
            title = car ? [NSString stringWithFormat:@"Connected To %@", car] : @"Connected";
            subtitle = @"CarPlay is on";
            action = @"Pause CarPlay";
            actionColor = CPOrange();
            break;
        case CPGlyphStatePaused: {
            title = car ? [NSString stringWithFormat:@"Paused On %@", car] : @"Paused";
            NSString *time = CPResumeTime();
            subtitle = time ? [NSString stringWithFormat:@"Back on at %@", time] : @"Until you resume it";
            action = @"Resume Now";
            break;
        }
        case CPGlyphStateReconnecting:
            title = car ? [NSString stringWithFormat:@"Reconnecting To %@", car] : @"Reconnecting";
            subtitle = @"Trying for up to 10 minutes";
            break;
        case CPGlyphStateInactive:
            title = @"No Car Right Now";
            subtitle = car ? [NSString stringWithFormat:@"Last used with %@", car] : @"Connect to CarPlay to begin";
            if (car) action = @"Reconnect Now";
            break;
    }
    _title.text = title;
    _subtitle.text = subtitle;

    BOOL hasAction = action != nil;
    _divider.hidden = !hasAction;
    _button.hidden = !hasAction;
    [_button setTitle:action forState:UIControlStateNormal];
    [_button setTitleColor:actionColor forState:UIControlStateNormal];
    _subtitleBottom.active = !hasAction;
    _buttonBottom.active = hasAction;
}

@end

#pragma mark - Controller

@interface CPRootListController : PSListController <MFMailComposeViewControllerDelegate>
@end

@implementation CPRootListController {
    int _stateToken;
    int _connectedToken;
    int _carToken;
    int _reconnectingToken;
    UIView *_header;
    CPStatusCard *_card;
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
        [self CP_decorateSpecifiers];
    }
    return _specifiers;
}

- (void)CP_decorateSpecifiers {
    NSBundle *bundle = [NSBundle bundleForClass:self.class];
    UIImage *github = [UIImage imageNamed:@"github" inBundle:bundle compatibleWithTraitCollection:nil];

    NSDictionary<NSString *, UIImage *> *icons = @{
        @"email":  CPRowIcon(UIColor.systemBlueColor, CPSymbol(@"envelope.fill"), 17),
        @"source": CPRowIcon([UIColor colorWithWhite:0.09 alpha:1], github, 17),
        @"reset":  CPRowIcon(UIColor.systemRedColor, CPSymbol(@"arrow.clockwise"), 16),
        @"reconnect": CPRowIcon(UIColor.systemGreenColor, CPSymbol(@"car.fill"), 17),
    };
    for (PSSpecifier *specifier in _specifiers) {
        UIImage *icon = icons[specifier.identifier];
        if (icon) [specifier setProperty:icon forKey:@"iconImage"];
    }

    PSSpecifier *support = [self CP_specifier:@"supportGroup"];
    [support setProperty:[NSString stringWithFormat:@"Version %s", CP_VERSION] forKey:@"footerText"];
    [support setProperty:@1 forKey:@"footerAlignment"];
}

- (PSSpecifier *)CP_specifier:(NSString *)identifier {
    for (PSSpecifier *specifier in _specifiers) {
        if ([specifier.identifier isEqualToString:identifier]) return specifier;
    }
    return nil;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    _card = [CPStatusCard new];
    _card.translatesAutoresizingMaskIntoConstraints = NO;
    __weak typeof(self) weakSelf = self;
    _card.onAction = ^{ [weakSelf toggleNow]; };
    _header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 240)];
    [_header addSubview:_card];
    [NSLayoutConstraint activateConstraints:@[
        [_card.topAnchor constraintEqualToAnchor:_header.topAnchor constant:16],
        [_card.leadingAnchor constraintEqualToAnchor:_header.leadingAnchor constant:20],
        [_card.trailingAnchor constraintEqualToAnchor:_header.trailingAnchor constant:-20],
        [_card.bottomAnchor constraintEqualToAnchor:_header.bottomAnchor constant:-4],
    ]];
    self.table.tableHeaderView = _header;

    notify_register_dispatch(kCPStateNotification, &_stateToken, dispatch_get_main_queue(), ^(int token) {
        [weakSelf CP_refreshStatus];
    });
    notify_register_dispatch(kCPConnectedNotification, &_connectedToken, dispatch_get_main_queue(), ^(int token) {
        [weakSelf CP_refreshStatus];
    });
    notify_register_dispatch(kCPCarNameNotification, &_carToken, dispatch_get_main_queue(), ^(int token) {
        [weakSelf CP_refreshStatus];
    });
    notify_register_dispatch(kCPReconnectingNotification, &_reconnectingToken, dispatch_get_main_queue(), ^(int token) {
        [weakSelf CP_refreshStatus];
    });
}

// The table header does not size itself, so measure the card for the current
// width and hand the header back to the table when its height changes.
- (void)CP_sizeHeader {
    CGFloat width = self.table.bounds.size.width;
    if (width <= 0 || !_header) return;
    CGRect frame = _header.frame;
    frame.size.width = width;
    _header.frame = frame;
    [_header setNeedsLayout];
    [_header layoutIfNeeded];
    CGFloat height = [_header systemLayoutSizeFittingSize:CGSizeMake(width, UILayoutFittingCompressedSize.height)
                            withHorizontalFittingPriority:UILayoutPriorityRequired
                                  verticalFittingPriority:UILayoutPriorityFittingSizeLevel].height;
    if (fabs(height - frame.size.height) < 0.5) return;
    frame.size.height = height;
    _header.frame = frame;
    self.table.tableHeaderView = _header;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self CP_sizeHeader];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self CP_refreshStatus];
}

- (void)dealloc {
    notify_cancel(_stateToken);
    notify_cancel(_connectedToken);
    notify_cancel(_carToken);
    notify_cancel(_reconnectingToken);
}

- (void)CP_refreshStatus {
    [_card refresh];
    [self CP_sizeHeader];
}

// Used by the report.
- (NSString *)CP_statusText {
    switch (CPCurrentState()) {
        case CPGlyphStatePaused: {
            NSString *time = CPResumeTime();
            return time ? [NSString stringWithFormat:@"Paused until %@", time] : @"Paused";
        }
        case CPGlyphStateActive: return @"Connected";
        case CPGlyphStateReconnecting: return @"Reconnecting";
        case CPGlyphStateInactive: return @"Not Connected";
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [super tableView:tableView cellForRowAtIndexPath:indexPath];
    PSSpecifier *specifier = [cell respondsToSelector:@selector(specifier)] ? ((PSTableCell *)cell).specifier : nil;
    NSString *identifier = specifier.identifier;

    if ([identifier isEqualToString:@"reset"] || [identifier isEqualToString:@"reconnect"]) {
        cell.textLabel.textColor = UIColor.labelColor;
    } else if ([@[@"email", @"source"] containsObject:identifier]) {
        // Rows that leave the page read as regular rows, with a small arrow.
        cell.textLabel.textColor = UIColor.labelColor;
        UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightSemibold];
        UIImageView *arrow = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"arrow.up.right" withConfiguration:config]];
        arrow.tintColor = UIColor.tertiaryLabelColor;
        cell.accessoryView = arrow;
    }
    return cell;
}

#pragma mark Actions

- (void)toggleNow {
    if (!CPIsPaused() && !CPIsConnected()) {
        [self reconnectNow];
        return;
    }
    notify_post(kCPToggleNotification);
}

// Runs the whole reconnect sequence again: tell the car CarPlay is available,
// restart its Bluetooth link if needed, and keep trying for ten minutes.
- (void)reconnectNow {
    if (CPIsConnected()) return;
    if (CPIsPaused()) {
        notify_post(kCPResumeNotification);
        return;
    }
    notify_post(kCPReconnectNowNotification);
}

// Clears any pause and restarts carkitd, for when CarPlay will not come back.
- (void)resetCarPlay {
    notify_post(kCPResetNotification);
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"CarPlay Reset"
                                                                   message:@"CarPlay should reconnect in a few seconds."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)openSource {
    [UIApplication.sharedApplication openURL:[NSURL URLWithString:kCPSourceURL] options:@{} completionHandler:nil];
}

#pragma mark Report

static NSString *CPYesNo(BOOL value) { return value ? @"yes" : @"no"; }

static NSString *CPSysctlString(const char *name) {
    char buffer[256] = {0};
    size_t size = sizeof(buffer) - 1;
    if (sysctlbyname(name, buffer, &size, NULL, 0) != 0) return @"?";
    return [NSString stringWithUTF8String:buffer] ?: @"?";
}

static NSString *CPDuration(NSTimeInterval seconds) {
    long s = (long)seconds;
    if (s >= 86400) return [NSString stringWithFormat:@"%ldd %ldh", s / 86400, (s % 86400) / 3600];
    if (s >= 3600) return [NSString stringWithFormat:@"%ldh %ldm", s / 3600, (s % 3600) / 60];
    return [NSString stringWithFormat:@"%ldm %lds", s / 60, s % 60];
}

static NSDateFormatter *CPDateFormatter(void) {
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss ZZZZZ";
    return formatter;
}

// Package versions from dpkg, for the packages that matter here.
static NSDictionary<NSString *, NSString *> *CPPackageVersions(NSArray<NSString *> *packages) {
    NSString *status = [NSString stringWithContentsOfFile:@"/var/jb/var/lib/dpkg/status" encoding:NSUTF8StringEncoding error:nil];
    NSMutableDictionary *versions = [NSMutableDictionary dictionary];
    for (NSString *paragraph in [status componentsSeparatedByString:@"\n\n"]) {
        NSString *package = nil, *version = nil, *state = nil;
        for (NSString *line in [paragraph componentsSeparatedByString:@"\n"]) {
            if ([line hasPrefix:@"Package: "]) package = [line substringFromIndex:9];
            else if ([line hasPrefix:@"Version: "]) version = [line substringFromIndex:9];
            else if ([line hasPrefix:@"Status: "]) state = [line substringFromIndex:8];
        }
        if (package && [packages containsObject:package] && [state hasSuffix:@"installed"]) {
            versions[package] = version ?: @"?";
        }
    }
    return versions;
}

static NSString *CPDescribeReconnect(uint64_t value) {
    if (!value) return @"none";
    NSMutableArray *parts = [NSMutableArray arrayWithObject:[NSString stringWithFormat:@"attempt %u, %u car(s) tried, Bluetooth %u, iAP2 %u",
        CPReconnectAttempt(value), CPReconnectTried(value), CPReconnectOnBT(value), CPReconnectOnIAP(value)]];
    if (value & kCPReconnectGaveUp) [parts addObject:@"gave up"];
    if (value & kCPReconnectManual) [parts addObject:@"by hand"];
    if (value & kCPReconnectCarCalled) [parts addObject:@"car came back"];
    if (value & kCPReconnectBluetooth) [parts addObject:@"Bluetooth restarted"];
    if (value & kCPReconnectCallWait) [parts addObject:@"call"];
    if (value & kCPReconnectWiFiAsked) [parts addObject:@"asked for Wi-Fi"];
    return [parts componentsJoinedByString:@", "];
}

// Bluetooth power and connected devices, from BluetoothManager.framework.
static NSString *CPBluetoothState(void) {
    dlopen("/System/Library/PrivateFrameworks/BluetoothManager.framework/BluetoothManager", RTLD_LAZY);
    Class cls = NSClassFromString(@"BluetoothManager");
    if (![cls respondsToSelector:@selector(sharedInstance)]) return @"unknown";
    @try {
        id manager = [cls performSelector:@selector(sharedInstance)];
        BOOL on = [manager respondsToSelector:@selector(powered)] && [[manager valueForKey:@"powered"] boolValue];
        if (!on) return @"off";
        NSMutableArray *names = [NSMutableArray array];
        if ([manager respondsToSelector:@selector(connectedDevices)]) {
            for (id device in [manager valueForKey:@"connectedDevices"]) {
                id name = [device respondsToSelector:@selector(name)] ? [device valueForKey:@"name"] : nil;
                if ([name isKindOfClass:NSString.class]) [names addObject:name];
            }
        }
        return names.count ? [NSString stringWithFormat:@"on, connected to %@", [names componentsJoinedByString:@", "]] : @"on, nothing connected";
    } @catch (NSException *e) {
        return @"unknown";
    }
}

// Whether the Wi-Fi interface has an address. Wireless CarPlay runs over the
// car's own Wi-Fi network, so this shows if the phone ever joined it.
static NSString *CPWiFiState(void) {
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) return @"unknown";
    BOOL up = NO, v4 = NO, v6 = NO;
    for (struct ifaddrs *i = list; i; i = i->ifa_next) {
        if (!i->ifa_name || strcmp(i->ifa_name, "en0") != 0) continue;
        if (i->ifa_flags & IFF_UP) up = YES;
        if (!i->ifa_addr) continue;
        if (i->ifa_addr->sa_family == AF_INET) v4 = YES;
        if (i->ifa_addr->sa_family == AF_INET6) v6 = YES;
    }
    freeifaddrs(list);
    if (!up) return @"off";
    if (v4) return @"on, joined a network";
    return v6 ? @"on, link only, no network joined" : @"on, no address";
}

static NSString *CPHookLine(const char *process) {
    uint64_t state = CPReadLoaded(process);
    if (state == 0) return [NSString stringWithFormat:@"%-14s not loaded", process];
    uint64_t flags = state & 0xff;
    NSDate *when = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)(state >> 8)];
    NSMutableArray *parts = [NSMutableArray array];
    if (flags & CPHookSpringBoard)       [parts addObject:@"controller"];
    if (flags & CPHookCarPlayAllowedFn)  [parts addObject:@"CRIsCarPlayAllowed"];
    if (flags & CPHookPreferencesClass)  [parts addObject:@"CRCarPlayPreferences"];
    if (flags & CPHookServiceAgentClass) [parts addObject:@"CRCarKitServiceAgent"];
    if (flags & CPHookAgentCaptured)     [parts addObject:@"agent"];
    if (flags & CPHookSessionWatcher)    [parts addObject:@"session watcher"];
    if (flags & CPHookCarCallbacks)      [parts addObject:@"car callbacks"];
    return [NSString stringWithFormat:@"%-14s loaded %@ [%@]", process,
            [CPDateFormatter() stringFromDate:when], parts.count ? [parts componentsJoinedByString:@", "] : @"no hooks"];
}

// Crash reports from the last week for the processes CarPause touches.
static NSArray<NSString *> *CPRecentCrashPaths(void) {
    NSString *dir = @"/var/mobile/Library/Logs/CrashReporter";
    NSArray *prefixes = @[@"SpringBoard", @"carkitd", @"bluetoothd", @"iaptransportd", @"Preferences", @"CarPlay", @"mediaserverd"];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-7 * 86400];
    NSMutableArray<NSDictionary *> *found = [NSMutableArray array];
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
        if (![name hasSuffix:@".ips"]) continue;
        BOOL relevant = NO;
        for (NSString *prefix in prefixes) {
            if ([name hasPrefix:[prefix stringByAppendingString:@"-"]] || [name hasPrefix:[prefix stringByAppendingString:@"."]]) relevant = YES;
        }
        if (!relevant) continue;
        NSString *path = [dir stringByAppendingPathComponent:name];
        NSDate *date = [fm attributesOfItemAtPath:path error:nil].fileModificationDate;
        if (date && [date compare:cutoff] == NSOrderedDescending) [found addObject:@{@"path": path, @"date": date}];
    }
    [found sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [b[@"date"] compare:a[@"date"]]; }];
    NSMutableArray *paths = [NSMutableArray array];
    for (NSDictionary *item in found) [paths addObject:item[@"path"]];
    return paths;
}

static NSString *CPListDirectory(NSString *dir, NSString *extension) {
    NSMutableArray *names = [NSMutableArray array];
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]) {
        if ([name.pathExtension isEqualToString:extension]) [names addObject:name.stringByDeletingPathExtension];
    }
    [names sortUsingSelector:@selector(caseInsensitiveCompare:)];
    return names.count ? [names componentsJoinedByString:@", "] : @"none";
}

- (NSString *)CP_report {
    NSFileManager *fm = NSFileManager.defaultManager;
    struct utsname info;
    uname(&info);
    UIDevice *device = UIDevice.currentDevice;
    device.batteryMonitoringEnabled = YES;

    struct timeval boot = {0};
    size_t bootSize = sizeof(boot);
    sysctlbyname("kern.boottime", &boot, &bootSize, NULL, 0);
    NSTimeInterval uptime = boot.tv_sec ? NSDate.date.timeIntervalSince1970 - boot.tv_sec : 0;
    NSDictionary *fsAttributes = [fm attributesOfFileSystemForPath:@"/var" error:nil];
    unsigned long long freeBytes = [fsAttributes[NSFileSystemFreeSize] unsignedLongLongValue];

    NSMutableString *r = [NSMutableString string];
    [r appendString:@"CarPause report\n"];
    [r appendFormat:@"Generated  %@\n", [CPDateFormatter() stringFromDate:NSDate.date]];

    [r appendString:@"\n== Device ==\n"];
    [r appendFormat:@"Model           %s\n", info.machine];
    [r appendFormat:@"iOS             %@ (%@)\n", device.systemVersion, CPSysctlString("kern.osversion")];
    [r appendFormat:@"Kernel          %s\n", info.release];
    [r appendFormat:@"Uptime          %@\n", CPDuration(uptime)];
    [r appendFormat:@"Locale          %@, %@\n", NSLocale.currentLocale.localeIdentifier, NSTimeZone.localTimeZone.name];
    [r appendFormat:@"Low Power Mode  %@\n", CPYesNo(NSProcessInfo.processInfo.lowPowerModeEnabled)];
    [r appendFormat:@"Battery         %.0f%%\n", device.batteryLevel < 0 ? -1 : device.batteryLevel * 100];
    [r appendFormat:@"Free space      %.1f GB\n", freeBytes / 1e9];

    [r appendString:@"\n== Jailbreak ==\n"];
    NSString *jbRoot = [fm destinationOfSymbolicLinkAtPath:@"/var/jb" error:nil] ?: ([fm fileExistsAtPath:@"/var/jb"] ? @"/var/jb" : @"missing");
    [r appendFormat:@"Root            %@\n", jbRoot];
    NSArray *packages = @[@"com.drahmedhesham.carpause", @"com.opa334.ccsupport", @"ellekit", @"preferenceloader",
                          @"mobilesubstrate", @"com.drahmedhesham.carhub", @"com.opa334.libsandy", @"com.opa334.dopamine"];
    NSDictionary *versions = CPPackageVersions(packages);
    for (NSString *package in packages) {
        [r appendFormat:@"%-30s %@\n", package.UTF8String, versions[package] ?: @"not installed"];
    }

    [r appendString:@"\n== CarPause ==\n"];
    [r appendFormat:@"Version         %s\n", CP_VERSION];
    [r appendFormat:@"Status          %@\n", [self CP_statusText]];
    [r appendFormat:@"Raw state       %llu\n", CPReadState()];
    [r appendFormat:@"Connected       %@\n", CPYesNo(CPIsConnected())];
    [r appendFormat:@"Car             %@\n", CPDisplayCar() ?: @"unknown"];
    [r appendFormat:@"Reconnecting    %@\n", CPYesNo(CPIsReconnecting())];
    [r appendFormat:@"Last reconnect  %@\n", CPDescribeReconnect(CPReadNamedState(kCPReconnectNotification))];
    [r appendFormat:@"Bluetooth       %@\n", CPBluetoothState()];
    [r appendFormat:@"Wi-Fi           %@\n", CPWiFiState()];
    CFPreferencesAppSynchronize(kCPPrefsDomain);
    NSArray *keys = CFBridgingRelease(CFPreferencesCopyKeyList(kCPPrefsDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost));
    if (keys.count) {
        NSDictionary *prefs = CFBridgingRelease(CFPreferencesCopyMultiple((__bridge CFArrayRef)keys, kCPPrefsDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost));
        for (NSString *key in [keys sortedArrayUsingSelector:@selector(compare:)]) {
            [r appendFormat:@"Pref %-10s %@\n", key.UTF8String, prefs[key]];
        }
    } else {
        [r appendString:@"Prefs           defaults\n"];
    }

    [r appendString:@"\n== Hooks ==\n"];
    for (NSString *process in @[@"SpringBoard", @"carkitd", @"bluetoothd", @"iaptransportd"]) {
        [r appendFormat:@"%@\n", CPHookLine(process.UTF8String)];
    }

    [r appendString:@"\n== Files ==\n"];
    NSDictionary *files = @{
        @"Tweak":           @"/var/jb/Library/MobileSubstrate/DynamicLibraries/CarPause.dylib",
        @"Filter":          @"/var/jb/Library/MobileSubstrate/DynamicLibraries/CarPause.plist",
        @"Control Center":  @"/var/jb/Library/ControlCenter/Bundles/CarPauseModule.bundle/CarPauseModule",
        @"Settings":        @"/var/jb/Library/PreferenceBundles/CarPausePrefs.bundle/CarPausePrefs",
        @"Settings entry":  @"/var/jb/Library/PreferenceLoader/Preferences/CarPause.plist",
    };
    for (NSString *label in [files.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        [r appendFormat:@"%-15s %@\n", label.UTF8String, [fm fileExistsAtPath:files[label]] ? @"ok" : @"MISSING"];
    }

    [r appendString:@"\n== Other tweaks ==\n"];
    [r appendFormat:@"%@\n", CPListDirectory(@"/var/jb/Library/MobileSubstrate/DynamicLibraries", @"dylib")];
    [r appendString:@"\n== Control Center modules ==\n"];
    [r appendFormat:@"%@\n", CPListDirectory(@"/var/jb/Library/ControlCenter/Bundles", @"bundle")];

    [r appendString:@"\n== Recent crashes (7 days) ==\n"];
    NSArray *crashes = CPRecentCrashPaths();
    if (!crashes.count) [r appendString:@"none\n"];
    for (NSString *path in crashes) [r appendFormat:@"%@\n", path.lastPathComponent];

    [r appendString:@"\n== Event log (latest) ==\n"];
    NSString *log = [NSString stringWithContentsOfFile:kCPEventLogPath encoding:NSUTF8StringEncoding error:nil];
    NSArray *lines = [log componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
    lines = [lines filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]];
    if (!lines.count) [r appendString:@"empty\n"];
    NSUInteger start = lines.count > 40 ? lines.count - 40 : 0;
    for (NSUInteger i = start; i < lines.count; i++) [r appendFormat:@"%@\n", lines[i]];

    return r;
}

- (void)emailDeveloper {
    NSString *subject = [NSString stringWithFormat:@"CarPause %s", CP_VERSION];
    NSString *report = [self CP_report];

    if ([MFMailComposeViewController canSendMail]) {
        MFMailComposeViewController *mail = [MFMailComposeViewController new];
        mail.mailComposeDelegate = self;
        [mail setToRecipients:@[kCPEmail]];
        [mail setSubject:subject];
        [mail setMessageBody:@"\n\n\nThe CarPause report is attached." isHTML:NO];
        [mail addAttachmentData:[report dataUsingEncoding:NSUTF8StringEncoding] mimeType:@"text/plain" fileName:@"CarPause Report.txt"];

        NSData *log = [NSData dataWithContentsOfFile:kCPEventLogPath];
        if (log.length) [mail addAttachmentData:log mimeType:@"text/plain" fileName:@"CarPause Events.txt"];

        NSArray *crashes = CPRecentCrashPaths();
        for (NSUInteger i = 0; i < MIN(crashes.count, (NSUInteger)5); i++) {
            NSData *data = [NSData dataWithContentsOfFile:crashes[i]];
            if (data.length) [mail addAttachmentData:data mimeType:@"text/plain" fileName:[crashes[i] lastPathComponent]];
        }
        [self presentViewController:mail animated:YES completion:nil];
        return;
    }

    // No Mail account: hand off to another mail app with the report in the body.
    NSString *body = [NSString stringWithFormat:@"\n\n\n%@", report.length > 6000 ? [report substringToIndex:6000] : report];
    NSURLComponents *components = [NSURLComponents componentsWithString:[@"mailto:" stringByAppendingString:kCPEmail]];
    components.queryItems = @[[NSURLQueryItem queryItemWithName:@"subject" value:subject],
                              [NSURLQueryItem queryItemWithName:@"body" value:body]];
    [UIApplication.sharedApplication openURL:components.URL options:@{} completionHandler:nil];
}

- (void)mailComposeController:(MFMailComposeViewController *)controller didFinishWithResult:(MFMailComposeResult)result error:(NSError *)error {
    [controller dismissViewControllerAnimated:YES completion:nil];
}

@end
