# xdr-boost

Free and open-source XDR brightness booster for MacBook Pro. Like [Vivid](https://www.getvivid.app/), but free.

Unlocks the full brightness of your Liquid Retina XDR display beyond the standard SDR limit. Your MacBook Pro can go up to 1600 nits — this tool lets you use it.

## About this fork

This fork boosts every connected XDR display, whichever display is the main one. Upstream xdr-boost checks only the main display, so it quits with "Display doesn't support XDR" when an external SDR monitor is the main display.

An SDR display gets no boost, because it has no brightness range above standard white. While the boost is on, a watchdog checks every 3 seconds for displays that connect, disconnect, or wake from sleep.

Compared with upstream, this fork uses fewer resources and is more reliable:

- The app draws a 16x16 frame twice a second. With one XDR display on an M2 Pro MacBook Pro, it uses under 0.3% CPU and 30 MB. Upstream draws a full-screen frame 10 times a second. On the same Mac, it used about 1% CPU and 147 MB.
- The launch agent from `make launch-agent` restarts the app after a crash. It stays stopped after Quit or `--kill`.
- `--kill` matches the process name exactly, so it leaves other programs alone.
- Only one copy runs at a time.
- The boost comes back right after wake or unlock.
- The boost also reaches windows from third-party input methods, because its window sits above every other window.

This fork has more controls:

- The app starts with the boost on, so a login item brings it back after a restart. `xdr-boost --off` starts it off. A level such as `1.5` can go before or after the flag.
- Pause on Battery, on by default, turns the boost off while the Mac runs on battery. It turns the boost back on with power, unless you turned it off yourself.
- A slider in the menu sets the boost level. On the built-in display, its label shows the boosted white in nits, such as "Brightness: 690 nits (3×)".
- The nits are an estimate from the panel's backlight level. Each screen can go only so far above standard white, a limit called its headroom. If the slider goes past the headroom, light grays turn white. The label then adds "max".
- The last slider level survives a restart. A level on the command line overrides it for that run.
- Start at Login appears in the menu on macOS 13 or later, when you install with `make install-app`. A bare binary from `make build` hides it, because login items need an app bundle.

Several changes in these two lists come from zooltar/xdr-boost. Others come from ClemCreator/xdr-boost and from upstream pull requests. Each ported commit names its source.

### macOS 26 and earlier

Each XDR display gets an overlay, an invisible window that multiplies the brightness of everything under it. The slider runs from 1x to 4x.

The app asks for Input Monitoring the first time the boost turns on. It uses that access to spot screenshot shortcuts, so it can hide the overlay from screenshots.

### macOS 27

On macOS 27, the overlay can't lift pixels above standard white, so the screen stays as bright as before. The app uses another method there. It follows upstream pull request #14 by sam-xz.

- Each XDR display gets an invisible 1-point square in its bottom-left corner. The square unlocks the extra brightness range.
- The app scales the display's gamma table, the color curve applied to everything on screen. Full-screen video gets the boost too.
- The slider and the command line both take a level from 1.0 to 3.0. The level multiplies the screen's light, so 2x roughly doubles the nits until the headroom runs out.
- Screenshots don't include the boost, so the app never asks for Input Monitoring.
- macOS puts the original gamma table back when the app quits, even after a crash.
- `--multiply` forces the overlay method, to check whether a later macOS release lets the overlay brighten the screen.

### Install as an app

```bash
make install-app
```

The command builds "XDR Boost.app" with an ad-hoc signature, quits any running copy, copies the app to /Applications, and opens it. Each build with changed code gets a new ad-hoc signature. On macOS 26 and earlier, macOS then asks for the Input Monitoring grant again after you install it. `make uninstall-app` quits the app and deletes it.

### Pull in upstream changes

A weekly GitHub Action opens an issue in this fork when upstream has commits the fork lacks. It needs Issues and Actions turned on in the fork's settings.

Run these commands from a clone of this fork to list the upstream commits it lacks:

```bash
git remote add upstream https://github.com/levelsio/xdr-boost.git
git fetch upstream
git log --oneline main..upstream/main
```

Read each listed commit, then merge and build:

```bash
git merge upstream/main
make build
```

Run `.build/xdr-boost` with an external monitor as the main display. Press Ctrl+Option+Cmd+V, then check that the built-in screen gets brighter. If it does, run `git push`.

## Features

- Boosts screen brightness beyond the standard 500 nit SDR limit using XDR hardware
- No white tint or washed-out colors — uses multiply compositing to preserve colors perfectly
- Menu bar icon with brightness presets (1.5x, 2.0x, 3.0x, 4.0x)
- Global keyboard shortcut (**Ctrl+Option+Cmd+V**) to toggle from anywhere
- Survives sleep/wake, lid close/open, and lock/unlock — brightness auto-restores
- Starts with XDR off — rebooting always gives you a normal screen
- Emergency kill switch (`xdr-boost --kill`) if anything goes wrong
- Single binary, no dependencies, ~250 lines of Swift
- Launch agent for auto-start on login

## How it works

MacBook Pro displays can output up to 1600 nits, but macOS caps regular desktop content at ~500 nits. The extra brightness is reserved for HDR content.

xdr-boost creates an invisible Metal overlay using `multiply` compositing with EDR (Extended Dynamic Range) values above 1.0. This triggers the display hardware to boost its backlight, making everything brighter while preserving colors perfectly — no white tint, no washed-out look.

## Requirements

- MacBook Pro with Liquid Retina XDR display (M1 Pro/Max or later)
- macOS 12.0+

## Install

```bash
git clone https://github.com/levelsio/xdr-boost.git
cd xdr-boost
make build
```

The binary will be at `.build/xdr-boost`.

### Install to PATH

```bash
sudo make install
```

### Start on login

```bash
sudo make install
make launch-agent
```

### Uninstall

```bash
make remove-agent
sudo make uninstall
```

## Usage

```bash
# Run with menu bar icon (default 2x boost)
xdr-boost

# Run with custom boost level
xdr-boost 3.0
```

Click the **☀** icon in your menu bar to:
- Toggle XDR brightness on/off
- Choose brightness level (1.5x, 2.0x, 3.0x, 4.0x)
- Quit

### Keyboard shortcut

**Ctrl+Option+Cmd+V** — toggle XDR brightness on/off from anywhere, no need to find the menu bar icon.

### Emergency kill

If something goes wrong and you can't see your screen:

```bash
# From terminal (even blind-type it)
xdr-boost --kill

# Or just
pkill xdr-boost
```

The app always starts with XDR **off** — you have to manually turn it on. So rebooting will always give you a normal screen.

### Sleep, lid close, and lock screen

A common problem with XDR brightness apps is that closing your laptop or locking the screen kills the brightness boost, and it doesn't come back when you return. xdr-boost fixes this with a watchdog that automatically restores your brightness within a few seconds after:

- Closing and reopening the laptop lid
- Locking and unlocking the screen
- Sleep and wake
- Plugging/unplugging external displays

If you turned XDR on, it stays on — no matter what.

## License

MIT
