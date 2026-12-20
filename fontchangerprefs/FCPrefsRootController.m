/*
 * FontChanger - Settings page (PreferenceLoader bundle).
 *
 * Contains:
 *   - Export Log report builder (crash reports, conflict scan, font checks, tweak event log)
 *   - FCPrefsRootController : main page (enable switch, font selection, Safe Mode, import, respring, ...)
 *   - FCFontListController  : list of installed fonts for one weight (Regular, Bold, ...)
 *   - FCBlacklistController : per-app switches for apps that must keep their original font
 *
 * Settings and the tweak communicate through the plist at PREFS_PATH and the Darwin notification
 * NOTIF_NAME. See Tweak.x for the full list of preference keys.
 */

#import "FCPrefsRootController.h"
#import <UIKit/UIKit.h>
#import <spawn.h>
#import <sys/wait.h>
#import <objc/runtime.h>
#import <notify.h>
#import <CoreText/CoreText.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <sys/utsname.h>

// jbroot(): maps a path into the jailbreak root of the scheme the package was built for.
//   roothide : <roothide.h> resolves the random jbroot at runtime        (FC_ROOTHIDE, set in Makefile)
//   rootless : "/var/jb" + path   (THEOS_PACKAGE_INSTALL_PREFIX, set by Theos)
//   rootful  : path unchanged     (THEOS_PACKAGE_INSTALL_PREFIX is empty)
#if defined(FC_ROOTHIDE)
#import <roothide.h>
#elif defined(THEOS_PACKAGE_INSTALL_PREFIX)
#define jbroot(path) ([@THEOS_PACKAGE_INSTALL_PREFIX stringByAppendingString:(path)])
#else
#define jbroot(path) (path)
#endif

extern char **environ;

// Runs a binary and waits for it. Returns YES only if it was found, started and exited with status 0.
static BOOL FCRun(NSString *path, NSArray<NSString *> *argv) {
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:path]) return NO;
    const char *args[argv.count + 2];
    args[0] = path.fileSystemRepresentation;
    for (NSUInteger i = 0; i < argv.count; i++) args[i + 1] = argv[i].UTF8String;
    args[argv.count + 1] = NULL;

    pid_t pid;
    if (posix_spawn(&pid, path.fileSystemRepresentation, NULL, NULL, (char *const *)args, environ) != 0) return NO;
    int status = 0;
    waitpid(pid, &status, 0);
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

// Paths and identifiers shared with the tweak (keep in sync with Tweak.x)
#define PREFS_PATH    @"/var/mobile/Library/Preferences/com.dedsec.fontchanger.plist"
#define FONTLIST_PATH @"/var/mobile/Library/Preferences/com.dedsec.fontchanger.fontlist.plist"
#define NOTIF_NAME    @"com.dedsec.fontchanger/reload"
#define FONTS_DIR     jbroot(@"/Library/FontChanger/Fonts/")
#define USER_FONTS_DIR @"/var/mobile/Documents/FontChanger/"
#define DEBUGLOG_PATH @"/var/mobile/Library/Preferences/com.dedsec.fontchanger.debug.log"

// Repository opened by the "Source Code" row on the About page. Change this to your own repository URL.
#define SOURCE_CODE_URL @"https://github.com/0xmanda/FontChanger-Tweak-IOS"

// Private UIKit API: icon of an installed app (format 0 = 29pt Settings size)
@interface UIImage (FCPrivate)
+ (UIImage *)_applicationIconImageForBundleIdentifier:(NSString *)bundleIdentifier format:(int)format scale:(CGFloat)scale;
@end

// PostScript names of every font inside a .ttf/.otf file
static NSArray<NSString *> *FCFontNamesInFile(NSString *path) {
    NSURL *url = [NSURL fileURLWithPath:path];
    CFErrorRef err = NULL;
    CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, &err);
    if (err) CFRelease(err); // already registered is fine

    NSMutableArray *names = [NSMutableArray new];
    CFArrayRef descs = CTFontManagerCreateFontDescriptorsFromURL((__bridge CFURLRef)url);
    if (descs) {
        for (CFIndex i = 0; i < CFArrayGetCount(descs); i++) {
            CTFontDescriptorRef d = (CTFontDescriptorRef)CFArrayGetValueAtIndex(descs, i);
            CFStringRef n = CTFontDescriptorCopyAttribute(d, kCTFontNameAttribute);
            if (n) { [names addObject:(__bridge_transfer NSString *)n]; }
        }
        CFRelease(descs);
    }
    return names;
}

