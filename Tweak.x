/*
 * FontChanger - system-wide custom font replacement for jailbroken iOS (rootful / rootless / roothide, Theos).
 *
 * HOW IT WORKS
 *   The tweak is injected into every UIKit process (see FontChanger.plist). Inside each process it
 *   hooks the places where UIKit creates or assigns fonts (UIFont factory methods, UILabel/UITextField/
 *   UITextView -setFont:, navigation bar titles, attributed strings, ...) and swaps the system font for
 *   the font chosen in Settings > FontChanger.
 *
 * FONT SOURCES (.ttf / .otf)
 *   - <jbroot>/Library/FontChanger/Fonts/     fonts shipped with the package
 *   - /var/mobile/Documents/FontChanger/      fonts imported from the Settings page ("Import Font")
 *   Every file is registered with CoreText at launch (data based first, URL based as fallback).
 *
 * PREFERENCES   (/var/mobile/Library/Preferences/com.dedsec.fontchanger.plist)
 *   enabled              BOOL    master switch
 *   fontRegular/Bold/    string  PostScript names chosen by the user. A weight left empty is derived
 *   Italic/Medium/                from the Regular font (e.g. "MyFont" -> "MyFont-Bold") and silently
 *   Heavy/Light                   ignored when that derived font does not exist.
 *   blacklistedBundles   array   bundle identifiers that must keep their original fonts
 *   safeMode             BOOL    only user-installed apps are changed; no hooks in system processes
 *   safeModeAuto         BOOL    Safe Mode was switched on automatically (not by the user)
 *   safeModeReason       string  "crash", "hang" or "conflict" (why it was switched on automatically)
 *   conflictNames        string  other font tweaks detected at the last SpringBoard start
 *   conflictHandled      string  conflict list that already triggered Safe Mode (avoids re-triggering)
 *   bootPending          number  set at every SpringBoard start, cleared after 30 s of stable uptime
 *   launchCount          number  quick unplanned SpringBoard restarts in a row (diagnostics)
 *   respringRequested    number  timestamp written by Settings right before a planned respring
 *
 * SAFETY NETS (so a bad font or a conflicting tweak can never cause a respring loop)
 *   1. Crash guard : if SpringBoard dies within 30 s of starting and the respring was not requested from
 *                    Settings, Safe Mode is turned on immediately.
 *   2. Conflict    : if another font tweak is detected, Safe Mode is turned on once for that conflict.
 *   3. Hang watchdog: if the SpringBoard main thread is blocked for more than 10 s, the event is logged
 *                    together with the last hook that ran, and Safe Mode is turned on for the next start.
 *   4. Hooks are written to avoid layout loops (fonts are replaced when set, per-view budgets, recursion
 *                    guard, validated + cached font names).
 *
 * DEBUGGING
 *   SpringBoard appends events to com.dedsec.fontchanger.debug.log (max ~200 KB). Settings > FontChanger >
 *   Export Log combines it with crash reports and a conflict scan into one text report.
 *
 * Settings talks to the tweak with the Darwin notification "com.dedsec.fontchanger/reload".
 */

#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#import <dlfcn.h>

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

// Paths and identifiers shared with the Settings bundle (keep in sync with FCPrefsRootController.m)
#define PREFS_PATH     @"/var/mobile/Library/Preferences/com.dedsec.fontchanger.plist"
#define USER_FONTS_DIR @"/var/mobile/Documents/FontChanger/"
#define NOTIF_NAME     "com.dedsec.fontchanger/reload"
#define FONTLIST_PATH  @"/var/mobile/Library/Preferences/com.dedsec.fontchanger.fontlist.plist"
#define DEBUGLOG_PATH  @"/var/mobile/Library/Preferences/com.dedsec.fontchanger.debug.log"

// Directory of fonts installed by the package itself (inside the jbroot of the current scheme)
static NSString *FCFontsDir(void) { return jbroot(@"/Library/FontChanger/Fonts/"); }

// ---- State --------------------------------------------------------------
// gRegular/gBold/... always hold names that were checked with [UIFont fontWithName:] and are
// canonical (== font.fontName). A weight that cannot be resolved is nil, never a broken name.
static NSString *gRegular = nil, *gBold = nil, *gItalic = nil, *gHeavy = nil, *gMedium = nil, *gLight = nil;
static NSSet    *gOwnNames    = nil;   // every resolved custom name, used to skip fonts that are already ours
static NSSet    *gBlacklisted = nil;
static NSString *gBundleID    = nil;
// gEnabled: master switch. gSafeMode: Safe Mode on. gIsSystemProcess: not a user-installed app.
// gIsSpringBoard: this process is SpringBoard (the only process that writes the log / runs the guards).
static BOOL gEnabled = YES, gSafeMode = NO, gIsSystemProcess = NO, gIsSpringBoard = NO;
static NSMutableSet   *gRegisteredFonts = nil;
static NSMutableArray *gKeepAlive = nil;      // keeps font data / CGFonts alive after registration
static NSMutableDictionary *gFontCache = nil; // "name@size" -> UIFont (avoids repeated font lookups)
static const char *gLastHook = "none";        // breadcrumb for hang reports

