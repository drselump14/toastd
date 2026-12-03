# toastd

On-screen toasts for macOS, in the style of Hammerspoon's `hs.alert`, from a small launchd agent and a `toast` command.

```sh
toast "build done"
toast -p top-right -d 5 "saved"
toast on mousekeys      # an indicator: stays up until `toast off mousekeys`
```

It replaces the parts of Hammerspoon that were only there to draw alerts and mode markers for Karabiner-Elements and skhd:

- **Ordered and checked.** The `toast` command sends each command to the daemon over a unix socket and waits for the answer. `toast clear; toast "x"` always runs in that order, and if the daemon is down you get exit code 3 instead of nothing.
- **No privacy permissions.** toastd needs no Accessibility or Screen Recording grant. It finds an app's full-screen window through the window list (owner and size only), so rebuilding the binary never breaks a permission.
- **Configured in YAML.** Looks, indicators and watchers live in `~/.config/toastd/config.yaml` and reload when you save. Other apps can add their own indicators as files in a folder.

## Install

Needs macOS 13 or later and the Swift toolchain (Xcode or the Command Line Tools).

```sh
git clone https://github.com/drselump14/toastd
cd toastd
make install
```

`make install`:

- builds `.build/release/toast` with SwiftPM (pulls in [Yams](https://github.com/jpsim/Yams) for YAML)
- links it as `~/.local/bin/toast` and `/usr/local/bin/toast` (Karabiner's shell commands only get a minimal PATH, so call it by full path there)
- copies `config.example.yaml` to `~/.config/toastd/config.yaml` unless one exists
- installs and starts the launchd agent `com.dr_selump14.toastd` (log: `~/Library/Logs/toastd.log`)

After changing the code: `make restart`. To remove it: `make uninstall` (your config is left in place).

## Toasts

```sh
toast [show] [-i ID] [-d SECS|inf] [-p POS] [-f FONT] [-s SIZE] TEXT...
```

| Option | |
|---|---|
| `-d SECS` | how long it stays (default 2). `inf` or `0`: until `toast clear` or `toast hide ID` |
| `-i ID` | name it; a new toast with the same id replaces it. A named toast stays up unless `-d` is given |
| `-p POS` | `center` (default), `top`, `bottom`, `left`, `right`, `top-left`, `top-right`, `bottom-left`, `bottom-right`, or `X,Y` as fractions of the screen (`0,0` = top-left) |
| `-f FONT` | font name, e.g. `Menlo` |
| `-s SIZE` | font size in points (default 27) |

```sh
toast $'two\nlines'                 # newlines with $'...'
toast "$(date '+%I:%M %p')"         # current time
toast -i build -d inf "⏳ building"
toast hide build
toast clear                         # every toast except indicators
```

Toasts show on the screen with the focused window. Several at the same position stack: downwards in the top half of the screen, upwards in the bottom half.

If the text starts with a command word (`on`, `off`, `set`, `list`, ...), put `show` first: `toast show on air`.

## Indicators

An indicator is a toast that stays up while something is on, such as a Karabiner mode. It can also draw a coloured frame round every screen, switch to a variant, and turn itself off when an app's full-screen window closes.

```sh
toast on NAME
toast off NAME              # no-op if NAME does not exist
toast toggle NAME
toast set NAME VARIANT      # only while it is on
toast set NAME base         # back to the normal look
toast list                  # every indicator, its variants, and its file
```

Defined in `config.yaml`:

```yaml
indicators:
  mousekeys:
    text: "🖱  MOUSE KEYS  ·  hjkl move  ·  esc exit"
    border: { color: "#FF8C00D9", width: 6 }
    variants:
      scroll:
        text: "🖱  MOUSE KEYS  ·  SCROLL"
        border: { color: "#3399FFD9" }
```

| Key | |
|---|---|
| `text` | the toast; leave it out for a border-only indicator |
| `border` | `{color, width}`: a frame round every screen while it is on |
| `variants` | `{name: {...}}` with any of these keys, swapped in by `toast set` |
| `off_with` | other indicators turned off together with this one |
| `watch_app` | `{bundle_id, grace, timeout, on_close: {run: [argv], off: [names]}}`: turns the indicator off when that app's screen-sized window closes, or doesn't show up within `grace` seconds (default 3), or after `timeout` seconds (default 300). `on_close.run` runs a command, `on_close.off` turns off other indicators |
| style keys | see below |

`config.example.yaml` has two worked examples: a Mouse Keys indicator, and a Shottr capture mode that resets Karabiner variables when Shottr's capture overlay closes.

### Calling it from Karabiner-Elements

```json
{ "shell_command": "/usr/local/bin/toast on mousekeys" }
```

### Indicators from other apps

An app can install its own indicators without touching the user's config: put a YAML file in `~/.config/toastd/indicators.d/`.

```yaml
# ~/.config/toastd/indicators.d/recording.yaml  ->  toast on recording
text: "● REC"
position: top-right
background: "#B00020E6"
border: { color: "#FF0000CC", width: 4 }
```

- One file holds one indicator, named after the file. For several, put them under a top-level `indicators:` key.
- Files load in name order and reload on change, like `config.yaml`.
- A file that fails to parse, has a bad value, or reuses a name that's already taken is skipped with a warning (as a toast, in the log, and on stderr from `toast list` / `toast reload`). The rest still loads. `config.yaml` wins name clashes.
- Removing the file turns the indicator off. `toast off` for a name that no longer exists still succeeds, so leftover hooks don't fail.

See `examples/indicators.d/`.

## Style

These keys work in `defaults` (every toast), in an indicator, in a variant, and in a watcher's `style`:

| Key | Default | |
|---|---|---|
| `font` | system font | font name |
| `size` | `27` | points |
| `duration` | `2` | seconds, or `inf`; indicators are always `inf` |
| `position` | `center` | as `-p` |
| `background` | `"#000000BF"` | `"#RRGGBB"` or `"#RRGGBBAA"` |
| `text_color` | `"#FFFFFF"` | |
| `border_color` | `"#FFFFFF"` | the toast's outline |
| `border_width` | `2` | |
| `radius` | round ends, at most 27 | corner radius |

Quote colours in YAML: a bare `#` starts a comment, so the value would be dropped.

## Watchers

Two optional built-in watchers, set under `watchers:` (each has `enabled`, its texts and durations, and an optional `style`):

- `secure_input`: a toast when an app turns on Secure Keyboard Entry, which blocks hotkey daemons such as skhd, naming the app (`{app}`), and another when it turns off.
- `skhd_reload`: after the skhd config file is saved, a toast saying whether skhd reloaded it, or the error it logged (`{error}`), or that skhd isn't running.

## Config reloads

`config.yaml` and the files in `indicators.d/` reload when saved; `toast reload` does it by hand. A `config.yaml` that fails to load is refused as a whole, with a toast saying why, and the previous config stays in use.

## Commands

| Command | |
|---|---|
| `toast [show] ... TEXT` | show a toast |
| `toast hide ID` | close a named toast |
| `toast clear` | close every toast except indicators |
| `toast on\|off\|toggle NAME` | indicators |
| `toast set NAME VARIANT\|base` | switch an indicator's variant |
| `toast list` | list indicators |
| `toast reload` | re-read the config |
| `toast ping` | exit 0 if the daemon answers |
| `toast daemon` | run the daemon (launchd does this) |

Exit codes: 0 ok, 1 error (message on stderr), 2 no arguments, 3 daemon not running.