// PostScript names of every font in the user font folder (fonts imported through Settings)
static NSArray<NSString *> *FCImportedFontNames(void) {
    NSMutableArray *all = [NSMutableArray new];
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:USER_FONTS_DIR error:nil];
    for (NSString *file in files) {
        NSString *ext = file.pathExtension.lowercaseString;
        if (![ext isEqualToString:@"ttf"] && ![ext isEqualToString:@"otf"]) continue;
        [all addObjectsFromArray:FCFontNamesInFile([USER_FONTS_DIR stringByAppendingPathComponent:file])];
    }
    return all;
}


// ============================================================
// Debug report builder (Export Log)
// ============================================================

static __weak UIDocumentPickerViewController *gExportPicker = nil; // distinguishes the Export Log picker from the font import picker

// Pads a label to 8 characters so the report columns line up
static NSString *FCPad(NSString *s) { return [s stringByPaddingToLength:8 withString:@" " startingAtIndex:0]; }

// "yyyy-MM-dd HH:mm:ss" in local time
static NSString *FCTimeString(NSDate *d) {
    NSDateFormatter *df = [NSDateFormatter new];
    df.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    return [df stringFromDate:d];
}

// Crash reports from the last 7 days that involve SpringBoard or FontChanger
static void FCAppendCrashSection(NSMutableString *out, NSDictionary *prefs) {
    [out appendString:@"\n===== 1. CRASH =====\n"];
    [out appendFormat:@"SpringBoard launch counter : %ld (a SpringBoard restart within 30s turns Safe Mode on at once)\n", (long)[prefs[@"launchCount"] integerValue]];
    [out appendFormat:@"Safe Mode                  : %@\n", [prefs[@"safeMode"] boolValue] ? @"ON" : @"OFF"];
    [out appendFormat:@"Safe Mode turned on automatically: %@\n", [prefs[@"safeModeAuto"] boolValue] ? [NSString stringWithFormat:@"YES (reason: %@)", prefs[@"safeModeReason"] ?: @"crash"] : @"no"];
    if ([prefs[@"conflictNames"] length]) [out appendFormat:@"Conflicting font tweak(s)    : %@\n", prefs[@"conflictNames"]];

    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *dirs = @[@"/var/mobile/Library/Logs/CrashReporter", @"/private/var/mobile/Library/Logs/CrashReporter"];
    NSMutableSet *seen = [NSMutableSet new];
    NSUInteger found = 0;
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-7 * 24 * 3600];

    // Collect candidates first, newest first, so the useful reports are not buried
    NSMutableArray<NSDictionary *> *cands = [NSMutableArray new];
    for (NSString *dir in dirs) {
        for (NSString *file in [fm contentsOfDirectoryAtPath:dir error:nil]) {
            NSString *ext = file.pathExtension.lowercaseString;
            if (![ext isEqualToString:@"ips"] && ![ext isEqualToString:@"crash"] && ![ext isEqualToString:@"synced"]) continue;
            if ([seen containsObject:file]) continue;
            [seen addObject:file];
            NSString *path = [dir stringByAppendingPathComponent:file];
            NSDate *mod = [fm attributesOfItemAtPath:path error:nil][NSFileModificationDate];
            if (!mod || [mod compare:cutoff] == NSOrderedAscending) continue;
            [cands addObject:@{@"file": file, @"path": path, @"mod": mod}];
        }
    }
    [cands sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [b[@"mod"] compare:a[@"mod"]]; }];

    [out appendString:@"\nCrash / hang reports (last 7 days, newest first) that involve SpringBoard or FontChanger.\n"];
    [out appendString:@"Memory (Jetsam) reports are only listed when FontChanger appears in them. App hangs (\"watchdog\") during the time a font was changed can also point to FontChanger.\n"];
    for (NSDictionary *c in cands) {
        if (found >= 15) { [out appendString:@"\n  ... older reports not shown\n"]; break; }
        NSString *file = c[@"file"]; NSDate *mod = c[@"mod"];
        NSData *data = [NSData dataWithContentsOfFile:c[@"path"] options:NSDataReadingMappedIfSafe error:nil];
        if (!data || data.length > 8 * 1024 * 1024) continue;
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!text) continue;

        BOOL isJetsam = [file hasPrefix:@"JetsamEvent"];
        BOOL isSB = [file hasPrefix:@"SpringBoard"] || [text rangeOfString:@"\"SpringBoard\""].location != NSNotFound;
        BOOL hasFC = [text rangeOfString:@"FontChanger" options:NSCaseInsensitiveSearch].location != NSNotFound;
        BOOL watchdog = [text rangeOfString:@"watchdog" options:NSCaseInsensitiveSearch].location != NSNotFound;
        if (isJetsam ? !hasFC : (!isSB && !hasFC && !watchdog)) continue;

        found++;
        [out appendFormat:@"\n- %@  (%@)\n", file, FCTimeString(mod)];
        [out appendFormat:@"  FontChanger involved: %@\n", hasFC ? @"YES - FontChanger appears in this report" : @"no"];
        NSUInteger shown = 0;
        for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
            NSString *l = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            BOOL key = [l rangeOfString:@"Exception Type" options:NSCaseInsensitiveSearch].location != NSNotFound
                    || [l rangeOfString:@"\"exception\"" options:NSCaseInsensitiveSearch].location != NSNotFound
                    || [l rangeOfString:@"Termination Reason" options:NSCaseInsensitiveSearch].location != NSNotFound
                    || [l rangeOfString:@"\"termination\"" options:NSCaseInsensitiveSearch].location != NSNotFound
                    || [l rangeOfString:@"FontChanger" options:NSCaseInsensitiveSearch].location != NSNotFound;
            if (!key) continue;
            if (l.length > 400) l = [l substringToIndex:400];
            [out appendFormat:@"  %@\n", l];
            if (++shown >= 8) break;
        }
    }
    if (!found) [out appendString:@"  (none found)\n"];
}