// ---- Debug log ----------------------------------------------------------
// Written only by SpringBoard (apps are sandboxed). Read by Settings > FontChanger > Export Log.
static void FCLog(NSString *format, ...) NS_FORMAT_FUNCTION(1,2);
static void FCLog(NSString *format, ...) {
    if (!gIsSpringBoard) return;
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    static NSDateFormatter *df = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ df = [NSDateFormatter new]; df.dateFormat = @"yyyy-MM-dd HH:mm:ss"; });
    NSString *line;
    @synchronized (df) { line = [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], msg]; }

    @synchronized (DEBUGLOG_PATH) {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSDictionary *attr = [fm attributesOfItemAtPath:DEBUGLOG_PATH error:nil];
        if ([attr fileSize] > 200 * 1024) { // keep only the newest 100 KB so old events survive a respring loop
            NSData *all = [NSData dataWithContentsOfFile:DEBUGLOG_PATH];
            if (all.length > 100 * 1024) [[all subdataWithRange:NSMakeRange(all.length - 100 * 1024, 100 * 1024)] writeToFile:DEBUGLOG_PATH atomically:YES];
        }
        if (![fm fileExistsAtPath:DEBUGLOG_PATH]) [fm createFileAtPath:DEBUGLOG_PATH contents:nil attributes:nil];
        NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:DEBUGLOG_PATH];
        [h seekToEndOfFile];
        [h writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [h closeFile];
    }
}

// ---- Font registration --------------------------------------------------
// Registers one .ttf/.otf. Data based registration first (the file is read by this process, so it does not
// depend on the font daemon being allowed to read the file), URL based registration as fallback.
static BOOL registerFontFile(NSString *path) {
    NSString *file = path.lastPathComponent;
    NSError *readErr = nil;
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&readErr];
    if (data.length) {
        CGDataProviderRef prov = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
        CGFontRef cg = prov ? CGFontCreateWithDataProvider(prov) : NULL;
        if (prov) CGDataProviderRelease(prov);
        if (cg) {
            CFErrorRef err = NULL;
            BOOL ok = CTFontManagerRegisterGraphicsFont(cg, &err);
            NSString *ps = (__bridge_transfer NSString *)CGFontCopyPostScriptName(cg);
            if (ok || (ps && [UIFont fontWithName:ps size:12.0])) { // "already registered" also counts as available
                [gKeepAlive addObject:(__bridge id)cg];
                if (err) CFRelease(err);
                CGFontRelease(cg);
                FCLog(@"FONT REGISTERED: %@ -> %@ (from file data)", file, ps ?: @"?");
                return YES;
            }
            FCLog(@"FONT REGISTER FAILED (data): %@ (%@)", file, err ? [(__bridge NSError *)err localizedDescription] : @"unknown");
            if (err) CFRelease(err);
            CGFontRelease(cg);
        } else {
            FCLog(@"FONT REGISTER FAILED: %@ is not a valid font file (CGFont could not be created)", file);
        }
    } else {
        FCLog(@"FONT FILE UNREADABLE: %@ (%@)", path, readErr.localizedDescription ?: @"empty file");
    }

    CFErrorRef error = NULL;
    BOOL success = CTFontManagerRegisterFontsForURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], kCTFontManagerScopeProcess, &error);
    if (success) { FCLog(@"FONT REGISTERED: %@ (from URL)", file); return YES; }
    if (error) {
        FCLog(@"FONT REGISTER FAILED (url): %@ (%@)", file, [(__bridge NSError *)error localizedDescription]);
        CFRelease(error);
    }
    return NO;
}

// Returns how many font files could not be registered
static NSUInteger registerFontsInDirectory(NSString *directory) {
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:nil];
    NSUInteger failed = 0;
    for (NSString *file in files) {
        NSString *ext = file.pathExtension.lowercaseString;
        if (![ext isEqualToString:@"ttf"] && ![ext isEqualToString:@"otf"]) continue;
        NSString *fullPath = [directory stringByAppendingPathComponent:file];
        @synchronized (gRegisteredFonts) {
            if ([gRegisteredFonts containsObject:fullPath]) continue;
            if (registerFontFile(fullPath)) [gRegisteredFonts addObject:fullPath]; else failed++;
        }
    }
    return failed;
}

