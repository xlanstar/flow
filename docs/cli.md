# Command line

> Open videos from the terminal with `flow`, send Commands to a running Flow, and use `flow://` links.

```sh
flow movie.mkv                      # play, from where it last stopped
flow --start=1:30 movie.mkv         # start at 1 min 30 s
flow --pause --fullscreen movie.mkv # full screen, stopped at the first frame
flow https://example.com/movie.mp4  # open a URL
flow -c seek -10                    # back 10 seconds
```

`flow` hands the file to Flow and exits. It launches Flow if needed; a running Flow replaces the video it plays, as when a file is opened from Finder.

## Installation

- Homebrew: [the Cask](installation.md#homebrew) links it into `PATH`.
- DMG: the tool is inside the app; link it yourself:

  ```sh
  sudo mkdir -p /usr/local/bin
  sudo ln -sf /Applications/Flow.app/Contents/Helpers/flow /usr/local/bin/flow
  ```

The `flow` formula in homebrew/core also installs a `flow` command, so only one of the two can be linked into `PATH`.

## Options

```
flow [options] <file|url>
flow --command <command> [<argument>...]
```

| Option | Description |
| --- | --- |
| `--start=<time>` | Start position as `[[hh:]mm:]ss[.ms]` (as in mpv); past the end, playback stops at the end. Without it, Flow resumes from the [playback history](settings.md#playback-history) |
| `--pause` | Stop at the first frame |
| `--fullscreen` | Enter full screen |
| `-c`, `--command` | Run a Command; see [Command](#command) |
| `-h`, `--help` | Show help |

- One file or URL at a time. Relative paths resolve against the current directory. An argument with `://` is a URL, whose scheme must be in [`playback.schemes`](properties.md#playback).
- Options may follow the file; everything after `--` is a file.
- Exit status: `0` handed to Flow, `64` invalid arguments, `66` no such file or a directory, `69` Flow.app not found or not opened. If the file cannot be played, Flow shows the error; the exit status does not tell.

`flow` opens the Flow.app it is in (`Contents/Helpers/`), else the one registered with the system.

## Command

The arguments after `--command` (`-c`) form one command line, written as in [`input.conf`](settings.md#inputconf). `flow` sends it to the running Flow and exits once it has run:

```sh
flow -c pause                       # pause
flow -c cycle playback.paused       # play or pause
flow -c seek 90 absolute            # go to 1 min 30 s
flow -c add audio.volume -5         # volume down by 5
flow -c set video.sync audio        # set a Property
flow -c set sub.track no            # turn subtitles off
flow -c cycle sub.track             # next subtitle track
flow -c "cycle window.fullscreen"   # the whole line may be quoted
```

- Commands are `seek`, `set`, `add`, `cycle`, `play`, `pause`, `stop`, `frame-step`, `playlist-prev`, `playlist-next`, and those modules register. For their arguments see [Key bindings](architecture/player-api.md#key-bindings).
- `--command` must come first and takes no file or other option. All that follows belongs to the command, so arguments may start with `-` (`seek -10`).
- The arguments are joined with spaces, then parsed as in `input.conf`, so quote a value with spaces inside the line: `flow -c 'set <property> "a b"'`.
- The command must be one line without control characters and at most 4096 bytes of UTF-8; anything else is an invalid argument.
- It does not launch Flow.
- Exit status: `0` done, `1` invalid or failed command (the error goes to stderr, with the same text as in [MCP](mcp.md#tools)), `64` invalid arguments, `69` Flow is not running, `74` communication with Flow failed.

At launch, Flow makes the Unix socket `dev.lanstar.flow.sock` in the user's temporary directory (`getconf DARWIN_USER_TEMP_DIR`, which only that user can access), and removes it on quit. It accepts connections from the same user only.

- A connection sends one line; Flow runs it and answers `ok` or `error: <message>`.
- A line over 4096 bytes gets `error: command too long`. A connection that has not sent its line within 2 seconds is closed.
- With two Flows open, the one launched last receives Commands. When it quits, the socket goes with it and the first does not take over: `flow -c` reports that Flow is not running until you restart Flow.

## Flow.app launch arguments

These go to Flow.app itself, not to `flow`. Quit Flow first:

```sh
open -a Flow --args --module ~/Developer/Example.flowmodule
```

| Argument | Description |
| --- | --- |
| `--module <directory>` | Load an uninstalled third-party module (an extracted `.flowmodule` bundle) for this run only, in place of an installed one with the same id. May be repeated. Relative paths resolve against the working directory, which is `/` with `open`. See [External modules](architecture/modules.md#external-modules) |
| `--safe-mode` | Load no external modules; holding ⇧ at launch does the same |

## URL scheme

`flow` passes the file and options to Flow as a `flow://open` link, which other programs and web pages can use too:

```
flow://open?url=<URL>&start=<seconds>&pause=1&fullscreen=1
```

| Parameter | Description |
| --- | --- |
| `url` | Required. A percent-encoded absolute URL; `file:///...` for a local file |
| `start` | Start position in seconds, >= 0 |
| `pause` | `1`, `true`, or `yes` stops at the first frame |
| `fullscreen` | `1`, `true`, or `yes` enters full screen |

Invalid and unknown parameters are ignored; a link without `url` does nothing. Because web pages can open links, a link cannot run Commands, change other Properties, or install a `.flowmodule` from a URL. Commands go only through the socket above.

### Install a module

```
flow://install?id=<module id>
```

Downloads the module with that `id` from [Community Modules](https://flow.lanstar.dev/modules) and shows it in the settings window, where you confirm the install. An id that is not listed shows an error, and a link opened while another install waits only shows that one.