// Other tweaks that may change fonts too
// Section 2: lists every installed tweak and flags the ones whose name suggests they change fonts or
// text styling, because two tweaks hooking the same UIKit methods can conflict.
static void FCAppendConflictSection(NSMutableString *out) {
    [out appendString:@"\n===== 2. CONFLICT =====\n"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *dirs = @[
        jbroot(@"/Library/MobileSubstrate/DynamicLibraries"),
        jbroot(@"/usr/lib/TweakInject"),
        @"/var/jb/Library/MobileSubstrate/DynamicLibraries",
        @"/Library/MobileSubstrate/DynamicLibraries",
    ];
    NSArray *keywords = @[@"font", @"typeface", @"typography", @"kaligraphy", @"byta", @"fontcr", @"textstyle", @"liquidass", @"ios26", @"ios27", @"glass"];

    NSMutableOrderedSet *all = [NSMutableOrderedSet new];
    NSMutableOrderedSet *suspects = [NSMutableOrderedSet new];
    NSMutableOrderedSet *compatible = [NSMutableOrderedSet new]; // emoji font tweaks work next to FontChanger
    NSString *usedDir = nil;
    for (NSString *dir in dirs) {
        NSArray *files = [fm contentsOfDirectoryAtPath:dir error:nil];
        if (!files.count) continue;
        if (!usedDir) usedDir = dir;
        for (NSString *f in files) {
            if (![f.pathExtension.lowercaseString isEqualToString:@"dylib"]) continue;
            NSString *base = f.stringByDeletingPathExtension;
            [all addObject:base];
            if ([base rangeOfString:@"emoji" options:NSCaseInsensitiveSearch].location != NSNotFound) { [compatible addObject:base]; continue; }
            for (NSString *k in keywords) {
                if ([base rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound &&
                    [base rangeOfString:@"FontChanger" options:NSCaseInsensitiveSearch].location == NSNotFound) {
                    [suspects addObject:base]; break;
                }
            }
        }
    }
    [out appendFormat:@"Tweak folder scanned: %@\n", usedDir ?: @"(not found)"];
    [out appendFormat:@"Total tweaks installed: %lu\n", (unsigned long)all.count];
    [out appendString:@"\nTweaks that may also change fonts or text styling (possible conflict):\n"];
    if (suspects.count) {
        for (NSString *s in suspects) [out appendFormat:@"  - %@\n", s];
        [out appendString:@"  Tip: disable these one by one, respring and test to find the conflict.\n"];
    } else {
        [out appendString:@"  (none detected)\n"];
    }
    if (compatible.count) {
        [out appendString:@"\nCompatible emoji font tweaks (not a conflict, FontChanger never replaces emoji fonts):\n"];
        for (NSString *s in compatible) [out appendFormat:@"  - %@\n", s];
    }
    [out appendString:@"\nAll installed tweaks:\n"];
    for (NSString *s in all) [out appendFormat:@"  %@\n", s];
}

// Checks every selected font and every imported file
static void FCAppendFontSection(NSMutableString *out, NSDictionary *prefs) {
    [out appendString:@"\n===== 3. FONT NOT LOADED =====\n"];
    NSFileManager *fm = [NSFileManager defaultManager];

    [out appendString:@"Why the font may not change after a respring:\n"];
    BOOL enabledNow = prefs[@"enabled"] ? [prefs[@"enabled"] boolValue] : YES;
    BOOL anyReason = NO;
    if (!enabledNow) { [out appendString:@"  ! FontChanger is switched OFF.\n"]; anyReason = YES; }
    if ([prefs[@"safeMode"] boolValue]) {
        [out appendFormat:@"  ! Safe Mode is ON%@: SpringBoard and system apps keep the original font. Turn it off in Actions and respring.\n",
            [prefs[@"safeModeAuto"] boolValue] ? [NSString stringWithFormat:@" (turned on automatically: %@)", prefs[@"safeModeReason"] ?: @"crash"] : @""];
        anyReason = YES;
    }
    if (![prefs[@"fontRegular"] length]) { [out appendString:@"  ! No Regular font is selected. The tweak only works once a Regular font is chosen.\n"]; anyReason = YES; }
    if (!anyReason) [out appendString:@"  (no settings problem found - see the font checks below)\n"];
    [out appendString:@"\n"];

    [out appendString:@"Font files:\n"];
    for (NSString *dir in @[FONTS_DIR, USER_FONTS_DIR]) {
        NSArray *files = [fm contentsOfDirectoryAtPath:dir error:nil];
        [out appendFormat:@"  %@  (%@)\n", dir, files ? @"folder exists" : @"folder MISSING or unreadable"];
        for (NSString *f in files) {
            NSString *ext = f.pathExtension.lowercaseString;
            if (![ext isEqualToString:@"ttf"] && ![ext isEqualToString:@"otf"]) continue;
            NSArray *names = FCFontNamesInFile([dir stringByAppendingPathComponent:f]);
            if (names.count) {
                [out appendFormat:@"    OK       %@  ->  %@\n", f, [names componentsJoinedByString:@", "]];
            } else {
                [out appendFormat:@"    INVALID  %@  (file is corrupt, empty or not a real font)\n", f];
            }
        }
    }

    [out appendString:@"\nSelected fonts:\n"];
    NSString *regular = prefs[@"fontRegular"];
    NSArray *rows = @[ @[@"Regular", @"fontRegular", @""], @[@"Bold", @"fontBold", @"-Bold"],
                       @[@"Italic", @"fontItalic", @"-Italic"], @[@"Medium", @"fontMedium", @"-Medium"],
                       @[@"Heavy", @"fontHeavy", @"-Heavy"], @[@"Light", @"fontLight", @"-Light"] ];
    NSUInteger problems = 0;
    for (NSArray *r in rows) {
        NSString *name = prefs[r[1]];
        BOOL derived = NO;
        if (!name.length && regular.length && [r[2] length]) { name = [regular stringByAppendingString:r[2]]; derived = YES; }
        if (!name.length) { [out appendFormat:@"  %@ : (not set - system font is used)\n", FCPad(r[0])]; continue; }
        BOOL ok = [UIFont fontWithName:name size:12.0] != nil;
        if (!ok) problems++;
        [out appendFormat:@"  %@ : %@%@  ->  %@\n", FCPad(r[0]), name, derived ? @" (derived from Regular)" : @"",
            ok ? @"LOADED" : (derived ? @"NOT LOADED (this derived name does not exist in your font; pick it manually)" : @"NOT LOADED (file missing or wrong PostScript name)")];
    }
    [out appendFormat:@"\nResult: %lu selected font(s) not loaded.\n", (unsigned long)problems];
}

// Builds the complete text report: device info, sections 1-3, then the tweak event log.
static NSString *FCBuildReport(void) {
    NSMutableString *out = [NSMutableString new];
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:PREFS_PATH] ?: @{};

    struct utsname u; uname(&u);
    [out appendString:@"FontChanger Debug Log\n"];
    [out appendFormat:@"Generated : %@\n", FCTimeString([NSDate date])];
    [out appendFormat:@"Device    : %s\n", u.machine];
    [out appendFormat:@"iOS       : %@\n", [UIDevice currentDevice].systemVersion];
    [out appendFormat:@"Tweak     : FontChanger 1.0.0\n"];
    [out appendFormat:@"Enabled   : %@\n", (prefs[@"enabled"] ? [prefs[@"enabled"] boolValue] : YES) ? @"YES" : @"NO"];
    [out appendFormat:@"Blacklisted apps: %lu\n", (unsigned long)[prefs[@"blacklistedBundles"] count]];

    FCAppendCrashSection(out, prefs);
    FCAppendConflictSection(out);
    FCAppendFontSection(out, prefs);

    [out appendString:@"\n===== TWEAK EVENT LOG (written by SpringBoard) =====\n"];
    NSString *log = [NSString stringWithContentsOfFile:DEBUGLOG_PATH encoding:NSUTF8StringEncoding error:nil];
    if (log.length) {
        NSArray *lines = [log componentsSeparatedByString:@"\n"];
        NSUInteger start = lines.count > 200 ? lines.count - 200 : 0;
        [out appendString:[[lines subarrayWithRange:NSMakeRange(start, lines.count - start)] componentsJoinedByString:@"\n"]];
        [out appendString:@"\n"];
    } else {
        [out appendString:@"(empty - nothing has been logged yet; respring once and export again)\n"];
    }
    return out;
}

// ============================================================
// FCPrefsRootController — Main Settings Page
// ============================================================

@implementation FCPrefsRootController

// Loads Root.plist and sets the dynamic title of the Safe Mode button (On / Off / On automatically)
- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
        NSDictionary *sp = [NSDictionary dictionaryWithContentsOfFile:PREFS_PATH];
        BOOL safeOn = [sp[@"safeMode"] boolValue];
        BOOL safeAuto = [sp[@"safeModeAuto"] boolValue];
        for (PSSpecifier *s in _specifiers) {
            if (s->action == @selector(toggleSafeMode)) {
                s.name = safeOn ? (safeAuto ? [NSString stringWithFormat:@"Safe Mode: On (auto: %@)", sp[@"safeModeReason"] ?: @"crash"] : @"Safe Mode: On") : @"Safe Mode: Off";
            }
        }
    }
    return _specifiers;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.titleView = [self headerView];
}