static NSUInteger registerAllFonts(void) {
    return registerFontsInDirectory(FCFontsDir()) + registerFontsInDirectory(USER_FONTS_DIR);
}

// ---- Preferences --------------------------------------------------------
// Checks that a font name exists and returns its canonical name, or nil (logging it when `label` is given).
static NSString *FCResolve(NSString *name, NSString *label) { // canonical name, or nil
    if (!name.length) return nil;
    UIFont *f = [UIFont fontWithName:name size:12.0];
    if (!f) {
        if (label) FCLog(@"FONT NOT LOADED: %@ font \"%@\" cannot be found (missing file, wrong PostScript name, or registration failed)", label, name);
        return nil;
    }
    return f.fontName;
}

// Reads the preferences file and rebuilds all global state. Called at launch and on every reload notification.
static void loadPrefs(void) {
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:PREFS_PATH] ?: @{};
    NSString *rReg = prefs[@"fontRegular"];
    NSString *(^pick)(NSString *, NSString *, NSString *) = ^NSString *(NSString *chosen, NSString *suffix, NSString *label) {
        if (chosen.length) return FCResolve(chosen, label);
        if (rReg.length) return FCResolve([rReg stringByAppendingString:suffix], nil); // derived, silent when missing
        return nil;
    };
    NSString *reg   = FCResolve(rReg, @"Regular");
    NSString *bold  = pick(prefs[@"fontBold"],   @"-Bold",   @"Bold");
    NSString *ital  = pick(prefs[@"fontItalic"], @"-Italic", @"Italic");
    NSString *heavy = pick(prefs[@"fontHeavy"],  @"-Heavy",  @"Heavy");
    NSString *med   = pick(prefs[@"fontMedium"], @"-Medium", @"Medium");
    NSString *light = pick(prefs[@"fontLight"],  @"-Light",  @"Light");

    NSMutableSet *own = [NSMutableSet new];
    for (NSString *n in @[reg ?: @"", bold ?: @"", ital ?: @"", heavy ?: @"", med ?: @"", light ?: @""]) if (n.length) [own addObject:n];
    NSArray *bl = prefs[@"blacklistedBundles"];

    @synchronized (gFontCache) { [gFontCache removeAllObjects]; }
    gEnabled  = prefs[@"enabled"] ? [prefs[@"enabled"] boolValue] : YES;
    gSafeMode = [prefs[@"safeMode"] boolValue];
    gRegular = reg; gBold = bold; gItalic = ital; gHeavy = heavy; gMedium = med; gLight = light;
    gOwnNames = own;
    gBlacklisted = bl ? [NSSet setWithArray:bl] : [NSSet set];
}

// Writes the effective configuration (after validation) to the debug log, plus hints about why the tweak may do nothing.
static void logEffectiveConfig(void) {
    FCLog(@"CONFIG: enabled=%d safeMode=%d regular=%@ bold=%@ italic=%@ medium=%@ heavy=%@ light=%@",
          gEnabled, gSafeMode, gRegular ?: @"(none)", gBold ?: @"(none)", gItalic ?: @"(none)",
          gMedium ?: @"(none)", gHeavy ?: @"(none)", gLight ?: @"(none)");
    if (!gEnabled) FCLog(@"NOTE: FontChanger is switched OFF - no font is changed");
    if (!gRegular) FCLog(@"NOTE: no usable Regular font - the tweak does nothing until a Regular font that loads is chosen");
    if (gSafeMode) FCLog(@"NOTE: Safe Mode is ON - SpringBoard and system apps keep their original fonts (only user-installed apps change)");
}

// Writes the list of every installed font name to FONTLIST_PATH; the Settings font picker reads it.
// Done on a background queue because enumerating all families is slow.
static void writeFontList(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSMutableArray *allFonts = [NSMutableArray new];
        for (NSString *familyName in [UIFont familyNames]) {
            for (NSString *fontName in [UIFont fontNamesForFamilyName:familyName]) [allFonts addObject:fontName];
        }
        [allFonts sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
        [allFonts writeToFile:FONTLIST_PATH atomically:YES];
    });
}

