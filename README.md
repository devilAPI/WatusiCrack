# WatusiCrack

[![Build](https://github.com/devilAPI/WatusiCrack/actions/workflows/build.yml/badge.svg)](https://github.com/devilAPI/WatusiCrack/actions/workflows/build.yml)

Source and CI build pipeline for `WatusiCrack.dylib`, a **multiversion** tweak for **Watusi 1.0 through current releases** (including Watusi 2.x) running inside WhatsApp.

WatusiCrack is multiversion and supports Watusi 1.0 through current releases. The current build targets Watusi 1.0+ on WhatsApp and does not gate activation on a specific app or tweak version.

- **Target:** Watusi 1.0 through current releases / WhatsApp (`net.whatsapp.WhatsApp`), arm64
- **Minimum iOS:** 15.5
- **Output:** `WatusiCrack.dylib`, plus rootful and rootless `.deb` packages
- **Install name:** `@executable_path/WatusiCrack.dylib`

At load, the tweak always attempts activation and attaches runtime hooks for whichever Watusi classes and methods are present. It also removes the Watusi advertisement banner by disabling its `FRAManager`. There is no version, dylib identity, or method signature check; missing hooks are skipped and retried. No fixed offsets or code-byte checks are tied to a single build, so compatible Watusi releases remain supported.

## Download

Get prebuilt artifacts from [Releases](https://github.com/devilAPI/WatusiCrack/releases), or open the latest successful GitHub Actions run and download its `WatusiCrack-<sha>` artifact.

Each release contains:

- `WatusiCrack.dylib`
- `com.devilapi.watusicrack_<version>_iphoneos-arm.deb` (rootful)
- `com.devilapi.watusicrack_<version>_iphoneos-arm64.deb` (rootless, `/var/jb`)
- `SHA256SUMS`

## Build locally

Build requirements:

- macOS with Xcode, or Linux with `clang`, `ld64.lld`, and an iPhoneOS SDK
- `ldid` (Procursus build recommended; or `codesign` on macOS)

```sh
./build.sh
# output: build/WatusiCrack.dylib
```

On Linux, point `IOS_SDK` at an iPhoneOS SDK and optionally set `LDID`:

```sh
IOS_SDK=/path/to/iPhoneOS.sdk LDID=/path/to/ldid ./build.sh
```

Build the `.deb` packages on Debian/Ubuntu with:

```sh
./scripts/package-deb.sh build/WatusiCrack.dylib dist 1.0.0
```

## CI

`.github/workflows/build.yml`:

- builds and ad-hoc signs the dylib on every push and pull request
- packages rootful and rootless `.deb` files and uploads the artifacts
- when a `v*` tag is pushed, creates a GitHub Release with the dylib, `.deb` files, and `SHA256SUMS`

## Inject into an IPA

Use an IPA signing tool that supports dylib injection, such as Feather/ESign on-device or Sideloadly on desktop.

1. Import your Watusi IPA (1.0 or newer) for WhatsApp into the tool.
2. Choose **Inject Dylib** / **Tweak Injection** and select `WatusiCrack.dylib`. If your tool asks for a tweak package instead, use the matching `.deb`.
3. Keep `Watusi.dylib` in the IPA; remove any older `WatusiCrack` entry from the injection list.
4. Sign and install the IPA, then force-quit and relaunch WhatsApp.

The app bundle is `Payload/WhatsApp.app`, so the injected dylib should end up at `Payload/WhatsApp.app/WatusiCrack.dylib`. Keep the filename `WatusiCrack.dylib` because the binary's install name is `@executable_path/WatusiCrack.dylib`.

## Use with LiveContainer

1. Open LiveContainer, tap **+**, and import the Watusi IPA (1.0 or newer) for WhatsApp.
2. Open the app's menu and choose the tweak/dylib injection option.
3. Import `WatusiCrack.dylib`. Delete any older WatusiCrack copies first so only one copy is loaded.
4. Launch WhatsApp from LiveContainer. Force-quit LiveContainer and reopen it if you added the dylib while the app was running.

## Non-jailbroken / LiveContainer: Sentinel patch

On non-jailbroken iOS (including iOS 26 under LiveContainer), Watusi 2.0's Sentinel guard comparisons cannot be patched in memory: modifying `Watusi.dylib` executable pages causes a code-signing `Invalid Page` termination. Patch the matching `Watusi.dylib` on disk and re-sign it before injecting it instead:

```sh
python3 scripts/patch-watusi.py /path/to/Watusi.dylib -o Watusi.patched.dylib
# signs with ldid or codesign automatically when available; otherwise:
ldid -S -Cadhoc -Hsha256 Watusi.patched.dylib
# or on macOS:
codesign --force --sign - --timestamp=none Watusi.patched.dylib
```

The script verifies every expected instruction against the Watusi 2.0 sideload (`0xf942d508`) or jailbreak (`0xf9453908`) layout and refuses to touch mismatched builds. It patches the Sentinel helper and the guard comparisons in `scripts/sentinel-patches.txt`. Put the signed patched `Watusi.dylib` in `Payload/WhatsApp.app/` (replacing the original) before signing/installing the IPA, and keep `WatusiCrack.dylib` injected as well for licence UI, settings and hidden-chat hooks.

`WatusiCrack.m` also installs standalone `WSHiddenChatsPredicates` hooks (`hiddenChatJIDs`, `hiddenStatusChatsFilterPredicate`, `setHiddenJIDsProvider:`) so hidden chats stay filtered even if those Sentinel guards are not bypassed.

## Install a `.deb` (jailbroken devices)

Install the package with Sileo, Zebra, Filza, or `dpkg`, then relaunch WhatsApp:

- Rootful: `com.devilapi.watusicrack_<version>_iphoneos-arm.deb`
- Rootless: `com.devilapi.watusicrack_<version>_iphoneos-arm64.deb`

The package places `WatusiCrack.dylib` and its filter plist in `Library/MobileSubstrate/DynamicLibraries` (under `/var/jb` for rootless).