- (UIView *)headerView {
    UILabel *label = [[UILabel alloc] init];
    label.text = @"🔤 FontChanger";
    label.font = [UIFont boldSystemFontOfSize:18];
    label.textAlignment = NSTextAlignmentCenter;
    [label sizeToFit];
    return label;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadSpecifiers]; // refresh the font names shown on the link cells
}

#pragma mark - Debugging

// Builds the report and offers it through the Files app (document picker in export mode)
- (void)exportLog {
    NSString *report = FCBuildReport();
    NSDateFormatter *df = [NSDateFormatter new];
    df.dateFormat = @"yyyyMMdd-HHmmss";
    NSString *name = [NSString stringWithFormat:@"FontChanger-Log-%@.txt", [df stringFromDate:[NSDate date]]];
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:name];

    NSError *err = nil;
    if (![report writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&err]) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Export Log"
            message:[NSString stringWithFormat:@"Could not create the log file: %@", err.localizedDescription ?: @"unknown error"]
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    // Opens the Files "Save" screen so the log can be stored anywhere (On My iPhone, iCloud Drive...)
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForExportingURLs:@[[NSURL fileURLWithPath:path]] asCopy:YES];
    picker.delegate = self;
    gExportPicker = picker;
    [self presentViewController:picker animated:YES completion:nil];
}

