#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import "../shared/CPShared.h"

@interface CPRootListController : PSListController
@end

@implementation CPRootListController {
    int _stateToken;
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    __weak typeof(self) weakSelf = self;
    notify_register_dispatch(kCPStateNotification, &_stateToken, dispatch_get_main_queue(), ^(int token) {
        [weakSelf CP_updateToggleTitle];
    });
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self CP_updateToggleTitle];
}

- (void)dealloc {
    notify_cancel(_stateToken);
}

- (void)CP_updateToggleTitle {
    PSSpecifier *specifier = [self specifierForID:@"toggle"];
    if (!specifier) return;
    specifier.name = CPIsPaused() ? @"Resume CarPlay Now" : @"Pause CarPlay Now";
    [self reloadSpecifier:specifier animated:NO];
}

- (void)toggleNow {
    notify_post(kCPToggleNotification);
}

@end
