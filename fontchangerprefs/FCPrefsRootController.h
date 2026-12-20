#import <UIKit/UIKit.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>

@interface FCPrefsRootController : PSListController <UIDocumentPickerDelegate>
- (void)respring;
- (void)toggleSafeMode;
- (void)exportLog;
- (void)resetPrefs;
- (void)importFont;
- (void)openSourceCode;
@end

@interface FCFontListController : PSListController
@end

@interface FCBlacklistController : PSListController
@end