#pragma mark - Source code

// Opens SOURCE_CODE_URL in the default browser
- (void)openSourceCode {
    NSURL *url = [NSURL URLWithString:SOURCE_CODE_URL];
    if (!url) return;
    [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
}

#pragma mark - Import fonts

// Lets the user pick .ttf / .otf files from the Files app; they are copied into USER_FONTS_DIR
- (void)importFont {
    NSMutableArray<UTType *> *types = [NSMutableArray new];
    for (NSString *ident in @[@"public.truetype-ttf-font", @"public.opentype-font", @"public.truetype-font"]) {
        UTType *t = [UTType typeWithIdentifier:ident];
        if (t) [types addObject:t];
    }
    UTType *ttf = [UTType typeWithFilenameExtension:@"ttf"];
    UTType *otf = [UTType typeWithFilenameExtension:@"otf"];
    if (ttf) [types addObject:ttf];
    if (otf) [types addObject:otf];
    if (types.count == 0) [types addObject:UTTypeData];

    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    if (controller == gExportPicker) { // Export Log finished: the file was saved, nothing to import
        gExportPicker = nil;
        UIAlertController *done = [UIAlertController alertControllerWithTitle:@"Export Log"
            message:@"The log was saved."
            preferredStyle:UIAlertControllerStyleAlert];
        [done addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:done animated:YES completion:nil];
        return;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:USER_FONTS_DIR withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0755} error:nil];
    [fm setAttributes:@{NSFilePosixPermissions: @0755} ofItemAtPath:USER_FONTS_DIR error:nil];

    NSUInteger imported = 0, failed = 0;
    for (NSURL *url in urls) {
        NSString *ext = url.pathExtension.lowercaseString;
        if (![ext isEqualToString:@"ttf"] && ![ext isEqualToString:@"otf"]) { failed++; continue; }

        NSString *dest = [USER_FONTS_DIR stringByAppendingPathComponent:url.lastPathComponent];
        [fm removeItemAtPath:dest error:nil];

        BOOL accessed = [url startAccessingSecurityScopedResource];
        NSError *err = nil;
        BOOL ok = [fm copyItemAtPath:url.path toPath:dest error:&err];
        if (accessed) [url stopAccessingSecurityScopedResource];
        if (ok) { // SpringBoard and apps must be able to read it, also right after a reboot
            [fm setAttributes:@{NSFilePosixPermissions: @0644, NSFileProtectionKey: NSFileProtectionNone} ofItemAtPath:dest error:nil];
        }

        if (!ok || FCFontNamesInFile(dest).count == 0) { // copy failed or not a valid font
            [fm removeItemAtPath:dest error:nil];
            failed++;
            continue;
        }
        imported++;
    }

    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.dedsec.fontchanger/reload"), NULL, NULL, YES);

    NSString *msg = imported
        ? [NSString stringWithFormat:@"Imported %lu font(s).%@ Respring to apply them system-wide.",
              (unsigned long)imported,
              failed ? [NSString stringWithFormat:@" %lu file(s) were skipped.", (unsigned long)failed] : @""]
        : @"No valid .ttf or .otf fonts were imported.";

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Import Font"
                                                                   message:msg
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Later" style:UIAlertActionStyleCancel handler:nil]];
    if (imported) {
        [alert addAction:[UIAlertAction actionWithTitle:@"Respring" style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *a) { [self performRespring]; }]];
    }
    [self presentViewController:alert animated:YES completion:nil];
}

