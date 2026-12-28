# WatusiCrack handoff prompt

Use the following prompt when handing this repository to another coding agent:

---

You are taking over maintenance of **WatusiCrack**, a public multiversion runtime tweak for **Watusi 2.0 / WhatsApp 26.49.75** (`net.whatsapp.WhatsApp`).

Repository: `https://github.com/devilAPI/WatusiCrack`

## Current state

- Source: `WatusiCrack.m` (Objective-C runtime hooks and `WSFlagsStore` state overrides).
- Build: `./build.sh` produces `build/WatusiCrack.dylib` (arm64, min iOS 15.5, install name `@executable_path/WatusiCrack.dylib`).
- Packaging: `./scripts/package-deb.sh build/WatusiCrack.dylib dist 1.0.0` produces rootful `iphoneos-arm` and rootless `iphoneos-arm64` (`/var/jb`) packages with filter bundle `net.whatsapp.WhatsApp`.
- CI: `.github/workflows/build.yml` builds and ad-hoc signs on `macos-15` with `brew install ldid-procursus`, packages both `.deb` variants on Ubuntu, uploads artifacts, and publishes a GitHub Release on `v*` tags.
- Release: `v1.0.0` is published with `WatusiCrack.dylib`, both `.deb` packages, and `SHA256SUMS`.
- Documentation: `README.md` covers local build, CI, IPA injection, LiveContainer, and jailbroken rootful/rootless installation.

## Verified

- Local arm64 Mach-O build, install name, minimum iOS version, and SHA-256 ad-hoc code signature.
- Rootful and rootless package contents and metadata.
- Published release asset checksums.
- Runtime client validation checks the loaded `Watusi.dylib` image identity, required classes, exact Objective-C method type encodings, and IMP ownership before installing hooks. Unsupported images are left untouched.

## Remaining work

- Device runtime testing in a sideloaded IPA and in LiveContainer has not been done in this environment.
- Verify the full Watusi settings UI, license locks, themes, fonts, flags sync, and purchase prompts on a real device.
- If Watusi 2.x changes any required classes or method signatures, update the hook specifications in `WatusiCrack.m` while preserving the multiversion validation approach and avoiding fixed offsets or code-byte checks.
- Keep the public README and repository description explicitly multiversion.

## Build commands

```sh
./build.sh
```

On Linux with an iPhoneOS SDK:

```sh
IOS_SDK=/path/to/iPhoneOS.sdk LDID=/path/to/ldid ./build.sh
```

Package:

```sh
./scripts/package-deb.sh build/WatusiCrack.dylib dist 1.0.0
```

## Constraints

- Keep hook installation gated on validating every required class and method signature before making any runtime changes.
- Do not add fixed addresses, UUID checks, fixed binary sizes, or code-byte checks.
- Keep rootful and rootless packaging, CI artifact uploads, and `v*` release publishing working.
- Keep public documentation focused on supported runtime behavior, building, packaging, and installation; omit source-analysis terminology and references to other projects.
- Do not commit local build output (`build/`, `dist/`).

---