// ---- Crash guard --------------------------------------------------------
// If SpringBoard dies within 30s of starting (and the respring was not requested from Settings), or another
// font tweak is found, Safe Mode is switched on at once. Safe Mode installs no hooks at all in system processes.
static void enableSafeModeAuto(NSString *reason) {
    NSMutableDictionary *p = [NSMutableDictionary dictionaryWithContentsOfFile:PREFS_PATH] ?: [NSMutableDictionary new];
    p[@"safeMode"] = @YES;
    p[@"safeModeAuto"] = @YES;
    p[@"safeModeReason"] = reason ?: @"crash";
    [p writeToFile:PREFS_PATH atomically:YES];
}

// Tweaks that are known to work next to FontChanger and are never reported as a conflict.
// Emoji font tweaks (for example EmojiFontManager) only replace emoji glyphs. FontChanger never replaces
// emoji / color-glyph fonts (see isSymbolFont) and keeps its own font lookups recursion-safe, so both can
// hook UIKit at the same time.
static BOOL isCompatibleTweak(NSString *name) {
    NSString *low = name.lowercaseString;
    return [low containsString:@"emoji"];
}

// Looks for other tweaks that change fonts. Two checks:
//  1. dylib names in the tweak folder that contain "font" / "typeface" (other than FontChanger itself)
//  2. who owns UIFont's +systemFontOfSize: right now (before FontChanger hooks it): if the method no longer
//     lives in a system library, another tweak already replaced it.
static NSArray *detectConflicts(void) {
    NSMutableOrderedSet *found = [NSMutableOrderedSet new];
    NSString *dir = jbroot(@"/Library/MobileSubstrate/DynamicLibraries");
    for (NSString *f in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil]) {
        if (![f.pathExtension.lowercaseString isEqualToString:@"dylib"]) continue;
        NSString *base = f.stringByDeletingPathExtension;
        NSString *low = base.lowercaseString;
        if ([low containsString:@"fontchanger"] || isCompatibleTweak(base)) continue;
        if ([low containsString:@"font"] || [low containsString:@"typeface"]) [found addObject:base];
    }
    IMP imp = class_getMethodImplementation(object_getClass([UIFont class]), @selector(systemFontOfSize:));
    Dl_info info;
    if (imp && dladdr((const void *)imp, &info) && info.dli_fname) {
        NSString *img = [NSString stringWithUTF8String:info.dli_fname];
        if (![img hasPrefix:@"/System/"] && ![img hasPrefix:@"/usr/lib/"] && ![img.lowercaseString containsString:@"fontchanger"] && !isCompatibleTweak(img.lastPathComponent)) {
            [found addObject:[img.lastPathComponent stringByDeletingPathExtension]];
        }
    }
    return found.array;
}

static void crashGuard(void) {
    NSMutableDictionary *p = [NSMutableDictionary dictionaryWithContentsOfFile:PREFS_PATH] ?: [NSMutableDictionary new];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSTimeInterval requested = [p[@"respringRequested"] doubleValue];
    BOOL plannedRespring = requested > 0 && (now - requested) < 120;
    [p removeObjectForKey:@"respringRequested"];

    // "bootPending" is set at every start and removed after 30s of stable uptime. If it is still there at the
    // next start, the previous SpringBoard died (crash / hang / watchdog) within 30s of starting.
    BOOL diedEarly = p[@"bootPending"] != nil;
    NSInteger count = [p[@"launchCount"] integerValue];
    if (plannedRespring) {
        count = 0;
        FCLog(@"SpringBoard started after a planned respring from Settings (crash counter reset)");
    } else if (diedEarly) {
        count += 1;
        FCLog(@"SpringBoard started (previous start ended within 30s without a planned respring; quick restarts = %ld)", (long)count);
        if (![p[@"safeMode"] boolValue]) {
            p[@"safeMode"] = @YES;
            p[@"safeModeAuto"] = @YES;
            p[@"safeModeReason"] = @"crash";
            FCLog(@"CRASH: SpringBoard died within 30s of its last start - Safe Mode enabled immediately (no respring loop)");
        }
    } else {
        count = 0;
        FCLog(@"SpringBoard started (normal start)");
    }
    p[@"launchCount"] = @(count);

    // Conflict with another font tweak: switch Safe Mode on once for each new conflict.
    // If the user turns Safe Mode off again by hand, the same conflict does not switch it back on.
    NSString *sig = [detectConflicts() componentsJoinedByString:@", "];
    if (sig.length) {
        FCLog(@"CONFLICT: other font tweak(s) detected: %@", sig);
        if (![sig isEqualToString:(p[@"conflictHandled"] ?: @"")] && ![p[@"safeMode"] boolValue]) {
            p[@"safeMode"] = @YES;
            p[@"safeModeAuto"] = @YES;
            p[@"safeModeReason"] = @"conflict";
            FCLog(@"CONFLICT: Safe Mode enabled automatically because of: %@", sig);
        }
        p[@"conflictNames"] = sig;
    } else {
        [p removeObjectForKey:@"conflictNames"];
    }
    p[@"conflictHandled"] = sig;
    // A Safe Mode that was switched on automatically for a conflict that no longer exists (the other tweak was
    // removed, or is now known to be compatible) is switched off again.
    if (!sig.length && [p[@"safeModeAuto"] boolValue] && [p[@"safeModeReason"] isEqualToString:@"conflict"]) {
        [p removeObjectForKey:@"safeMode"];
        [p removeObjectForKey:@"safeModeAuto"];
        [p removeObjectForKey:@"safeModeReason"];
        FCLog(@"CONFLICT: no conflicting tweak found any more - automatic Safe Mode switched off");
    }

    p[@"bootPending"] = @(now);
    [p writeToFile:PREFS_PATH atomically:YES];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NSMutableDictionary *q = [NSMutableDictionary dictionaryWithContentsOfFile:PREFS_PATH] ?: [NSMutableDictionary new];
        q[@"launchCount"] = @0;
        [q removeObjectForKey:@"bootPending"];
        [q writeToFile:PREFS_PATH atomically:YES];
    });
}