// Asks for confirmation, then restarts SpringBoard
- (void)respring {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Respring"
        message:@"Are you sure you want to respring?"
        preferredStyle:UIAlertControllerStyleAlert];

    [alert addAction:[UIAlertAction
        actionWithTitle:@"Cancel"
        style:UIAlertActionStyleCancel
        handler:nil]];

    [alert addAction:[UIAlertAction
        actionWithTitle:@"Respring"
        style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) {
            [self performRespring];
        }]];

    [self presentViewController:alert animated:YES completion:nil];
}

// Turns Safe Mode on or off by hand (with confirmation) and respring. Clears the automatic-trigger state
// so the crash guard does not immediately switch it back.
- (void)toggleSafeMode {
    NSMutableDictionary *prefs = [NSMutableDictionary dictionaryWithContentsOfFile:PREFS_PATH] ?: [NSMutableDictionary new];
    BOOL turnOn = ![prefs[@"safeMode"] boolValue];

    NSString *msg = turnOn
        ? @"Fonts will only be applied to user-installed apps. SpringBoard and system apps keep their original fonts. Respring to apply."
        : @"Fonts will be applied everywhere again, including SpringBoard and system apps. Respring to apply.";

    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:turnOn ? @"Turn On Safe Mode" : @"Turn Off Safe Mode"
        message:msg
        preferredStyle:UIAlertControllerStyleAlert];

    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction
        actionWithTitle:turnOn ? @"Turn On & Respring" : @"Turn Off & Respring"
        style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) {
            NSMutableDictionary *p = [NSMutableDictionary dictionaryWithContentsOfFile:PREFS_PATH] ?: [NSMutableDictionary new];
            p[@"safeMode"] = @(turnOn);
            [p removeObjectForKey:@"safeModeAuto"];
            [p removeObjectForKey:@"safeModeReason"];
            [p removeObjectForKey:@"bootPending"];
            p[@"launchCount"] = @0; // reset crash counter so it does not re-trigger
            [p writeToFile:PREFS_PATH atomically:YES];
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                CFSTR("com.dedsec.fontchanger/reload"), NULL, NULL, YES);
            [self reloadSpecifiers];
            [self performRespring];
        }]];

    [self presentViewController:alert animated:YES completion:nil];
}

// Restarts SpringBoard. Tries sbreload first, then killall, through jbroot() paths (roothide has no fixed
// /usr/bin). The "respringRequested" timestamp tells the crash guard this restart is intentional.
- (void)performRespring {
    // Tell the tweak this respring is planned, so the crash guard does not count it as a crash
    NSMutableDictionary *flagPrefs = [NSMutableDictionary dictionaryWithContentsOfFile:PREFS_PATH] ?: [NSMutableDictionary new];
    flagPrefs[@"respringRequested"] = @([[NSDate date] timeIntervalSince1970]);
    [flagPrefs writeToFile:PREFS_PATH atomically:YES];
    // Give the Darwin notification and pending prefs writes a moment to land
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<NSArray *> *attempts = @[
            @[jbroot(@"/usr/bin/sbreload"), @[]],
            @[@"/var/jb/usr/bin/sbreload",  @[]],   // rootless fallback
            @[@"/usr/bin/sbreload",         @[]],   // rootful fallback
            @[jbroot(@"/usr/bin/killall"),  @[@"-9", @"SpringBoard"]],
            @[@"/var/jb/usr/bin/killall",   @[@"-9", @"SpringBoard"]],
            @[@"/usr/bin/killall",          @[@"-9", @"SpringBoard"]],
        ];
        for (NSArray *a in attempts) {
            if (FCRun(a[0], a[1])) return;
        }
        NSLog(@"[FontChanger] Respring failed: no working sbreload/killall found");
    });
}

