#import <UIKit/UIKit.h>
#import <MessageUI/MessageUI.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <Preferences/PSTableCell.h>
#include <sys/utsname.h>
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
        @"debug":  CPRowIcon(UIColor.systemGrayColor, CPSymbol(@"ladybug.fill"), 16),
        @"source": CPRowIcon([UIColor colorWithWhite:0.09 alpha:1], github, 17),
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

    PSSpecifier *group = [self CP_specifier:@"statusGroup"];
    NSString *footer = paused || connected ? nil : @"Connect to CarPlay to pause it.";
    if (footer) [group setProperty:footer forKey:@"footerText"];
    else [group removePropertyForKey:@"footerText"];
}

- (void)CP_refreshStatus {
    if (!_specifiers) return;
    [self CP_updateStatusSpecifiers];
    [self reloadSpecifierID:@"statusGroup" animated:NO];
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
    } else if ([@[@"email", @"debug", @"source"] containsObject:identifier]) {
        // Rows that leave the page read as regular rows, with a small arrow.
        cell.textLabel.textColor = UIColor.labelColor;
        UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightSemibold];
        NSString *symbol = [identifier isEqualToString:@"debug"] ? @"square.and.arrow.up" : @"arrow.up.right";
        UIImageView *arrow = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol withConfiguration:config]];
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

- (void)openSource {
    [UIApplication.sharedApplication openURL:[NSURL URLWithString:kCPSourceURL] options:@{} completionHandler:nil];
}

- (NSString *)CP_debugReport {
    struct utsname info;
    uname(&info);
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *(^yesNo)(BOOL) = ^(BOOL value) { return value ? @"yes" : @"no"; };
    NSString *(^installed)(NSString *) = ^(NSString *path) { return yesNo([fm fileExistsAtPath:path]); };

    CFPreferencesAppSynchronize(kCPPrefsDomain);
    id minutes = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("PauseMinutes"), kCPPrefsDomain));

    NSDateFormatter *iso = [NSDateFormatter new];
    iso.dateFormat = @"yyyy-MM-dd HH:mm:ss ZZZZZ";

    NSMutableString *report = [NSMutableString string];
    [report appendString:@"CarPause debug info\n\n"];
    [report appendFormat:@"Date: %@\n", [iso stringFromDate:NSDate.date]];
    [report appendFormat:@"CarPause: %s\n", CP_VERSION];
    [report appendFormat:@"Device: %s\n", info.machine];
    [report appendFormat:@"iOS: %@ (%s)\n", UIDevice.currentDevice.systemVersion, info.version];
    [report appendString:@"\n"];
    [report appendFormat:@"Status: %@\n", [self CP_statusText]];
    [report appendFormat:@"Raw state: %llu\n", CPReadState()];
    [report appendFormat:@"CarPlay connected: %@\n", yesNo(CPIsConnected())];
    [report appendFormat:@"Resume after: %@\n", minutes ? [NSString stringWithFormat:@"%@ min", minutes] : @"default"];
    [report appendString:@"\n"];
    [report appendFormat:@"Tweak installed: %@\n", installed(@"/var/jb/Library/MobileSubstrate/DynamicLibraries/CarPause.dylib")];
    [report appendFormat:@"Control Center module: %@\n", installed(@"/var/jb/Library/ControlCenter/Bundles/CarPauseModule.bundle")];
    [report appendFormat:@"CCSupport: %@\n", installed(@"/var/jb/Library/MobileSubstrate/DynamicLibraries/CCSupport.dylib")];
    [report appendFormat:@"ElleKit: %@\n", installed(@"/var/jb/usr/lib/ellekit/libellekit.dylib")];
    [report appendFormat:@"CarHub: %@\n", installed(@"/var/jb/Library/MobileSubstrate/DynamicLibraries/CSSystem.dylib")];
    return report;
}

- (NSURL *)CP_writeDebugReport {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"CarPause Debug Info.txt"];
    [[self CP_debugReport] writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    return [NSURL fileURLWithPath:path];
}

- (void)shareDebugInfo {
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[[self CP_writeDebugReport]] applicationActivities:nil];
    UIPopoverPresentationController *popover = share.popoverPresentationController;
    if (popover) {
        PSSpecifier *row = [self CP_specifier:@"debug"];
        NSIndexPath *indexPath = [self indexPathForSpecifier:row];
        UITableViewCell *cell = indexPath ? [self.table cellForRowAtIndexPath:indexPath] : nil;
        popover.sourceView = cell ?: self.view;
        popover.sourceRect = cell ? cell.bounds : CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    }
    [self presentViewController:share animated:YES completion:nil];
}

- (void)emailDeveloper {
    NSString *subject = [NSString stringWithFormat:@"CarPause %s", CP_VERSION];
    if ([MFMailComposeViewController canSendMail]) {
        MFMailComposeViewController *mail = [MFMailComposeViewController new];
        mail.mailComposeDelegate = self;
        [mail setToRecipients:@[kCPEmail]];
        [mail setSubject:subject];
        NSData *report = [[self CP_debugReport] dataUsingEncoding:NSUTF8StringEncoding];
        [mail addAttachmentData:report mimeType:@"text/plain" fileName:@"CarPause Debug Info.txt"];
        [self presentViewController:mail animated:YES completion:nil];
        return;
    }
    // No Mail account set up: hand off to whatever mail app is installed.
    NSURLComponents *components = [NSURLComponents componentsWithString:[@"mailto:" stringByAppendingString:kCPEmail]];
    components.queryItems = @[[NSURLQueryItem queryItemWithName:@"subject" value:subject]];
    [UIApplication.sharedApplication openURL:components.URL options:@{} completionHandler:nil];
}

- (void)mailComposeController:(MFMailComposeViewController *)controller didFinishWithResult:(MFMailComposeResult)result error:(NSError *)error {
    [controller dismissViewControllerAnimated:YES completion:nil];
}

@end
