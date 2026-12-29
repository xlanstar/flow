# Installation

> Install Flow with Homebrew or a DMG, update or remove it, and build it from source.

## Requirements

- macOS 26 or later
- Apple Silicon; Intel Macs are not supported

## Homebrew

```sh
brew install --cask xlanstar/tap/flow
```

Keep `--cask`: homebrew/core has an unrelated formula named `flow`. The two conflict, because the Cask links the [command line tool `flow`](cli.md) into `PATH`.

The Cask also installs the `vapoursynth` formula, with Python, which runs [VapourSynth](architecture/modules.md#vapoursynth) scripts.

## DMG

1. Download `Flow-<version>.dmg` from [GitHub Releases](https://github.com/xlanstar/flow/releases/latest).
2. Open it and drag `Flow.app` to `Applications`.

The app is signed and notarized, so it opens without a warning. Link the command line tool [yourself](cli.md#installation). To run VapourSynth scripts, also install VapourSynth:

```sh
brew install vapoursynth
```

## Updates

Flow doesn't update itself.

- Homebrew: `brew upgrade --cask flow`
- DMG: download the new version and replace `/Applications/Flow.app`

## Uninstall

```sh
brew uninstall --cask flow          # the app and flow
brew uninstall --zap --cask flow    # also settings and playback history
brew uninstall vapoursynth          # if nothing else needs it
```

If you installed the DMG, delete `/Applications/Flow.app` and your `flow` link. To remove settings and playback history too, delete:

- `~/.config/flow/`
- `~/Library/Application Support/dev.lanstar.flow/`
- `~/Library/Preferences/dev.lanstar.flow.plist`
- `~/Library/Saved Application State/dev.lanstar.flow.savedState`

## Build from source

Requires Xcode (the version in `.xcode-version`) and `brew install xcodegen meson ninja cmake`. If Xcode lacks the Metal Toolchain, run `xcodebuild -downloadComponent MetalToolchain`.

```sh
git clone https://github.com/xlanstar/flow.git
cd flow

# C libraries, built into Vendor/
scripts/build-ffmpeg.sh
scripts/build-libass.sh       # with FreeType, HarfBuzz and FriBidi
scripts/build-dav1d.sh
scripts/build-glslang.sh      # with SPIRV-Cross
scripts/build-libsmb2.sh

scripts/build.sh              # build build/release/Flow.app
scripts/install.sh            # or build and install it with Homebrew
```

- `scripts/install.sh` installs through the local tap `local/flow` and links `flow` into `PATH`. Run it again to reinstall; remove it with `brew uninstall --cask local/flow/flow`.
- To develop, run `scripts/generate-project.sh`, open `Flow.xcodeproj` and run the `FlowMac` scheme. Generate the project again after changing `project.yml` or adding or removing files. The first build asks you to trust the Metal build tool plugin.
- Local builds are ad hoc signed, for your own Mac. Another Mac needs approval in `System Settings > Privacy & Security`.

## flow-module

`flow-module` is the command line tool for [writing modules](module-sdk.md). Its version matches Flow's.

```sh
brew install xlanstar/tap/flow-module
brew upgrade flow-module
brew uninstall flow-module
```

`flow-module build` needs a Swift 6.2 toolchain or later (Xcode or the Command Line Tools). `flow-module run` needs Flow installed, or its path in `--app`.

## Troubleshooting

- Flow shows an error and plays nothing: check the [requirements](#requirements).
- Logs: `log stream --predicate 'subsystem == "Flow"'`
- Report a problem: [GitHub Issues](https://github.com/xlanstar/flow/issues)