// Deletes all FontChanger preferences after confirmation
- (void)resetPrefs {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Reset All Settings"
        message:@"This will reset FontChanger to default settings and respring. Continue?"
        preferredStyle:UIAlertControllerStyleAlert];

    [alert addAction:[UIAlertAction
        actionWithTitle:@"Cancel"
        style:UIAlertActionStyleCancel
        handler:nil]];

    [alert addAction:[UIAlertAction
        actionWithTitle:@"Reset"
        style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) {
            // Delete prefs file
            [[NSFileManager defaultManager] removeItemAtPath:PREFS_PATH error:nil];

            // Post notification to reload
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                CFSTR("com.dedsec.fontchanger/reload"),
                NULL, NULL, YES
            );

            // Reload specifiers
            [self reloadSpecifiers];

            // Respring
            [self performRespring];
        }]];

    [self presentViewController:alert animated:YES completion:nil];
}

// Preference read/write overrides: values are stored in PREFS_PATH and the tweak is notified of every change
- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:PREFS_PATH];
    if (!prefs) return [specifier propertyForKey:@"default"];
    id val = prefs[[specifier propertyForKey:@"key"]];
    return val ?: [specifier propertyForKey:@"default"];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSMutableDictionary *prefs = [NSMutableDictionary dictionaryWithContentsOfFile:PREFS_PATH] ?: [NSMutableDictionary new];
    NSString *key = [specifier propertyForKey:@"key"];
    if (value) {
        prefs[key] = value;
    } else {
        [prefs removeObjectForKey:key];
    }
    [prefs writeToFile:PREFS_PATH atomically:YES];

    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.dedsec.fontchanger/reload"),
        NULL, NULL, YES
    );
}

@end

// ============================================================
// FCFontListController — Font Picker List
// ============================================================

@implementation FCFontListController

// Which preference key this list edits (fontRegular, fontBold, ...)
- (NSString *)prefKey {
    return [self.specifier propertyForKey:@"key"];
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *specs = [NSMutableArray new];

        PSSpecifier *noneSpec = [PSSpecifier preferenceSpecifierNamed:@"Default (System Font)"
                                                              target:self
                                                                 set:NULL
                                                                 get:NULL
                                                              detail:Nil
                                                                cell:PSButtonCell
                                                                edit:Nil];
        [noneSpec setProperty:@"" forKey:@"fontName"];
        noneSpec->action = @selector(fontTapped:);
        [specs addObject:noneSpec];

        NSArray *fontList = [NSArray arrayWithContentsOfFile:FONTLIST_PATH];
        if (!fontList || fontList.count == 0) {
            NSMutableArray *allFonts = [NSMutableArray new];
            for (NSString *family in [UIFont familyNames]) {
                for (NSString *font in [UIFont fontNamesForFamilyName:family]) {
                    [allFonts addObject:font];
                }
            }
            [allFonts sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
            fontList = allFonts;
        }

        // Merge fonts imported from the Files app (they may not be in the tweak's list yet)
        NSMutableOrderedSet *merged = [NSMutableOrderedSet orderedSetWithArray:fontList];
        [merged addObjectsFromArray:FCImportedFontNames()];
        fontList = [[merged array] sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];

        NSString *currentGroup = @"";
        for (NSString *fontName in fontList) {
            if (fontName.length == 0) continue;
            NSString *firstLetter = [[fontName substringToIndex:1] uppercaseString];
            if (![firstLetter isEqualToString:currentGroup]) {
                currentGroup = firstLetter;
                [specs addObject:[PSSpecifier groupSpecifierWithName:firstLetter]];
            }
            PSSpecifier *spec = [PSSpecifier preferenceSpecifierNamed:fontName
                                                              target:self
                                                                 set:NULL
                                                                 get:NULL
                                                              detail:Nil
                                                                cell:PSButtonCell
                                                                edit:Nil];
            [spec setProperty:fontName forKey:@"fontName"];
            spec->action = @selector(fontTapped:);
            [specs addObject:spec];
        }
        _specifiers = specs;
    }
    return _specifiers;
}

// Stores the tapped font as the choice for this weight and notifies the tweak
- (void)fontTapped:(PSSpecifier *)specifier {
    NSString *fontName = [specifier propertyForKey:@"fontName"];
    NSString *key = [self prefKey];
    if (!key) return;

    NSMutableDictionary *prefs = [NSMutableDictionary dictionaryWithContentsOfFile:PREFS_PATH] ?: [NSMutableDictionary new];
    if (fontName.length) prefs[key] = fontName; else [prefs removeObjectForKey:key];
    [prefs writeToFile:PREFS_PATH atomically:YES];

    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.dedsec.fontchanger/reload"), NULL, NULL, YES);
    [self.navigationController popViewControllerAnimated:YES];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [super tableView:tableView cellForRowAtIndexPath:indexPath];
    PSSpecifier *spec = [self specifierAtIndexPath:indexPath];
    NSString *fontName = [spec propertyForKey:@"fontName"];

    if (fontName) {
        UIFont *previewFont = fontName.length ? [UIFont fontWithName:fontName size:16.0] : nil;
        if (previewFont) cell.textLabel.font = previewFont;

        NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:PREFS_PATH];
        NSString *current = prefs[[self prefKey] ?: @""] ?: @"";
        cell.accessoryType = [current isEqualToString:fontName] ? UITableViewCellAccessoryCheckmark
                                                                : UITableViewCellAccessoryNone;
    }
    return cell;
}