// Hang watchdog (SpringBoard only): if the main thread is blocked for 10s+ the event is logged with the
// last hook that ran, and Safe Mode is switched on so the next start is safe.
static dispatch_source_t gWatchdog = nil;
static volatile NSTimeInterval gHeartbeat = 0;
static void startWatchdog(void) {
    gHeartbeat = [[NSDate date] timeIntervalSince1970];
    dispatch_queue_t q = dispatch_queue_create("com.dedsec.fontchanger.watchdog", DISPATCH_QUEUE_SERIAL);
    gWatchdog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(gWatchdog, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), 3 * NSEC_PER_SEC, NSEC_PER_SEC / 2);
    __block BOOL reported = NO;
    dispatch_source_set_event_handler(gWatchdog, ^{
        dispatch_async(dispatch_get_main_queue(), ^{ gHeartbeat = [[NSDate date] timeIntervalSince1970]; });
        NSTimeInterval stall = [[NSDate date] timeIntervalSince1970] - gHeartbeat;
        if (stall > 10 && !reported) {
            reported = YES;
            FCLog(@"HANG: SpringBoard main thread blocked for %.0fs (last FontChanger hook that ran: %s) - Safe Mode enabled automatically", stall, gLastHook);
            enableSafeModeAuto(@"hang");
        } else if (stall < 4) {
            reported = NO;
        }
    });
    dispatch_resume(gWatchdog);
}

// Darwin notification handler: Settings changed something (or imported a font file).
static void prefsChanged(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    registerAllFonts(); // picks up freshly imported fonts
    loadPrefs();
    if (gIsSpringBoard) {
        logEffectiveConfig();
        writeFontList();
    }
}

// ---- Helpers used by the hooks -----------------------------------------
// Single gate used by every hook: should fonts be replaced in this process right now?
static BOOL shouldApply(void) {
    if (!gEnabled || !gRegular) return NO;
    if (gSafeMode && gIsSystemProcess) return NO; // Safe Mode: only user-installed apps
    if (gBundleID && [gBlacklisted containsObject:gBundleID]) return NO;
    return YES;
}

// YES when the font is already one of the custom fonts (prevents replacing twice)
static BOOL isOurFont(UIFont *f) { return f && [gOwnNames containsObject:f.fontName]; }

