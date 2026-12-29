# Signing and local build

## 1. Signing

| Build | Signature | Hardened Runtime | Gatekeeper |
| --- | --- | --- | --- |
| Local | Ad hoc (`CODE_SIGN_IDENTITY: "-"`) | Off: the archive has no `get-task-allow`, so Instruments could not attach with it on | Must be allowed under System Settings > Privacy & Security |
| Release | Developer ID and notarization | On: `scripts/sign.sh` enables it when signing again | Passes |

- **Build and signing are separate.** `scripts/build.sh` only builds, with ad hoc signatures, so Instruments can profile the app directly. `scripts/sign.sh` signs a copy with Developer ID, from the inside out. It does not use an Xcode export, so Xcode needs no Team setting.
- **Entitlements**: only `com.apple.security.cs.disable-library-validation` (`Apps/FlowMac/FlowMac.entitlements`, set by `CODE_SIGN_ENTITLEMENTS` in `project.yml`). It lets Flow load dylibs in-process that Flow did not sign, such as those the user installs with Homebrew (`docs/architecture/modules.md#module-model`). The ad hoc build already has it. `scripts/sign.sh` keeps it with `--preserve-metadata=entitlements` and fails if the result differs from that file. Do not add `allow-jit`.
- **Bundle ID**: `dev.lanstar.flow`.
- **`flow-module` and `flow-module-conformance`**: `scripts/build.sh` builds them with SwiftPM (arm64, Release). `scripts/sign.sh` signs them with Developer ID and Hardened Runtime and packages both in `flow-module-<version>.zip`:
  - `flow-module`: identifier `dev.lanstar.flow-module`, no entitlements
  - `flow-module-conformance`: identifier `dev.lanstar.flow-module-conformance`. `packaging/flow-module-conformance.entitlements` turns off library validation, because it loads ad hoc signed modules as Flow.app does
- The DMG is stapled. A zip or a bare executable cannot be, so Gatekeeper looks up its notarization ticket online.

## 2. Local build

To reproduce a CI failure locally:

```sh
scripts/build-ffmpeg.sh
scripts/build-libass.sh
scripts/build-dav1d.sh
scripts/build-libsmb2.sh
scripts/build-glslang.sh
scripts/build.sh                  # regenerates the project; builds the app and both tools, ad hoc signed
scripts/sign.sh                   # signs and packages the DMG and the zip; --no-notarize skips notarization
```

Output in `build/release/`:

| Path | Content |
| --- | --- |
| `Flow.xcarchive` | Archive with dSYMs |
| `Flow.app`, `flow-module`, `flow-module-conformance` | Ad hoc signed |
| `signed/Flow.app`, `signed/tools/` | The same app and tools, signed with Developer ID |
| `Flow-<version>.dmg`, `flow-module-<version>.zip` | Release packages |

`scripts/sign.sh` uses the only Developer ID Application identity in the keychain and the notarytool profile `notary`. Override them with `TEAM_ID` and `NOTARY_PROFILE`.

The app contains:

- `Contents/Frameworks/`: FFmpeg, FriBidi, and libsmb2 as dynamic frameworks (LGPL)
- `Contents/Helpers/flow`: the command line tool (`docs/cli.md`), signed with Hardened Runtime by `scripts/sign.sh`, like the frameworks
- `Contents/Resources/Licenses/`: `LICENSE`, `NOTICE`, `THIRD_PARTY_NOTICES.md`, and the texts in `Vendor/Licenses/`. `scripts/build.sh` compares them with their sources through `scripts/check-licenses.sh` and fails on a missing or different file. A new library in `Vendor/Licenses/` needs its own folder reference in `project.yml`
