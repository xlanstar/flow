# CI and Homebrew

## 1. CI

Pushing a `v<version>` tag runs `.github/workflows/release.yml` (runner `xcode-27`):

1. Check that the tag matches `MARKETING_VERSION` and extract the `[<version>]` section of `CHANGELOG.md`; stop if either fails
2. Build FFmpeg, libass, dav1d, libsmb2, and glslang with SPIRV-Cross (`scripts/build-{ffmpeg,libass,dav1d,libsmb2,glslang}.sh`), cached by the hash of each script, `scripts/lib/vendor.sh`, and `.xcode-version` (FFmpeg also by `scripts/ffmpeg-symbols.txt` and `scripts/ffmpeg-hls.patch`), since the scripts rebuild for another Xcode. libass and dav1d need meson and ninja; libsmb2 and glslang need cmake and ninja
3. Import the signing certificate and the notarytool credentials into a temporary keychain
4. Run `scripts/generate-project.sh`, `scripts/build.sh`, and `scripts/sign.sh` for Flow.app, `flow-module`, and `flow-module-conformance`
5. Create the GitHub Release with the DMG, `flow-module-<version>.zip`, and the source tarball and `BUILD_CONFIG.txt` of each LGPL library (FFmpeg, FriBidi, libsmb2). Only the highest version is marked Latest, so a backport does not replace it
6. Highest version only: update the tap (§3) in the separate `tap` job, which can be rerun alone
7. Highest version only: deploy the website. The `website` job calls `.github/workflows/website.yml` with the tag, so a backport does not replace the site with older docs

`check.yml` runs on PRs and pushes to `main`:

| Job | Checks |
| --- | --- |
| `prek` | The prek hooks, except `website/` |
| `test` | `scripts/test.sh` |
| `conformance` | The conformance scenarios for the C, Objective-C, Swift, and Rust modules; the Rust job also checks `SDK/rust` |
| `catalog` | `flow-module catalog lint community/modules.json` |
| `website` | Build, the prek hooks of `website/`, `bun test`, and the Playwright smoke tests |

`website-preview.yml` uploads an undeployed Worker version for PRs from this repository that change the website or its content. The URL, `pr-<number>-….workers.dev`, is in the job summary. It uses the same Cloudflare secrets.

To deploy the website by hand: Actions › Website › Run workflow, and choose a branch or tag under "Use workflow from". Deploying `main` also publishes docs and `Benchmarks/History/` that are not released. The download button is off while the version is `0.0.0`.

To reproduce a CI failure locally, see [`signing.md`](signing.md) §2.

## 2. Secrets

| Secret | Content |
| --- | --- |
| `DEVELOPER_ID_P12` | `.p12` with the Developer ID Application certificate and private key, base64 |
| `DEVELOPER_ID_P12_PASSWORD` | Password of the `.p12` |
| `NOTARY_KEY` | Content of the App Store Connect API key (`.p8`) |
| `NOTARY_KEY_ID` | API key ID |
| `NOTARY_ISSUER_ID` | Issuer ID |
| `TAP_DEPLOY_KEY` | Private key of a deploy key with write access to `xlanstar/homebrew-tap` |
| `MODULE_SDK_DEPLOY_KEY` | Private key of a deploy key with write access to `xlanstar/flow-module-sdk` (§4) |
| `CARGO_REGISTRY_TOKEN` | crates.io API token with scope `publish-update`, limited to `flow-module-sdk` and `flow-module-sdk-sys` (§5) |
| `CLOUDFLARE_API_TOKEN` | Permissions Workers Scripts:Edit and Zone:Workers Routes:Edit (`lanstar.dev`) |
| `CLOUDFLARE_ACCOUNT_ID` | Cloudflare account of the Worker and `lanstar.dev` |

