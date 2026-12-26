# HyperSwitch

**English** | [简体中文](README.zh-CN.md)

A keyboard-first app and window switcher for macOS. Hold a hotkey to browse running apps or windows with live thumbnails, then release to switch — similar in spirit to classic app switchers, rebuilt natively for current macOS.

HyperSwitch runs in the background with a menu-bar icon and, by default, a Dock tile. Either can be hidden in **Settings → Appearance**; with both hidden, open HyperSwitch again to bring the menu-bar icon back.

| | |
|---|---|
| **Version** | 1.0.2 |
| **Platform** | macOS 26.0+, Apple Silicon (`arm64`) |
| **Bundle ID** | `com.hyperswitch.HyperSwitch` |
| **Languages** | English, Simplified Chinese |
| **License** | [MIT](LICENSE) |

---

## Screenshots

Every Settings pane is available in English and Simplified Chinese. Switch the interface language in **Settings → About → Language**.

| | English | 简体中文 |
|---|---|---|
| **General** — window switcher hotkeys, delay, filters | ![General](images/settings-general-en.png) | ![通用](images/settings-general-zh.png) |
| **App Switcher** — ⌘ Tab previews and delays | ![App Switcher](images/settings-app-switcher-en.png) | ![应用切换器](images/settings-app-switcher-zh.png) |
| **Interaction** | ![Interaction](images/settings-interaction-en.png) | ![操作体验](images/settings-interaction-zh.png) |
| **Appearance** | ![Appearance](images/settings-appearance-en.png) | ![外观](images/settings-appearance-zh.png) |

---

## Features

### App & window switcher
- Global hotkeys to open an app switcher or window switcher
- Live thumbnails (with Screen Recording) and optional full-size preview
- Search, arrow-key navigation, Return to activate, Escape to cancel
- Space / desktop indicators for off-Space windows
- Configurable delay, thumbnail size, appearance, and interaction options

### Settings
- **General** — launch at login, window switcher hotkeys, delay and calibration, include filters, shortcut conflicts
- **App Switcher** — ⌘ Tab replacement, delays, automatic activation
- **Interaction** — keyboard and pointer behaviour while the switcher is open
- **Appearance** — theme, colours, layout, Dock tile and menu-bar icon
- **About** — version, language, permission status, restore defaults

---

## Requirements

- **macOS 26.0** or later
- **Apple Silicon** Mac
- **Xcode** with command-line tools (to build from source)
- **[XcodeGen](https://github.com/yonaskolb/XcodeGen)** (`brew install xcodegen` locally)

### Permissions

| Permission | Required? | Purpose |
|---|---|---|
| **Accessibility** | Yes | Event tap, raise windows, drive the switcher |
| **Screen Recording** | Optional | Live thumbnails and window titles |

Grant both in **System Settings → Privacy & Security**. Without Accessibility, HyperSwitch cannot operate.

---

## Install (from source)

```bash
# Optional but recommended: stable local signing so permissions survive rebuilds
./scripts/setup-signing.sh

# Debug build → /Applications/HyperSwitch.app
./scripts/build.sh

# Release build
CONFIG=Release ./scripts/build.sh

# Always launch via Launch Services
open /Applications/HyperSwitch.app
```

> **Important:** Do not run the binary from a shell. That inherits the *terminal’s* TCC grants, so permissions will look granted when they are not.

### Release package (DMG)

```bash
./scripts/release.sh
```

Produces `dist/HyperSwitch.dmg`. With a **Developer ID Application** certificate and Notary credentials (`HyperSwitchNotary` profile), the script also signs and notarizes. Otherwise it keeps a local / ad-hoc signature. The copy in `/Applications` is not touched.

Pushes to `main` run GitHub Actions, which run the unit tests and then publish the same DMG on [Releases](../../releases). CI builds are typically **ad-hoc signed**. After downloading a DMG from a browser or AirDrop, clear quarantine if Gatekeeper blocks it:

```bash
xattr -d com.apple.quarantine /path/to/HyperSwitch.dmg
```

Then open the disk image and drag HyperSwitch into Applications.

### App icon

```bash
swift scripts/make-icon.swift /tmp
# copy PNGs into Sources/HyperSwitch/Resources/Assets.xcassets/AppIcon.appiconset/
```

---

## Usage

1. Install and open HyperSwitch.
2. Grant **Accessibility** (and optionally **Screen Recording**).
3. Use the configured hotkeys to open the switcher; navigate and release (or press Return) to switch.
4. Open Settings from the menu-bar icon.

---

## Project layout

```
hyperswitch/
├── project.yml                 # XcodeGen project definition
├── scripts/
│   ├── build.sh                # Generate project, build, install, sign
│   ├── release.sh              # Release build + DMG (+ optional notarize)
│   ├── setup-signing.sh        # Local self-signed identity for stable TCC
│   ├── clean-install.sh        # Reset settings, permissions and identity, then rebuild
│   ├── verify-hotkeys.sh       # Check the running app's tap and ⌘ Tab takeover
│   ├── restore-system-hotkeys.swift  # Give ⌘ Tab back after a killed run
│   ├── install-xcodegen.sh     # Pinned XcodeGen for CI
│   ├── lib/                    # Bundle checks and signing shared by the scripts
│   ├── make-icon.swift         # Generate iconset
│   ├── extract-strings.py      # Report missing / stale localisation keys
│   └── write-translations.py   # Regenerate Localizable.xcstrings
├── Sources/HyperSwitch/
│   ├── App/                    # Entry, status item, presence
│   ├── Core/                   # Preferences, permissions, localisation
│   ├── Settings/               # Settings panes
│   ├── Switcher/               # Switcher UI, hotkeys, model
│   ├── System/                 # AX, CGS, key codes
│   ├── Thumbnails/             # ScreenCaptureKit thumbnails
│   ├── UI/                     # Design tokens
│   ├── Windows/                # Window index and actions
│   └── Resources/              # Info.plist, entitlements, assets, strings
└── Tests/HyperSwitchTests/
```

`HyperSwitch.xcodeproj/`, `.build/`, and `dist/` are generated and gitignored.

---

## Development

```bash
xcodegen generate
./scripts/build.sh
open HyperSwitch.xcodeproj
```

### Notes

- **App Sandbox is off** — required for Accessibility against other apps.
- **Signing:** `build.sh` prefers “HyperSwitch Local Signing” from `setup-signing.sh`, else ad-hoc.
- **Swift 6**, default actor isolation `MainActor`, strict concurrency.
- Interface language can follow the system or force English / Simplified Chinese.

### Localisation helpers

```bash
scripts/extract-strings.py          # missing / stale keys
scripts/write-translations.py       # rewrite Localizable.xcstrings from the table
```

---

## Uninstall

1. Quit HyperSwitch from the menu-bar icon. This also returns ⌘ Tab to the system. If the app was killed instead, run `swift scripts/restore-system-hotkeys.swift` before step 3.
2. `rm -rf /Applications/HyperSwitch.app`
3. Optional: `defaults delete com.hyperswitch.HyperSwitch 2>/dev/null || true`

---

## Related projects

- **[HyperDock](https://github.com/trunkszi/hyperdock)** — hover a Dock icon to preview every open window of that app, including minimized ones and windows on other Spaces, then click through to the one you want.

The two are built the same way — menu-bar agent apps, the same Accessibility / Screen Recording permissions, the same English and Simplified Chinese interface — and they complement each other: HyperSwitch reaches your windows through the keyboard, HyperDock through the Dock with the pointer. Running both is fine; they do not conflict.

---

## License

This project is licensed under the [MIT License](LICENSE).
