# Aparté

Aparté is a macOS background agent that pauses your music and videos while you dictate, then resumes what it paused. It reacts to dictation apps such as [Typeless](https://www.typeless.com), not to calls in Meet or Zoom.

It pauses media instead of muting the Mac, and leaves anything you paused yourself alone.

## What it supports

| What | Support |
|---|---|
| macOS | 14 or later. I use it on macOS 27 with an Apple silicon Mac. CI builds and tests it on macOS 15. Other versions and Intel Macs are untested. |
| Dictation apps | Typeless by default. For any other app, [set its bundle ID](#use-another-dictation-app). |
| Spotify and Music | Paused and resumed through AppleScript. I use it with Spotify and have not tested Music. |
| Google Chrome | Every tab of every window and profile. Installed web apps, such as YouTube, need [`media-control`](https://github.com/ungive/media-control). |
| Other Chromium browsers | [Add their bundle ID](#settings). They must support Chrome's AppleScript commands. Untested. |
| Other apps | Only the app that macOS shows in Now Playing, and only with `media-control` installed. Aparté has paused Plex and VLC this way. |

## Install

There is no prebuilt download. You build Aparté from source, which takes less than a minute on my Mac.

1. Install [Xcode](https://developer.apple.com/xcode/) 16 or later, or its command line tools: `xcode-select --install`.
2. Optional: install `media-control` with [Homebrew](https://brew.sh). Without it, Aparté handles only Spotify, Music and Chrome tabs.

   ```sh
   brew install media-control
   ```

3. Build and start Aparté:

   ```sh
   git clone https://github.com/loiic-v/aparte-macos.git
   cd aparte-macos
   scripts/install.sh
   ```

4. Grant the [permissions](#permissions) below.
5. Play something and dictate, or test without dictating: `~/.local/bin/aparte cycle 5` pauses everything, then resumes it after 5 seconds. Started this way, it uses your terminal's permissions, not the agent's.

The script installs these files, without `sudo`:

- `~/.local/bin/aparte`, the program
- `~/Library/LaunchAgents/com.loiic-v.aparte.plist`, which starts Aparté at login
- `~/Library/Logs/aparte.log`, the log

`scripts/install.sh --no-start` installs the same files without starting Aparté now. That includes the LaunchAgent, so Aparté starts at your next login. It does not check what is running: a copy of Aparté that already runs, even from another home folder, keeps running.

The script changes nothing if `~/.local/bin/aparte` is another program, if Aparté already runs from another home folder, or if macOS does not stop the running copy. If everything is installed but macOS does not start Aparté, the script says so and exits with an error.

To update, run `git pull`, then `scripts/install.sh` again. If the program changed, it has a new signature and macOS asks for the Automation permissions again.

## Permissions

Aparté needs no microphone access and records no sound. It asks macOS which app is using the microphone.

**Automation.** macOS asks whether `aparte` may control Chrome, Spotify and Music. Aparté needs this to pause and resume them. The question appears when Aparté starts or when one of these apps opens. To change your answer, open System Settings > Privacy & Security > Automation > aparte.

**JavaScript in Chrome.** In Chrome, turn on View > Developer > Allow JavaScript from Apple Events, in each profile you watch videos in. Aparté needs this to find and pause the videos in each tab. The setting has a cost: any app that you allow to control Chrome can then run JavaScript in your open pages. If you leave it off, Aparté can still pause Chrome's current media through `media-control`, but does not resume it.

**Typeless.** Turn off its "Mute audio when dictating" option. If a dictation stops within about half a second, Typeless can leave the Mac muted.

## Privacy

Aparté makes no network requests. The log stays on your Mac. It records when each dictation starts and stops, and the domain names of open Chrome tabs that contain media. Aparté never deletes or shortens it.

## Settings

Aparté works without a settings file. To change something, create `~/.config/aparte/config.json` with only the keys you need:

| Key | Default | Effect |
|---|---|---|
| `dictationBundleIDs` | `["now.typeless.desktop"]` | Apps whose microphone use counts as dictation. Helper processes such as `now.typeless.desktop.helper` match too. |
| `resume` | `true` | Resume media after dictation. |
| `resumeDelay` | `0.1` | Seconds to wait after the microphone closes. |
| `spotify`, `music`, `chrome` | `true` | Control these apps directly. If you turn one off, Now Playing can still pause it. To leave it alone, turn off `nowPlaying` too. |
| `chromeBundleIDs` | `["com.google.Chrome"]` | Chromium browsers to control. |
| `nowPlaying` | `true` | Control other apps through `media-control`. |
| `mediaControlPath` | `null` | Path to `media-control`, if it is not in `/opt/homebrew/bin` or `/usr/local/bin`. |

Then restart Aparté:

```sh
launchctl kickstart -k gui/$(id -u)/com.loiic-v.aparte
```

The `APARTE_CONFIG` environment variable points to another file, but only for commands you run in that shell, such as `aparte cycle`. The background agent does not see variables set in a shell, even after `kickstart`.

### Use another dictation app

Start a dictation in the app, then run `~/.local/bin/aparte status` while it listens. Copy the bundle ID shown with `input=true` into `dictationBundleIDs`. If it ends in `.helper`, leave that part out:

```json
{ "dictationBundleIDs": ["com.example.dictation"] }
```

## Uninstall

```sh
scripts/uninstall.sh
```

This stops Aparté and removes the program and its LaunchAgent. It has the same safeguards as the install: if macOS does not stop Aparté, it deletes nothing. To delete the settings and log too:

```sh
rm -r ~/.config/aparte ~/Library/Logs/aparte.log
```

macOS may still list `aparte` under Automation. You can turn its permissions off there.

## Known limits

- Aparté cannot reach a video embedded from another site (a cross-origin iframe) or inside a shadow DOM with JavaScript. Now Playing may still pause it, but does not resume it in Chrome.
- Aparté skips muted videos on purpose.
- Chrome has 250 ms to answer for each tab. After 2 tabs time out, Aparté stops looking and tries those tabs last at the next dictation.
- Aparté ignores Chrome instances started with `--user-data-dir`, as test tools do.
- macOS asks for the Automation permissions again after an update that changes the program, because it has no Apple Developer signature.

## If something does not pause

Run `~/.local/bin/aparte status`. It shows whether Aparté sees the dictation, which Chrome instance it controls and what Now Playing reports. Then read the last lines of `~/Library/Logs/aparte.log`: a missing permission appears there as `Automation permission denied` or `tabs refused JavaScript`.

## How it works

Aparté listens to CoreAudio, which reports when a process starts or stops capturing the microphone. When a dictation app starts, it asks each media source in turn to pause and records what was playing. When the microphone closes, it resumes only that, and only if it is still paused.

In Chrome, Aparté lists all tabs, then runs a short script in each one that pauses the audible videos and marks them. Tabs that had media at the previous dictation go first. On my Mac with 9 tabs open, a Twitch tab paused about 0.1 s after the dictation started and played again about 0.3 s after it ended.

For other apps, Now Playing resumes an app only if it still owns the media controls. Chrome itself is the exception: its play command restarts every paused video, including ones you paused, so Aparté never sends it.

## Development

```sh
swift test                 # needs Xcode; the command line tools have no XCTest
scripts/test-install.sh    # installs and uninstalls in temporary folders, without starting Aparté
```

`Sources/AparteCore` holds the logic covered by the tests. `Sources/aparte` holds the CoreAudio, AppleScript and `media-control` code and the command line. `aparte js` and `aparte js resume` print the scripts that run in Chrome.

## Licence

[MIT](LICENSE)
