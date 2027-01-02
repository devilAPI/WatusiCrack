# WatusiCrack

[![Build](https://github.com/devilAPI/WatusiCrack/actions/workflows/build.yml/badge.svg)](https://github.com/devilAPI/WatusiCrack/actions/workflows/build.yml)

Dylib-only runtime bypass for specific **Watusi 2.0** binary layouts running inside regular WhatsApp (`net.whatsapp.WhatsApp`) or WhatsApp Business (`net.whatsapp.WhatsAppSMB`), including non-jailbroken iOS 26 / LiveContainer setups.

- **Version:** 2.1.3
- **Verified target:** Regular WhatsApp with the official Watusi 2.0 sideload/LiveContainer binary, arm64
- **Minimum iOS:** 15.5 (build target, not a compatibility guarantee)
- **Install name:** `@executable_path/WatusiCrack.dylib`
- **Outputs:** `WatusiCrack.dylib`, rootful and rootless `.deb` packages

## What it does

WatusiCrack activates Watusi and removes its advertisement banner and licence prompts without modifying `Watusi.dylib` on disk or writing to executable memory.

### Runtime hooks

A retrying Objective-C hook installer activates Watusi licence/settings state, fixes `WSSettingsSaver boolForKey:`, hidden-chat predicates, receipt/privacy gates, status/online gates, flags-store state, and purchase/licence prompts. It also disables Watusi's Safe Mode popup and its rapid-relaunch launch counter, which could otherwise falsely trigger after several quick restarts. Missing classes and selectors are skipped and retried. This can allow partial operation on other builds, but it does not establish compatibility with them.

### Sentinel hardware-breakpoint bypass

Watusi 2.0 guards many code paths with an anti-tamper Sentinel helper and comparison checks. Patching those instructions in memory triggers `CODESIGNING / Invalid Page` on modern non-jailbroken iOS.

Instead, `WTCSentinelService` uses ARM64 debug registers:

1. A Mach exception handler and watcher thread are started at load.
2. Hardware breakpoint slots 0 and 1 trap every call to the Sentinel helpers (`Watusi.dylib + 0x45259c` and `Watusi.dylib + 0x44f7a0`).
3. The helpers are never executed: the main u64 helper returns `0` (or, for the story-viewer class-name keystream seeds `0x1be4d23f1645d528`–`b`, the known-correct keystream that decrypts `WAStatusViewerViewController` — running the decoyed helper would turn that name into garbage and silently abort the presenter). The secondary u32 helper returns the expected value for the theme color guard and a deterministic `0` for other calls, preventing its random/poisoned output from changing theme accent colors between launches.
4. At the skip the handler arms hardware breakpoint slots 2–3 on the guard compares for that call site (re-arming subsequent compares as each traps); at each compare trap the CPU flags are forced to pass and execution continues after the compare, so every guarded check takes the licensed path.
5. No executable page is ever modified.

The bypass table in `Sources/WTCSentinelBypass.h` covers two specific official Watusi 2.0 binary layouts:

- Sideload/LiveContainer variant (`0xf942d508`): 647 call sites, 698 guard compares
- Jailbreak variant (`0xf9453908`): 649 call sites, 707 guard compares

These offsets, tables, and story-decryption values are binary-specific. A matching marketing version number does not guarantee a matching binary layout.

## Compatibility

- **Verified:** Regular WhatsApp (`net.whatsapp.WhatsApp`) and WhatsApp Business (`net.whatsapp.WhatsAppSMB`) with the official Watusi 2.0 sideload/LiveContainer `Watusi.dylib`.
- **Included:** A separate Sentinel table for the official Watusi 2.0 jailbreak binary layout.
- **Not verified or guaranteed:** Other Watusi releases or builds and other WhatsApp versions.

Other combinations may load or partially work through the Objective-C hooks, but Sentinel-protected features can fail and a binary mismatch can crash the app. LiveContainer injection does not remove these binary-layout requirements.

The jailbreak filter plist mirrors the bundle list shipped by Watusi itself: regular and Business WhatsApp (including the numbered clones `net.whatsapp.WhatsApp1`–`5`, `net.whatsapp.WhatsAppSMB1`–`5`, `net.whatsapp1-5.WhatsApp`, `tv.othman.whatsapp-*` and `tech.othman.whatsappb-*`) plus the `com.fouadraheb.watusi` and `com.fouadraheb.watusiSMB` package identifiers.

## Google Fonts downloads

Watusi's font list is public, but the font *files* come from an endpoint that requires a logged-in account token, so installs fail without an account. WatusiCrack intercepts only that request and answers it with Google's own font host: the family's variant list comes from the public catalog, and each variant's TrueType URL from Google's css2 stylesheet. Watusi's own downloader then fetches those URLs and imports the fonts exactly as it would after a server response. The catalog request itself is untouched.

## Flag names

Watusi's **WhatsApp Flags** screen normally downloads a signed name pack from its licensed cloud service; without that pack the catalogue is empty or entries fall back to `Flag #<code>`. WatusiCrack suppresses Watusi's own cloud refresh and feeds Watusi's `WSFlagsCatalog` parser a compatible pack through `FRFlagsCloud -openNamePack`, `-packSHA256` and `-namesSettled`, so the Flags screen is populated with human-readable names, types and default values.

The pack is hosted in this repository and can be updated without rebuilding the dylib:

`https://raw.githubusercontent.com/devilAPI/WatusiCrack/main/data/flag-names.json`

- The current data set contains **3,356** AB-prop entries (types and defaults from WhatsApp Web's `WAWebABPropsConfigs` / `WAWebGroupABPropsConfigs`). Flat `code -> name` JSON is also accepted and normalized. iOS-only codes that are not in the web-derived table still display `Flag #<code>` until added to `data/flag-names.json`.
- The embedded pack is generated from `data/flag-names.json` and used as the offline fallback when no cache exists.
- At launch/foreground the latest pack is checked with a conditional GitHub raw request (`If-None-Match`/ETag), throttled to once every 5 minutes, with no overlapping requests. Checks on app activation are skipped while the interval is still fresh.
- The downloaded pack is stored atomically as `flags-pack.json` (and `flags-pack-meta.json`) under `Application Support/WatusiCrack/`. The cached copy is loaded synchronously at launch.
- Pack changes are detected with a canonical SHA-256 comparison. `FRFlagsCloudNamesDidChangeNotification` is posted only when the content actually changes, so Watusi reloads the Flags catalogue only on real updates. Unchanged checks and offline failures do not trigger reloads.
- `WSFlagInfo -name` remains hooked as a fallback to keep any name Watusi has and otherwise return the identifier for the config code from the embedded pack.

> **Note:** The flags supplied by WatusiCrack may differ from the flags provided by Fouad Raheb's official Watusi pack (for example names, types, defaults, or available entries). These flags are **not fully supported** by WatusiCrack; some may be missing, inaccurate, or behave differently. Use the official Watusi pack if you need fully supported flags.

## Download

Get prebuilt artifacts from [Releases](https://github.com/devilAPI/WatusiCrack/releases), or download the latest successful GitHub Actions artifact.

Each release contains:

- `WatusiCrack.dylib`
- `com.devilapi.watusicrack_<version>_iphoneos-arm.deb` (rootful)
- `com.devilapi.watusicrack_<version>_iphoneos-arm64.deb` (rootless, `/var/jb`)
- `SHA256SUMS`

## Build locally

Requirements: macOS with Xcode, or Linux with `clang`, `ld64.lld`, and an iPhoneOS SDK, plus `ldid` (or `codesign` on macOS).

```sh
./build.sh
# output: build/WatusiCrack.dylib
```

On Linux:

```sh
IOS_SDK=/path/to/iPhoneOS.sdk LDID=/path/to/ldid ./build.sh
```

Package the `.deb` files:

```sh
./scripts/package-deb.sh build/WatusiCrack.dylib dist 2.1.3
```

## CI

`.github/workflows/build.yml`:

- builds and ad-hoc signs the dylib on every push and pull request
- packages rootful and rootless `.deb` files and uploads artifacts
- when a `v*` tag is pushed, creates a GitHub Release with the dylib, `.deb` files, and `SHA256SUMS`

## Inject into an IPA

Use an IPA signing tool that supports dylib injection, such as Feather/ESign on-device or Sideloadly on desktop.

1. Import a compatible Watusi IPA for regular or Business WhatsApp. The official Watusi 2.0 sideload build is verified; other versions are untested.
2. Choose **Inject Dylib** / **Tweak Injection** and select `WatusiCrack.dylib`. If your tool asks for a tweak package instead, use the matching `.deb`.
3. Keep the original `Watusi.dylib` in the IPA; do not pre-patch it. Remove any older `WatusiCrack` entry from the injection list.
4. Sign and install the IPA, then force-quit and relaunch WhatsApp.

The bundle path is `Payload/WhatsApp.app`, so the injected dylib must end up at `Payload/WhatsApp.app/WatusiCrack.dylib`. Keep the filename `WatusiCrack.dylib` because the binary's install name is `@executable_path/WatusiCrack.dylib`.

## Use with LiveContainer

1. Open LiveContainer, tap **+**, and import a compatible Watusi IPA for regular or Business WhatsApp. The official Watusi 2.0 sideload build is verified on both; other versions are untested.
2. Open the app's menu and choose the tweak/dylib injection option.
3. Import `WatusiCrack.dylib`. Delete any older WatusiCrack copies first so only one copy is loaded.
4. Launch WhatsApp from LiveContainer. Force-quit LiveContainer and reopen it if you added the dylib while the app was running.

## Install a `.deb` (jailbroken devices)

Install with Sileo, Zebra, Filza, or `dpkg`, then relaunch WhatsApp:

- Rootful: `com.devilapi.watusicrack_<version>_iphoneos-arm.deb`
- Rootless: `com.devilapi.watusicrack_<version>_iphoneos-arm64.deb`

The package places `WatusiCrack.dylib` and its filter plist in `Library/MobileSubstrate/DynamicLibraries` (under `/var/jb` for rootless).

## Source layout

- `Sources/WatusiCrack.m` — dylib constructor
- `Sources/WTCSentinelService.{h,m}` — hardware-breakpoint Mach exception service
- `Sources/WTCSentinelBypass.h` — generated Sentinel call-site/compare table
- `Sources/WTCRuntimeHooks.{h,m}` — licence, settings, privacy, UI and flags-cloud hooks
- `Sources/WTCFlagPack.{h,m}` — synthetic flag pack, GitHub download, ETag cache and throttled refresh
- `Sources/WTCFlagNames.{h,m}` — offline flag-name lookup and embedded pack access
- `Sources/WTCFlagNamesData.h` — generated embedded flag pack (3,356 entries)
- `data/flag-names.json` — GitHub-hosted rich flag pack source (`flags` map of `t`/`n`/`d` entries)
- `scripts/gen_flag_names.py` — regenerates `Sources/WTCFlagNamesData.h` from the pack (flat or rich JSON)
- `scripts/package-deb.sh` — rootful/rootless `.deb` packager
