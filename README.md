<div align="center">

# 🔤 FontChanger

**System-wide custom fonts for jailbroken iOS, with built-in protection against respring loops.**

![Platform](https://img.shields.io/badge/iOS-14%2B-000000?style=for-the-badge&logo=apple&logoColor=white)
![Jailbreak](https://img.shields.io/badge/Jailbreak-Rootless_%7C_roothide-8957E5?style=for-the-badge)
![Theos](https://img.shields.io/badge/Built_with-Theos-DA3633?style=for-the-badge)
![Language](https://img.shields.io/badge/Objective--C-438EFF?style=for-the-badge&logo=apple&logoColor=white)
![License](https://img.shields.io/badge/License-MIT-3fb950?style=for-the-badge)
[![Release](https://img.shields.io/github/v/release/0xmanda/FontChanger-Tweak-IOS?style=for-the-badge&color=58a6ff)](https://github.com/0xmanda/FontChanger-Tweak-IOS/releases)

</div>

---

## 📖 Overview

Pick any `.ttf` / `.otf` font and FontChanger applies it in SpringBoard and in apps. If a crash, a hang or a
conflicting tweak is detected, it switches to **Safe Mode** automatically instead of leaving you in a respring loop.

## ✨ Features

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

## 📱 Supported Jailbreaks

| Scheme | Package architecture | Status |
|--------|----------------------|--------|
| **Rootfull** | `iphoneos-arm` | ✅ Supported |
| **Rootless** | `iphoneos-arm64` | ✅ Supported |
| **roothide** | `iphoneos-arm64e` | ✅ Tested |

Download the `.deb` that matches your jailbreak. A rootless package will not install on roothide and the other way round.

## 📋 Requirements

- iOS 14 or later
- A rootless or roothide jailbreak with MobileSubstrate-compatible injection
- PreferenceLoader (the build that matches your jailbreak)
- [Theos](https://theos.dev), only if you want to build from source

## 📥 Installation

1. Open the [Releases](https://github.com/0xmanda/FontChanger-Tweak-IOS/releases) page and download the latest
   `.deb` for your jailbreak type.
2. Install it with your package manager (Sileo, Zebra), Filza, or from a terminal:
   ```
   dpkg -i com.dedsec.fontchanger_*.deb
   ```
3. Respring.
4. Open **Settings > FontChanger**, import a font, select it as *Regular*, and enable the tweak.

### Uninstall

Remove *FontChanger* from your package manager and respring. Your preferences file stays on the device and is
reused if you reinstall; delete `com.dedsec.fontchanger.plist` from `/var/mobile/Library/Preferences/` to reset it.

## 🔨 Build from Source

**3 in 1**

```
for s in "" rootless roothide; do make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=$s || break; done
```

**Rootfull**

```
make clean && make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=
```

**Rootless**

```
make clean && make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless
```

**roothide**

```
make clean && make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide
```

The finished package appears in `packages/`. The six icons (`icon*.png`, `apps*.png`) must exist in
`fontchangerprefs/Resources/`.

## 🗂️ Project Layout

| Path | Purpose |
|------|---------|
| `Tweak.x` | The tweak: font registration, hooks, crash guard, conflict detection, hang watchdog, debug log |
| `FontChanger.plist` | Injection filter (loads into every process that uses UIKit) |
| `fontchangerprefs/FCPrefsRootController.m/.h` | Settings page, font picker, blacklist, Export Log report builder |
| `fontchangerprefs/Resources/Root.plist` | Layout of the Settings page |
| `fontchangerprefs/entry.plist` | PreferenceLoader entry (name and icon in Settings) |
| `control`, `Makefile` | Package metadata and build configuration |

## ⚙️ How It Works

1. `FontChanger.plist` injects the tweak into UIKit processes.
2. In `%ctor`, SpringBoard first runs the crash guard and conflict check, then fonts from
   `<jbroot>/Library/FontChanger/Fonts/` and `/var/mobile/Documents/FontChanger/` are registered with CoreText.
   `<jbroot>` is `/var/jb` on rootless and the randomized jailbreak root on roothide.
3. Preferences are read from `/var/mobile/Library/Preferences/com.dedsec.fontchanger.plist`; every chosen font
   name is validated once and cached.
4. Unless Safe Mode is active in a system process, hooks are installed. Fonts are replaced at the moment they
   are set (`UIFont` factories, `-setFont:`, navigation bar titles, attributed strings, ...) instead of in
   layout passes, which avoids layout loops.
5. Settings and the tweak talk through the preferences file and the Darwin notification
   `com.dedsec.fontchanger/reload`.

The full list of preference keys is documented at the top of `Tweak.x`.

## 🛡️ Safe Mode Details

State is kept in the preferences file: `bootPending` is written at every SpringBoard start and removed after 30
seconds of stable uptime. If it is still present at the next start, the previous start ended early. Respring
from the Settings buttons writes `respringRequested` first, so intentional resprings are never counted as
crashes. A respring triggered by something else (another tweak, `sbreload` from a terminal) within 30 seconds
of boot is indistinguishable from a crash and will turn Safe Mode on. Turn it off from
*Settings > FontChanger > Actions*.

## 🧰 Troubleshooting

- **Font does not change**: a Regular font must be selected, FontChanger must be enabled and Safe Mode must be
  off. Use *Export Log* and read the "FONT NOT LOADED" section.
- **Safe Mode turned on by itself**: the Actions button shows the reason (`crash`, `hang` or `conflict`).
  For a conflict, disable the listed tweaks one by one, respring and test.
- **Imported font missing**: the file must be a valid `.ttf` / `.otf`; the log states whether registration
  succeeded.
- **Package will not install**: check that you downloaded the `.deb` for your jailbreak (rootless or roothide)
  and that PreferenceLoader is installed.
- **Stuck in a respring loop**: boot into your jailbreak's safe mode, remove FontChanger, then reinstall and
  check *Export Log* for the cause.

## 🐞 Reporting Bugs

Open an [issue](https://github.com/0xmanda/FontChanger-Tweak-IOS/issues) and include:

- iOS version, device model and jailbreak (rootless or roothide)
- FontChanger version
- Steps to reproduce
- The *Export Log* report from *Settings > FontChanger*

## 🤝 Contributing

Issues and pull requests are welcome. Please attach an *Export Log* report to bug reports.
To point the "Source Code" row in Settings at your fork, edit `SOURCE_CODE_URL` near the top of
`fontchangerprefs/FCPrefsRootController.m`.

## 📝 Changelog

See the [Releases](https://github.com/0xmanda/FontChanger-Tweak-IOS/releases) page for the changes in each version.

## ⚠️ Disclaimer

FontChanger modifies how the system draws text. It is provided as is, without warranty, and you use it at your
own risk. Always keep Safe Mode enabled for first tests of new fonts. This project is not affiliated with Apple.

## 📄 License

Released under the MIT License. See the [LICENSE](LICENSE) file for details.

---

<div align="center">

Made with ❤️ by [0xmanda](https://github.com/0xmanda)

</div>
