# FontChanger

System-wide custom font replacement for jailbroken iOS (roothide, built with Theos).
Pick any `.ttf` / `.otf` font and FontChanger applies it in SpringBoard and in apps, with built-in
protection against respring loops caused by crashes or conflicting tweaks.

## Features

- Separate fonts for Regular, Bold, Italic, Medium, Heavy and Light.
  Weights left on *Default* are derived from the Regular font (`MyFont` -> `MyFont-Bold`) when that font exists.
- Import fonts from the Files app (`.ttf` / `.otf`).
- Per-app blacklist: chosen apps keep their original fonts (the list shows each app's icon).
- **Safe Mode**: fonts are applied only in user-installed apps and no hooks are installed in SpringBoard or
  system apps. It switches on **automatically** when:
  - SpringBoard dies within 30 seconds of starting (and the respring was not requested from Settings),
  - the SpringBoard main thread hangs for more than 10 seconds, or
  - another font tweak is detected (once per detected conflict; emoji font tweaks such as EmojiFontManager are compatible and never count).
- **Export Log**: one text report with device info, recent crash reports, a conflict scan, font load checks
  and the tweak's own event log. Saved through the Files app, ready to attach to a bug report.

## Requirements

- iOS 14+ jailbreak with MobileSubstrate-compatible injection (tested with roothide)
- PreferenceLoader
- [Theos](https://theos.dev) to build

## Build

```
make clean && make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide
```

The six icons (`icon*.png`, `apps*.png`) must exist in `fontchangerprefs/Resources/`.

## Project layout

| Path | Purpose |
|------|---------|
| `Tweak.x` | The tweak: font registration, hooks, crash guard, conflict detection, hang watchdog, debug log |
| `FontChanger.plist` | Injection filter (loads into every process that uses UIKit) |
| `fontchangerprefs/FCPrefsRootController.m/.h` | Settings page, font picker, blacklist, Export Log report builder |
| `fontchangerprefs/Resources/Root.plist` | Layout of the Settings page |
| `fontchangerprefs/entry.plist` | PreferenceLoader entry (name and icon in Settings) |
| `control`, `Makefile` | Package metadata and build configuration |

## How it works

1. `FontChanger.plist` injects the tweak into UIKit processes.
2. In `%ctor`, SpringBoard first runs the crash guard and conflict check, then fonts from
   `<jbroot>/Library/FontChanger/Fonts/` and `/var/mobile/Documents/FontChanger/` are registered with CoreText.
3. Preferences are read from `/var/mobile/Library/Preferences/com.dedsec.fontchanger.plist`; every chosen font
   name is validated once and cached.
4. Unless Safe Mode is active in a system process, hooks are installed. Fonts are replaced at the moment they
   are set (`UIFont` factories, `-setFont:`, navigation bar titles, attributed strings, ...) instead of in
   layout passes, which avoids layout loops.
5. Settings and the tweak talk through the preferences file and the Darwin notification
   `com.dedsec.fontchanger/reload`.

The full list of preference keys is documented at the top of `Tweak.x`.

## Safe Mode details

State is kept in the preferences file: `bootPending` is written at every SpringBoard start and removed after 30
seconds of stable uptime. If it is still present at the next start, the previous start ended early. Respring
from the Settings buttons writes `respringRequested` first, so intentional resprings are never counted as
crashes. A respring triggered by something else (another tweak, `sbreload` from a terminal) within 30 seconds
of boot is indistinguishable from a crash and will turn Safe Mode on. Turn it off from
*Settings > FontChanger > Actions*.

## Troubleshooting

- **Font does not change**: a Regular font must be selected, FontChanger must be enabled and Safe Mode must be
  off. Use *Export Log* and read the "FONT NOT LOADED" section.
- **Safe Mode turned on by itself**: the Actions button shows the reason (`crash`, `hang` or `conflict`).
  For a conflict, disable the listed tweaks one by one, respring and test.
- **Imported font missing**: the file must be a valid `.ttf` / `.otf`; the log states whether registration
  succeeded.

## Contributing

Issues and pull requests are welcome. Please attach an *Export Log* report to bug reports.
To point the "Source Code" row in Settings at your fork, edit `SOURCE_CODE_URL` near the top of
`fontchangerprefs/FCPrefsRootController.m`.

## License

Add a LICENSE file (for example MIT or GPLv3) before publishing.