@end

// ============================================================
// FCBlacklistController — App Blacklist Manager
// ============================================================

@implementation FCBlacklistController

- (NSArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *specs = [NSMutableArray new];

        // Header
        PSSpecifier *header = [PSSpecifier groupSpecifierWithName:@"Select apps to exclude from FontChanger"];
        [specs addObject:header];

        // Get all installed apps
        NSArray *appProxies = [self installedApps];

        for (NSDictionary *app in appProxies) {
            NSString *bundleID = app[@"bundleID"];
            NSString *displayName = app[@"displayName"];

            if (!bundleID || !displayName) continue;

            PSSpecifier *spec = [PSSpecifier preferenceSpecifierNamed:displayName
                                                              target:self
                                                                 set:@selector(setBlacklistValue:specifier:)
                                                                 get:@selector(readBlacklistValue:)
                                                              detail:Nil
                                                                cell:PSSwitchCell
                                                                edit:Nil];
            [spec setProperty:bundleID forKey:@"bundleID"];
            [spec setProperty:@NO forKey:@"default"];

            // App icon next to the switch
            UIImage *icon = [UIImage _applicationIconImageForBundleIdentifier:bundleID
                                                                       format:0
                                                                        scale:[UIScreen mainScreen].scale];
            if (icon) [spec setProperty:icon forKey:@"iconImage"];
            [specs addObject:spec];
        }

        _specifiers = specs;
    }
    return _specifiers;
}

// Installed user apps (bundle id + name), used to build the blacklist rows with their icons
- (NSArray *)installedApps {
    NSMutableArray *apps = [NSMutableArray new];

    // Use LSApplicationWorkspace to get installed apps
    Class LSAppWorkspace = objc_getClass("LSApplicationWorkspace");
    if (!LSAppWorkspace) return apps;

    id workspace = [LSAppWorkspace performSelector:@selector(defaultWorkspace)];
    if (!workspace) return apps;

    NSArray *allApps = [workspace performSelector:@selector(allApplications)];
    if (!allApps) return apps;

    for (id proxy in allApps) {
        NSString *bundleID = [proxy performSelector:@selector(applicationIdentifier)];
        NSString *displayName = [proxy performSelector:@selector(localizedName)];

        if (!bundleID || !displayName) continue;

        // Skip system daemons and internal apps
        NSString *appType = nil;
        if ([proxy respondsToSelector:@selector(applicationType)]) {
            appType = [proxy performSelector:@selector(applicationType)];
        }

        // Only show user-facing apps
        if (appType && ![appType isEqualToString:@"User"] && ![appType isEqualToString:@"System"]) continue;

        [apps addObject:@{
            @"bundleID": bundleID,
            @"displayName": displayName
        }];
    }

    // Sort alphabetically by display name
    [apps sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"displayName"] localizedCaseInsensitiveCompare:b[@"displayName"]];
    }];

    return apps;
}

// A switch is ON when the app is in the blacklist (the app keeps its original fonts)
- (id)readBlacklistValue:(PSSpecifier *)specifier {
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:PREFS_PATH];
    NSArray *blacklisted = prefs[@"blacklistedBundles"] ?: @[];
    NSString *bundleID = [specifier propertyForKey:@"bundleID"];
    return @([blacklisted containsObject:bundleID]);
}

- (void)setBlacklistValue:(id)value specifier:(PSSpecifier *)specifier {
    NSMutableDictionary *prefs = [NSMutableDictionary dictionaryWithContentsOfFile:PREFS_PATH] ?: [NSMutableDictionary new];
    NSMutableArray *blacklisted = [prefs[@"blacklistedBundles"] mutableCopy] ?: [NSMutableArray new];
    NSString *bundleID = [specifier propertyForKey:@"bundleID"];

    if ([value boolValue]) {
        if (![blacklisted containsObject:bundleID]) {
            [blacklisted addObject:bundleID];
        }
    } else {
        [blacklisted removeObject:bundleID];
    }

    prefs[@"blacklistedBundles"] = blacklisted;
    [prefs writeToFile:PREFS_PATH atomically:YES];

    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.dedsec.fontchanger/reload"),
        NULL, NULL, YES
    );
}

@end
