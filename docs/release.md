# Releasing SignalBar (native, macOS)

Everything runs locally on this Mac — no CI, no GitHub Actions secrets.
Same manual-publish model the old Tauri app used (build + sign locally,
then upload by hand to admin.dangkhoabach.vn): only the build tooling
changed (`xcodebuild`/`codesign`/Sparkle instead of `cargo tauri build`/
`tauri-plugin-updater`'s minisign).

No Apple Developer Program membership (the $99/year one) exists for this
project, same as the old Tauri build — so there's no Developer ID signing
and no notarization here. Builds are **ad-hoc signed** instead (free,
built into Xcode/`codesign`), which means end users have to allow the first launch in System
Settings → Privacy & Security → Open Anyway (on macOS 15 and later
right-click → Open no longer gets past Gatekeeper's "unidentified
developer" warning). If a paid
membership is ever added later, `scripts/release.sh` would need a real
Developer ID identity + `xcrun notarytool` step added back in.

## One-time setup

1. **Sparkle EdDSA keypair** — already generated (2026-08-30) under the
   Keychain's default `ed25519` account; `SUPublicEDKey` in
   `SignalBarApp/Info.plist` is already the real public key. Nothing to do here unless that key is ever
   rotated.
2. **`create-dmg`** — styles the installer DMG's Finder window (icon layout,
   Applications drop link) instead of a bare `hdiutil` copy:
   ```bash
   brew install create-dmg
   ```
   No custom background image — a dark particle-network image was tried
   (`scripts/generate-dmg-background.py`) but Finder always draws icon name
   labels in black with no way to override that, so "SignalBar"/
   "Applications" were essentially unreadable against it. Back to Finder's
   plain default background, where the labels are legible.

## Cutting a release

```bash
./scripts/release.sh
```

Prompts for the version (e.g. `2.0.1`; Enter keeps the current one), writes
that exact string into both `CFBundleShortVersionString` and
`CFBundleVersion` in `SignalBarApp/Info.plist`, then runs: `swift test` →
app tests → ad-hoc-signed universal Release build → one copy per chip (`ditto --arch`) → a DMG and
Sparkle signature for each. Output lands in `release-output/<version>/`
(gitignored): a `.dmg` and its `.sig` per chip (`-AppleSilicon`, `-Intel`) (the raw EdDSA signature, ready to
paste as-is).

The version must be `MAJOR.MINOR.PATCH` and not lower than the current one
(Sparkle would never offer a lower one). If anything fails after the
version was written, `Info.plist` is restored, so a failed run never
leaves a version behind that was never released.

Both version fields are always set identically — an earlier version of
this script split the input into a 2-component marketing version plus a
separate build number (`2.0.1` → version `2.0`, build `1`), which meant a
second release sharing the same `MAJOR.MINOR` reused the exact same
`CFBundleVersion` as the first, so Sparkle could never tell the two apart
and kept reporting an update as available even once the user was already
on the latest DMG.

## Uploading a release

Not automated — go to **admin.dangkhoabach.vn → Apps → signalbar →
Republish**, tick macOS (Apple Silicon) and macOS (Intel), then upload:

| Platform | Installer file | Sparkle signature (.sig) |
|---|---|---|
| macOS (Apple Silicon) | `SignalBar-<version>-AppleSilicon.dmg` | `SignalBar-<version>-AppleSilicon.dmg.sig` |
| macOS (Intel) | `SignalBar-<version>-Intel.dmg` | `SignalBar-<version>-Intel.dmg.sig` |

Leave "Updater bundle"/"Signature (.sig)" (the Tauri-format fields) empty —
those are for the retired Tauri build only. The admin panel writes
`updates.dangkhoabach.vn/signalbar/appcast.xml` from the Sparkle fields,
which `SUFeedURL` in `Info.plist` points at.

`SUEnableAutomaticChecks` is deliberately **absent** from `Info.plist` and
must stay that way: with the key unset, Sparkle asks the user on first launch
whether it may check automatically, and the answer is theirs to change under
Settings → Updates. Pinning it to `true` (as an early version of this project
did) skipped that consent prompt and phoned home daily without ever asking;
pinning it to `false` decides "no" on the user's behalf just as silently.
`SUScheduledCheckInterval` (once a day) only applies once they have said yes.

## Tag and GitHub release

Once the DMG is on the admin panel, tag the commit that set the version (never a later
commit) and publish a GitHub release from that tag:

```bash
git tag v<version> <commit>
git push origin v<version>
```

On github.com/dangkhoabach/SignalBar/releases/new pick that tag, title it
`SignalBar <version>` and write the English release notes, then an Install paragraph
(**Open Anyway** on first launch and **Check for Updates…** for an installed copy) and each
DMG's SHA-256. Attach the same two DMGs (`SignalBar-<version>-AppleSilicon.dmg`, `SignalBar-<version>-Intel.dmg`) that went to the admin panel, not a
rebuild, and check that the SHA-256 GitHub shows for each asset matches. Older versions get
no GitHub release. Sparkle keeps reading the appcast on `updates.dangkhoabach.vn`; the
GitHub release is for people who find the app through the repository.

## Build settings worth knowing

Set on the project/target in `SignalBar.xcodeproj` (open it in Xcode to change):

- **Sparkle is pinned to an exact version** (`2.11.1`) in the package reference, like the
  SSH stack in `SignalBarCore/Package.swift`: this is the update framework, and an open
  range let a routine build move it from 2.9.6 to 2.10.0 with no review step. Bumping is a
  deliberate edit that comes with re-reading Sparkle's release notes, and with updating
  `SPARKLE_VERSION` and `SPARKLE_SHA256` in `scripts/release.sh`: the tool that signs an
  update is the same version as the framework that checks it.
- `SWIFT_EMIT_LOC_STRINGS = YES`: the compiler writes every SwiftUI string literal with the
  exact runtime key it will look up (an Int interpolation is `%lld`, a String is `%@`). The
  catalog was hand-written before this was on and every interpolated key used `%@`, so its
  translations for any number never matched at runtime.
- `ENABLE_HARDENED_RUNTIME = NO`, `CODE_SIGN_STYLE = Automatic`: ad-hoc builds have no Team
  ID, and Hardened Runtime's library validation would reject the embedded Sparkle.framework.
  `release.sh` overrides to Manual + ad-hoc identity on the command line.
- `SUPublicEDKey` in `Info.plist` is the public half of the EdDSA keypair generated
  2026-08-30 with Sparkle 2.6.4's `generate_keys`; the private half lives only in this
  Mac's login Keychain ("Private key for signing Sparkle updates"). There is no CI release
  path and no `SPARKLE_ED_PRIVATE_KEY` secret — `scripts/release.sh` is the whole process.
