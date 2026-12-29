# WatusiCrack

[![Build](https://github.com/devilAPI/WatusiCrack/actions/workflows/build.yml/badge.svg)](https://github.com/devilAPI/WatusiCrack/actions/workflows/build.yml)

Dylib-only runtime bypass for **Watusi 1.0 through current Watusi 2.x** running inside WhatsApp (`net.whatsapp.WhatsApp`), including non-jailbroken iOS 26 / LiveContainer setups.

- **Version:** 2.0.2
- **Target:** Watusi 1.0+ / WhatsApp, arm64
- **Minimum iOS:** 15.5
- **Install name:** `@executable_path/WatusiCrack.dylib`
- **Outputs:** `WatusiCrack.dylib`, rootful and rootless `.deb` packages

## What it does

WatusiCrack activates Watusi and removes its advertisement banner and licence prompts without modifying `Watusi.dylib` on disk or writing to executable memory.

### Runtime hooks

A retrying Objective-C hook installer activates Watusi licence/settings state, fixes `WSSettingsSaver boolForKey:`, hidden-chat predicates, receipt/privacy gates, status/online gates, flags-store state, and purchase/licence prompts. Missing classes and selectors are skipped and retried, so the tweak is not tied to a single Watusi version.

### Sentinel hardware-breakpoint bypass

Watusi 2.0 guards many code paths with an anti-tamper Sentinel helper and comparison checks. Patching those instructions in memory triggers `CODESIGNING / Invalid Page` on modern non-jailbroken iOS.

Instead, `WTCSentinelService` uses ARM64 debug registers:

1. A Mach exception handler and watcher thread are started at load.
2. Hardware breakpoint slot 0 traps every call to the Sentinel helper (`Watusi.dylib + 0x45259c`).
3. The story-viewer class-name keystream calls (seeds `0x1be4d23f1645d528`–`b`) are served the known-correct keystream directly; the decoyed helper would otherwise turn the decrypted `WAStatusViewerViewController` name into garbage and silently abort the presenter.
4. At any other trap the breakpoint is temporarily moved to the caller's return address, so the real helper executes normally — it also generates keystream data used to decrypt strings and class names.
5. When the helper returns, slot 0 is restored to the helper entry and hardware breakpoint slots 1–3 are armed on all guard compares for that call site.
6. At each compare trap the CPU flags are forced to pass and execution continues after the compare, so every guarded check takes the licensed path.
7. No executable page is ever modified.

The bypass table in `Sources/WTCSentinelBypass.h` covers both official Watusi 2.0 layouts:

- Sideload/LiveContainer variant (`0xf942d508`): 647 call sites, 698 guard compares
- Jailbreak variant (`0xf9453908`): 649 call sites, 707 guard compares

Other builds continue to use the Objective-C runtime hooks.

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
./scripts/package-deb.sh build/WatusiCrack.dylib dist 2.0.2
```

## CI

`.github/workflows/build.yml`:

- builds and ad-hoc signs the dylib on every push and pull request
- packages rootful and rootless `.deb` files and uploads artifacts
- when a `v*` tag is pushed, creates a GitHub Release with the dylib, `.deb` files, and `SHA256SUMS`

## Inject into an IPA

Use an IPA signing tool that supports dylib injection, such as Feather/ESign on-device or Sideloadly on desktop.

1. Import your Watusi IPA (1.0 or newer) for WhatsApp into the tool.
2. Choose **Inject Dylib** / **Tweak Injection** and select `WatusiCrack.dylib`. If your tool asks for a tweak package instead, use the matching `.deb`.
3. Keep the original `Watusi.dylib` in the IPA; do not pre-patch it. Remove any older `WatusiCrack` entry from the injection list.
4. Sign and install the IPA, then force-quit and relaunch WhatsApp.

The bundle path is `Payload/WhatsApp.app`, so the injected dylib must end up at `Payload/WhatsApp.app/WatusiCrack.dylib`. Keep the filename `WatusiCrack.dylib` because the binary's install name is `@executable_path/WatusiCrack.dylib`.

## Use with LiveContainer

1. Open LiveContainer, tap **+**, and import the Watusi IPA (1.0 or newer) for WhatsApp.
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
- `Sources/WTCRuntimeHooks.{h,m}` — licence, settings, privacy and UI hooks
- `scripts/package-deb.sh` — rootful/rootless `.deb` packager