```sh
# Keychain Access › My Certificates › export Developer ID Application as .p12
base64 -i DeveloperID.p12 | gh secret set DEVELOPER_ID_P12
gh secret set DEVELOPER_ID_P12_PASSWORD
# App Store Connect › Users and Access › Integrations › Team Keys, role Developer
gh secret set NOTARY_KEY <AuthKey_<id>.p8
gh secret set NOTARY_KEY_ID --body <id>
gh secret set NOTARY_ISSUER_ID --body <issuer>
# Each key writes one repository and does not expire; delete the private key once it is a secret
for pair in homebrew-tap:TAP_DEPLOY_KEY flow-module-sdk:MODULE_SDK_DEPLOY_KEY; do
  ssh-keygen -q -t ed25519 -N '' -C xlanstar/flow -f key
  gh repo deploy-key add key.pub -R "xlanstar/${pair%%:*}" --allow-write --title xlanstar/flow
  gh secret set "${pair#*:}" <key
  rm key key.pub
done
# crates.io › Account Settings › API Tokens. The crates do not exist before the first publish: create them with a
# publish-new token, then replace it with a publish-update token limited to the two crates
gh secret set CARGO_REGISTRY_TOKEN
# Cloudflare › My Profile › API Tokens
gh secret set CLOUDFLARE_API_TOKEN
gh secret set CLOUDFLARE_ACCOUNT_ID --body <account-id>
```

## 3. Homebrew

- The templates are `packaging/homebrew/flow.rb` (Cask) and `packaging/homebrew/flow-module.rb` (formula). CI fills in `@VERSION@` and `@SHA256@` and commits both to the tap as `Casks/flow.rb` and `Formula/flow-module.rb`, in one commit `flow <version>`. Change only the templates, never the tap.
- `scripts/install.sh` installs a local build with the same Cask template through the local tap `local/flow`, which tests the template before a release.
- The SHA-256 is of the published DMG and zip, the files users download. `brew style` checks both files before the commit.
- The formula installs the prebuilt, notarized `flow-module` and `flow-module-conformance` from the zip; it does not build from source.
- Only the latest series updates the tap: a backport would downgrade the Cask and the formula.
- homebrew/core has a formula that is also named `flow`. Pass `--cask` to `brew`, as `brew install flow` installs that formula. The Cask links the command line tool `flow` into `PATH` with `binary`; the formula's command has the same name, so the two cannot be linked at once.

## 4. Module SDK

`.github/workflows/module-sdk.yml` mirrors the SDK when `Packages/ModuleSDK` changes on `main`, or by Run workflow on `main`. It is independent of Flow's releases:

1. `git subtree split --prefix=Packages/ModuleSDK`, pushed to `main` of [`xlanstar/flow-module-sdk`](https://github.com/xlanstar/flow-module-sdk). The same history splits into the same commits, so every push is a fast-forward
2. If that repository has no tag for `Packages/ModuleSDK/VERSION`, tag the split commit with it, without `v` (such as `0.1.0`). An existing tag never moves; if the SDK has changed since, the job only leaves a notice. To release SDK changes, bump `VERSION` (`docs/architecture/modules.md#sdk`)

- The repository is a read-only mirror: no PRs, no direct pushes. Make every change in `Packages/ModuleSDK`. If the mirror gets another commit, the push fails until its `main` is restored.
- Before the first sync, create the public repository `xlanstar/flow-module-sdk` empty (a README would make the push fail) and set `MODULE_SDK_DEPLOY_KEY` (§2).
- Before the first Flow release, sync once with Actions › Module SDK › Run workflow. The released `flow-module init` depends on the mirror's `VERSION` tag; without it, `flow-module build` fails.

## 5. Rust SDK

`.github/workflows/rust-sdk.yml` publishes the crates when `SDK/rust` changes on `main`, or by Run workflow on `main`. It is independent of Flow's releases:

1. For `flow-module-sdk-sys`, then `flow-module-sdk`: if crates.io lacks the version in `SDK/rust/VERSION`, run `cargo publish --locked`; otherwise only leave a notice. To publish changes, bump `VERSION`. The version and the crates' dependencies on each other in `SDK/rust/Cargo.toml` must match it (`scripts/check-sdk-version.sh`)
2. Without `CARGO_REGISTRY_TOKEN` (§2), publish nothing and leave a warning

- A version on crates.io cannot be changed or deleted, only yanked. The Rust job of `conformance` in `check.yml` runs `cargo publish --workspace --dry-run` first.
- If publishing fails midway (such as `flow-module-sdk-sys` published, `flow-module-sdk` failed), fix the cause and rerun the workflow; it continues from there.
- Publish once before the first Flow release. The released `flow-module init --lang rust` depends on that version on crates.io; without it, `flow-module build` fails.
