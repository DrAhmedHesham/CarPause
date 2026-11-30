#import <UIKit/UIKit.h>
#import <MessageUI/MessageUI.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <Preferences/PSTableCell.h>
#include <sys/utsname.h>
#include <sys/sysctl.h>
#import "../shared/CPShared.h"

#ifndef CP_VERSION
#define CP_VERSION "1.0"
#endif

static NSString *const kCPEmail = @"mail@drahmed.me";
static NSString *const kCPSourceURL = @"https://github.com/DrAhmedHesham/CarPause";

static UIColor *CPOrange(void) { return [UIColor colorWithRed:1.0 green:0.624 blue:0.039 alpha:1]; }
static UIColor *CPGreen(void)  { return [UIColor colorWithRed:0.188 green:0.82 blue:0.345 alpha:1]; }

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

#pragma mark - Header

@interface CPHeaderView : UIView
@end

@implementation CPHeaderView

- (instancetype)initWithBundle:(NSBundle *)bundle {
    if ((self = [super initWithFrame:CGRectMake(0, 0, 320, 196)])) {
        UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"header" inBundle:bundle compatibleWithTraitCollection:nil]];
        icon.translatesAutoresizingMaskIntoConstraints = NO;
        icon.layer.cornerRadius = 16;
        icon.layer.cornerCurve = kCACornerCurveContinuous;
        icon.clipsToBounds = YES;

        UILabel *title = [UILabel new];
        title.translatesAutoresizingMaskIntoConstraints = NO;
        title.text = @"CarPause";
        title.font = [UIFont systemFontOfSize:28 weight:UIFontWeightBold];
        title.textColor = UIColor.labelColor;

        UILabel *subtitle = [UILabel new];
        subtitle.translatesAutoresizingMaskIntoConstraints = NO;
        subtitle.text = @"Pause CarPlay with one tap.";
        subtitle.font = [UIFont systemFontOfSize:15];
        subtitle.textColor = UIColor.secondaryLabelColor;

        [self addSubview:icon];
        [self addSubview:title];
        [self addSubview:subtitle];
        [NSLayoutConstraint activateConstraints:@[
            [icon.topAnchor constraintEqualToAnchor:self.topAnchor constant:24],
            [icon.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [icon.widthAnchor constraintEqualToConstant:72],
            [icon.heightAnchor constraintEqualToConstant:72],
            [title.topAnchor constraintEqualToAnchor:icon.bottomAnchor constant:14],
            [title.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [subtitle.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:4],
            [subtitle.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        ]];
    }
    return self;
}

@end

#pragma mark - Controller

@interface CPRootListController : PSListController <MFMailComposeViewControllerDelegate>
@end

@implementation CPRootListController {
    int _stateToken;
    int _connectedToken;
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
    };
    for (PSSpecifier *specifier in _specifiers) {
        UIImage *icon = icons[specifier.identifier];
        if (icon) [specifier setProperty:icon forKey:@"iconImage"];
    }

    PSSpecifier *support = [self CP_specifier:@"supportGroup"];
    [support setProperty:[NSString stringWithFormat:@"Version %s", CP_VERSION] forKey:@"footerText"];
    [support setProperty:@1 forKey:@"footerAlignment"];

    [self CP_updateStatusSpecifiers];
}

- (PSSpecifier *)CP_specifier:(NSString *)identifier {
    for (PSSpecifier *specifier in _specifiers) {
        if ([specifier.identifier isEqualToString:identifier]) return specifier;
    }
    return nil;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.table.tableHeaderView = [[CPHeaderView alloc] initWithBundle:[NSBundle bundleForClass:self.class]];

    __weak typeof(self) weakSelf = self;
    notify_register_dispatch(kCPStateNotification, &_stateToken, dispatch_get_main_queue(), ^(int token) {
        [weakSelf CP_refreshStatus];
    });
    notify_register_dispatch(kCPConnectedNotification, &_connectedToken, dispatch_get_main_queue(), ^(int token) {
        [weakSelf CP_refreshStatus];
    });
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self CP_refreshStatus];
}

- (void)dealloc {
    notify_cancel(_stateToken);
    notify_cancel(_connectedToken);
}

#pragma mark Status

- (NSString *)CP_statusText {
    uint64_t state = CPReadState();
    if (CPStateIsPaused(state)) {
        if (state == UINT64_MAX) return @"Paused";
        NSDateFormatter *formatter = [NSDateFormatter new];
        formatter.timeStyle = NSDateFormatterShortStyle;
        formatter.dateStyle = NSDateFormatterNoStyle;
        NSDate *until = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)state];
        return [NSString stringWithFormat:@"Paused until %@", [formatter stringFromDate:until]];
    }
    return CPIsConnected() ? @"Connected" : @"Not Connected";
}

- (id)statusValue:(PSSpecifier *)specifier {
    return [self CP_statusText];
}

- (void)CP_updateStatusSpecifiers {
    BOOL paused = CPIsPaused();
    BOOL connected = CPIsConnected();
    PSSpecifier *toggle = [self CP_specifier:@"toggle"];
    toggle.name = paused ? @"Resume CarPlay" : @"Pause CarPlay";
    [toggle setProperty:@(paused || connected) forKey:@"enabled"];

}

- (void)CP_refreshStatus {
    if (!_specifiers) return;
    [self CP_updateStatusSpecifiers];
    [self reloadSpecifierID:@"status" animated:NO];
    [self reloadSpecifierID:@"toggle" animated:NO];
}

// A dot before the status value, in the color of the Control Center button.
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [super tableView:tableView cellForRowAtIndexPath:indexPath];
    PSSpecifier *specifier = [cell respondsToSelector:@selector(specifier)] ? ((PSTableCell *)cell).specifier : nil;
    NSString *identifier = specifier.identifier;

    if ([identifier isEqualToString:@"status"]) {
        UIColor *color = CPIsPaused() ? CPOrange() : (CPIsConnected() ? CPGreen() : UIColor.tertiaryLabelColor);
        UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 8, 8)];
        dot.backgroundColor = color;
        dot.layer.cornerRadius = 4;
        UIView *holder = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 8, 8)];
        [holder addSubview:dot];
        cell.accessoryView = holder;
    } else if ([identifier isEqualToString:@"reset"]) {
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
    if (!CPIsPaused() && !CPIsConnected()) return;
    notify_post(kCPToggleNotification);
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
