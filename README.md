# StudioLamp

**English** | [日本語](README.ja.md)

A macOS menu bar app that turns the **front status light (power LED) of a Mac Studio into a notification lamp**.
When tools such as Claude Code are waiting for permission, waiting for input, or hit an error, the lamp tells you
by how it glows. It also shows temperatures and fan speeds, and includes a response-wait timer, a widget, and
touch-to-mouse conversion for an external touch monitor.

> **Warning — please read**
> - The LED is controlled by writing to SMC keys (`LSLB` / `LSOO`) that Apple does not document.
>   This is unofficial: **use at your own risk**. It may stop working with future macOS or firmware updates.
> - Writing requires installing a root helper. The helper can write only these two keys and rejects
>   every other request. The app itself runs with normal user privileges.
> - Tested on **one machine only: Mac Studio (Mac16,9 / M4 Max) with macOS 27**.
> - The app's user interface is currently in Japanese only.

## Features

- **Notification lamp**: a different glow per state (pulse, blink, heartbeat, …). With several sessions, the most urgent one is shown
- **Claude Code integration**: register the bundled hook and permission prompts, input requests and completions appear on the lamp
- **Response-wait timer**: if you have not replied a set time (default 50 min) after Claude Code finished responding, you get a sound
  and a lamp signal — so you notice before the prompt cache expires. The time can be changed or turned off per folder
- **Widget**: the list of waiting sessions and their remaining time (display only)
- **Notifications from other tools**: a CLI (`lampctl`), a Unix socket, or a JSON file
- **Temperatures**: CPU / GPU / SoC / SSD and fan speeds (read-only; no fan control)
- **Touch monitor**: converts touches on an external touch monitor into mouse input (see tested hardware below)

## Requirements

- Tested only on Mac Studio (Mac16,9 / M4 Max) with macOS 27. Other models and OS versions have not been tested
- The temperature sensor map is based on measurements from this model
- Building requires Xcode (Swift 6). The deployment target is macOS 14, but only macOS 27 has been tested
- No external dependencies

## Setup

### 1. Build

```sh
./build.sh
```

By default this produces an **ad-hoc signed build without the widget**. For the widget, specify an Apple Development
certificate (a free Personal Team from an Apple ID is fine):

```sh
security find-identity -v -p codesigning     # find your certificate's SHA-1
STUDIOLAMP_SIGNING_IDENTITY=<SHA-1> STUDIOLAMP_TEAM_ID=<Team ID> ./build.sh
```

- **Run it from Terminal.app.** Signing triggers a keychain prompt; choose "Always Allow"
- The widget was confirmed to load when signed with a Team ID (it did not load with ad-hoc signing)
- If you keep signing with the same certificate, permissions such as Accessibility survive rebuilds

### 2. Install and launch

```sh
cp -R StudioLamp.app /Applications/ && open /Applications/StudioLamp.app
```

The widget is registered from the copy in `/Applications`. The app has no Dock icon; use the temperature item in the menu bar.

### 3. Drive the LED (optional, requires admin rights)

```sh
sudo ./scripts/install_helper.sh      # remove with: sudo ./scripts/uninstall_helper.sh
```

Without the helper, the lamp is shown only as an on-screen simulation (the app otherwise works normally).

Helper safety measures:
- Always restores the LED to fully on when it exits
- Restores the LED to fully on if the app has been silent for 10 minutes (so the light never stays off if the app crashes)
- Communicates only over a local Unix socket (`root:staff`, `0660`)

### 4. Connect Claude Code (optional)

```sh
cp scripts/claude-code-hook.py ~/.claude/studiolamp-hook.py
```

In `~/.claude/settings.json` under `hooks`, add the following command to these five events:
**`Notification`, `PermissionRequest`, `Stop`, `UserPromptSubmit`, `SessionEnd`** (keep your existing hooks and append).

```json
{"type": "command", "command": "/usr/bin/python3 ~/.claude/studiolamp-hook.py", "timeout": 5}
```

The hook prints nothing and always exits successfully, so it does not affect Claude Code's behavior.

### 5. Touch monitor (optional)

- **Tested with only one mobile monitor model, which uses an ELAN touch panel (USB ID `0x04F3:0x8512`).** Other devices have not been tested
- The current code looks only for this USB ID. To try another device, change the ID in `Sources/TouchBridgeCore/TouchBridgeEngine.swift`
- Requires **Accessibility** (to send mouse input) and **Input Monitoring** (to read touches). The touch card in the dashboard opens the relevant settings
- Uses one private macOS API call to hide the cursor while touching

## Sending notifications from other tools

```sh
bin/lampctl event waiting_permission --source my-tool --session abc --ttl 600
bin/lampctl clear --session abc
```

There are five states: `waiting_permission`, `error`, `waiting_input`, `finished`, `idle`. Each expires after its TTL,
so the lamp never keeps glowing if a clear is never sent. To use a file instead, replace
`~/Library/Application Support/StudioLamp/events.json` atomically (write a temp file, then rename); see
`Resources/events.sample.json` for the format. Glow patterns can be changed in `patterns.json`
(example: `Resources/patterns.sample.json`).

## Data and privacy

- **No network access at all** (no TCP ports are opened)
- Settings and input files live in `~/Library/Application Support/StudioLamp/`; touch diagnostic logs go to `~/Library/Logs/StudioLamp/`
- The hook records only the session ID, the working folder path and timestamps — never conversation content
- The widget receives only folder names, deadlines and whether a timer was stopped (no session IDs or full paths)

## Known limitations

- The response-wait timer may also be cancelled when a Claude Code session is resumed by a background notification (it restarts when the next response finishes)
- The widget may take up to about an hour to notice that the app has stopped
- Waits older than 12 hours are treated as abandoned and do not notify

## Acknowledgements

All code was written from scratch; no code from the projects below is included.

- [dkorunic/iSMC](https://github.com/dkorunic/iSMC) (GPL-3.0): used to understand how SMC reads work and to survey keys on real hardware
- [exelban/stats](https://github.com/exelban/stats), [zyvren/FanPilot](https://github.com/zyvren/FanPilot) (MIT): ideas for mapping sensor names
- [RunCat Neo](https://github.com/runcat-dev/RunCatNeo): inspiration for the dashboard layout, the path to the settings window, and integrating with external tools via JSON files

## License

[MIT License](LICENSE)