// Icon / symbol / emoji / color-glyph fonts must keep their glyphs (never replaced)
static BOOL isSymbolFont(UIFont *f) {
    // Color glyph fonts (Apple Color Emoji and emoji fonts installed by tweaks such as EmojiFontManager)
    if (CTFontGetSymbolicTraits((__bridge CTFontRef)f) & kCTFontTraitColorGlyphs) return YES;
    NSString *n = f.fontName;
    for (NSString *k in @[@"Symbol", @"Emoji", @"Apple Color", @"Icon", @"Awesome", @"Glyph", @"Material", @"Ionicons", @"Feather"]) {
        if ([n rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    }
    return NO;
}

static __thread BOOL tInCustomFont = NO; // blocks recursion if font lookup ever calls a hooked method

// Returns the custom font at `size`, from cache when possible. nil if the font cannot be created.
static UIFont *customFont(NSString *name, CGFloat size) {
    if (!name || tInCustomFont) return nil;
    NSString *key = [NSString stringWithFormat:@"%@@%.2f", name, size];
    UIFont *f;
    @synchronized (gFontCache) { f = gFontCache[key]; }
    if (f) return f;
    tInCustomFont = YES;
    f = [UIFont fontWithName:name size:size];
    tInCustomFont = NO;
    if (f) @synchronized (gFontCache) { gFontCache[key] = f; }
    return f;
}

// Picks Bold / Italic / Regular according to the font's symbolic traits
static NSString *nameForTraits(UIFontDescriptorSymbolicTraits t) {
    if (t & UIFontDescriptorTraitBold)   return gBold ?: gRegular;
    if (t & UIFontDescriptorTraitItalic) return gItalic ?: gRegular;
    return gRegular;
}

// Maps a UIFontWeight (Light ... Heavy) to the matching custom font name, falling back to Regular
static NSString *fontNameForWeight(UIFontWeight w) {
    NSString *n;
    if (w >= UIFontWeightHeavy)         n = gHeavy ?: gBold;
    else if (w >= UIFontWeightSemibold) n = gBold;
    else if (w >= UIFontWeightMedium)   n = gMedium;
    else if (w >= UIFontWeightRegular)  n = gRegular;
    else                                n = gLight;
    return n ?: gRegular;
}

// The font that should be used instead of `orig` (or `orig` itself when nothing should change)
static UIFont *replacementFor(UIFont *orig) {
    if (![orig isKindOfClass:[UIFont class]] || isOurFont(orig) || isSymbolFont(orig) || !shouldApply()) return orig;
    UIFont *c = customFont(nameForTraits(orig.fontDescriptor.symbolicTraits), orig.pointSize);
    return c ?: orig;
}

// Each view gets a limited number of layout based corrections, so a view that keeps resetting
// its own font can never trap SpringBoard in a layout loop.
static const void *kFCCount = &kFCCount;
static BOOL budgetLeft(id obj, NSInteger limit) {
    NSInteger c = [objc_getAssociatedObject(obj, kFCCount) integerValue];
    if (c >= limit) return NO;
    objc_setAssociatedObject(obj, kFCCount, @(c + 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return YES;
}
static const void *kFCDone = &kFCDone;
static BOOL firstTime(id obj) { // YES only once per object
    if (objc_getAssociatedObject(obj, kFCDone)) return NO;
    objc_setAssociatedObject(obj, kFCDone, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return YES;
}

// Returns `attrs` with the font attribute replaced by the custom font (used for navigation bar titles)
static NSDictionary *fixedTitleAttrs(NSDictionary *attrs, NSString *name, CGFloat defSize) {
    if (!shouldApply() || !name) return attrs;
    UIFont *ex = attrs[NSFontAttributeName];
    if (isOurFont(ex)) return attrs;
    UIFont *f = customFont(name, ex ? ex.pointSize : defSize);
    if (!f) return attrs;
    NSMutableDictionary *m = attrs ? [attrs mutableCopy] : [NSMutableDictionary new];
    m[NSFontAttributeName] = f;
    return m;
}

// Dynamic Type support: maps a text style (headline, caption, ...) to the matching custom font descriptor
static UIFontDescriptor *descriptorForStyle(UIFontTextStyle style, UIFontDescriptor *orig) {
    if (!shouldApply() || !orig) return orig;
    CGFloat size = [orig pointSize];
    if (size <= 0) size = 17.0;
    NSString *name = gRegular;
    if ([style isEqualToString:UIFontTextStyleHeadline] || [style isEqualToString:UIFontTextStyleLargeTitle]) {
        name = gBold ?: gRegular;
    } else if ([style isEqualToString:UIFontTextStyleCaption1] || [style isEqualToString:UIFontTextStyleCaption2] || [style isEqualToString:UIFontTextStyleFootnote]) {
        name = gLight ?: gRegular;
    }
    UIFont *f = customFont(name, size);
    return f ? f.fontDescriptor : orig;
}

// ---- Hooks ---------------------------------------------------------------
// UIFont factory methods: every request for a system font is answered with the custom font.
%hook UIFont

+ (UIFont *)systemFontOfSize:(CGFloat)size {
    if (!shouldApply()) return %orig;
    return customFont(gRegular, size) ?: %orig;
}

+ (UIFont *)boldSystemFontOfSize:(CGFloat)size {
    if (!shouldApply()) return %orig;
    return customFont(gBold ?: gRegular, size) ?: %orig;
}

+ (UIFont *)italicSystemFontOfSize:(CGFloat)size {
    if (!shouldApply()) return %orig;
    return customFont(gItalic ?: gRegular, size) ?: %orig;
}

+ (UIFont *)systemFontOfSize:(CGFloat)size weight:(UIFontWeight)weight {
    if (!shouldApply()) return %orig;
    return customFont(fontNameForWeight(weight), size) ?: %orig;
}

+ (UIFont *)monospacedSystemFontOfSize:(CGFloat)size weight:(UIFontWeight)weight {
    if (!shouldApply()) return %orig;
    return customFont(fontNameForWeight(weight), size) ?: %orig;
}

+ (UIFont *)monospacedDigitSystemFontOfSize:(CGFloat)size weight:(UIFontWeight)weight {
    if (!shouldApply()) return %orig;
    return customFont(fontNameForWeight(weight), size) ?: %orig;
}

%end

// Dynamic Type descriptors (preferredFontForTextStyle: goes through here)
%hook UIFontDescriptor

+ (UIFontDescriptor *)preferredFontDescriptorWithTextStyle:(UIFontTextStyle)style {
    return descriptorForStyle(style, %orig);
}

+ (UIFontDescriptor *)preferredFontDescriptorWithTextStyle:(UIFontTextStyle)style compatibleWithTraitCollection:(UITraitCollection *)traitCollection {
    return descriptorForStyle(style, %orig);
}

%end

// Setters swap the font at the moment it is set: no layout pass involved, so no loops.
%hook UILabel

- (void)setFont:(UIFont *)font {
    gLastHook = "UILabel setFont:";
    %orig(replacementFor(font));
}

// Safety net for labels that never go through setFont:. Limited per label.
- (void)layoutSubviews {
    %orig;
    if (!shouldApply()) return;
    UIFont *cur = self.font;
    if (!cur || isOurFont(cur) || isSymbolFont(cur)) return;
    if (!budgetLeft(self, 6)) return;
    gLastHook = "UILabel layoutSubviews";
    UIFont *nf = replacementFor(cur);
    if (nf != cur) self.font = nf;
}

%end

%hook UITextField

- (void)setFont:(UIFont *)font {
    gLastHook = "UITextField setFont:";
    %orig(replacementFor(font));
}

%end

%hook UITextView

- (void)setFont:(UIFont *)font {
    gLastHook = "UITextView setFont:";
    %orig(replacementFor(font));
}

%end

%hook UINavigationBar

- (void)setTitleTextAttributes:(NSDictionary *)attrs {
    gLastHook = "UINavigationBar setTitleTextAttributes:";
    %orig(fixedTitleAttrs(attrs, gBold ?: gRegular, 17.0));
}

- (void)setLargeTitleTextAttributes:(NSDictionary *)attrs {
    gLastHook = "UINavigationBar setLargeTitleTextAttributes:";
    %orig(fixedTitleAttrs(attrs, gHeavy ?: gBold ?: gRegular, 34.0));
}

// Applied once per bar (never from layoutSubviews)
- (void)didMoveToWindow {
    %orig;
    if (!shouldApply() || !self.window || !firstTime(self)) return;
    gLastHook = "UINavigationBar didMoveToWindow";
    [self setTitleTextAttributes:self.titleTextAttributes];
    [self setLargeTitleTextAttributes:self.largeTitleTextAttributes];
}

%end

// Tab bar item titles (normal = Regular, selected = Bold)
%hook UITabBarItem

- (void)setTitle:(NSString *)title {
    %orig;
    if (!shouldApply()) return;
    gLastHook = "UITabBarItem setTitle:";
    UIFont *tabFont = customFont(gRegular, 10.0);
    if (tabFont) {
        [self setTitleTextAttributes:@{NSFontAttributeName: tabFont} forState:UIControlStateNormal];
        UIFont *selFont = customFont(gBold ?: gRegular, 10.0);
        if (selFont) [self setTitleTextAttributes:@{NSFontAttributeName: selFont} forState:UIControlStateSelected];
    }
}

%end

// Alert titles and messages
%hook UIAlertController

// Once per alert, before it appears (never from viewDidLayoutSubviews)
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    if (!shouldApply() || !firstTime(self)) return;
    gLastHook = "UIAlertController viewWillAppear:";
    @try {
        if (self.title) {
            UIFont *tf = customFont(gBold ?: gRegular, 17.0);
            if (tf) [self setValue:[[NSAttributedString alloc] initWithString:self.title attributes:@{NSFontAttributeName: tf}] forKey:@"attributedTitle"];
        }
        if (self.message) {
            UIFont *mf = customFont(gRegular, 13.0);
            if (mf) [self setValue:[[NSAttributedString alloc] initWithString:self.message attributes:@{NSFontAttributeName: mf}] forKey:@"attributedMessage"];
        }
    } @catch (NSException *e) {
        FCLog(@"UIAlertController font skipped: %@", e.reason);
    }
}

%end

// Segmented control titles
%hook UISegmentedControl

// Once per control (never from layoutSubviews)
- (void)didMoveToWindow {
    %orig;
    if (!shouldApply() || !self.window || !firstTime(self)) return;
    gLastHook = "UISegmentedControl didMoveToWindow";
    UIFont *sf = customFont(gRegular, 13.0);
    if (!sf) return;
    [self setTitleTextAttributes:@{NSFontAttributeName: sf} forState:UIControlStateNormal];
    UIFont *sel = customFont(gBold ?: gRegular, 13.0);
    if (sel) [self setTitleTextAttributes:@{NSFontAttributeName: sel} forState:UIControlStateSelected];
}

%end

// Rich text: replaces fonts in attributed strings created after the tweak loads
%hook NSAttributedString

- (instancetype)initWithString:(NSString *)str attributes:(NSDictionary *)attrs {
    UIFont *orig = attrs[NSFontAttributeName];
    if (!orig || !shouldApply()) return %orig;
    UIFont *nf = replacementFor(orig);
    if (nf == orig) return %orig;
    NSMutableDictionary *na = [attrs mutableCopy];
    na[NSFontAttributeName] = nf;
    return %orig(str, na);
}

%end

// Same for fonts added to an existing mutable attributed string
%hook NSMutableAttributedString

- (void)addAttribute:(NSAttributedStringKey)name value:(id)value range:(NSRange)range {
    if ([name isEqualToString:NSFontAttributeName] && [value isKindOfClass:[UIFont class]] && shouldApply()) {
        UIFont *nf = replacementFor((UIFont *)value);
        if (nf != value) { %orig(name, nf, range); return; }
    }
    %orig;
}

%end

// Entry point, runs once in every injected process:
//   1. set up state, 2. run the SpringBoard guards (crash / conflict), 3. register fonts, 4. load prefs,
//   5. install hooks (skipped in Safe Mode for system processes), 6. start the hang watchdog, 7. listen for reloads.
%ctor {
    @autoreleasepool {
        gRegisteredFonts = [NSMutableSet new];
        gKeepAlive = [NSMutableArray new];
        gFontCache = [NSMutableDictionary new];
        gOwnNames = [NSSet set];
        gBlacklisted = [NSSet set];
        gBundleID = [[NSBundle mainBundle] bundleIdentifier];

        // System process = anything that is not a user-installed app
        NSString *bundlePath = [[NSBundle mainBundle] bundlePath] ?: @"";
        gIsSystemProcess = ![bundlePath hasPrefix:@"/var/containers/Bundle/Application"]
                        && ![bundlePath hasPrefix:@"/private/var/containers/Bundle/Application"];

        gIsSpringBoard = [gBundleID isEqualToString:@"com.apple.springboard"];
        if (gIsSpringBoard) crashGuard();

        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:USER_FONTS_DIR]) {
            [fm createDirectoryAtPath:USER_FONTS_DIR withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0755} error:nil];
        }
        NSUInteger failed = registerAllFonts();

        loadPrefs();
        logEffectiveConfig();
        if (gIsSpringBoard) writeFontList();

        // Safe Mode: system processes (SpringBoard, system apps) get no hooks at all
        if (gSafeMode && gIsSystemProcess) {
            if (gIsSpringBoard) FCLog(@"SAFE MODE: no font hooks installed in system processes");
        } else {
            %init;
        }

        // Fonts may be unreadable right after a reboot (before first unlock): try again a few times
        if (failed || (!gRegular && [[NSDictionary dictionaryWithContentsOfFile:PREFS_PATH][@"fontRegular"] length])) {
            for (NSNumber *delay in @[@5, @20, @60]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)([delay doubleValue] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    registerAllFonts();
                    loadPrefs();
                    if (gIsSpringBoard) logEffectiveConfig();
                });
            }
        }

        if (gIsSpringBoard) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ startWatchdog(); });
        }

        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), NULL, prefsChanged,
            CFSTR(NOTIF_NAME), NULL, CFNotificationSuspensionBehaviorCoalesce);

        NSLog(@"[FontChanger] Loaded - enabled: %d, safeMode: %d, font: %@", gEnabled, gSafeMode, gRegular);
    }
}
