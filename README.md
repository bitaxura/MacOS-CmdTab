# TrackpadGestures (MacOS-AltTab)

A small native macOS menu bar app that adds **Windows-style window switching**, **three-finger trackpad gestures**, and **middle-click emulation**. Written in Swift with no external dependencies.

> **Status:** built and tested on **macOS 27 only**. Other versions are untested.
> It relies on private Apple APIs (see [Private APIs](#private-apis)), so a macOS update can break it.

---

## Features

### Window switcher

macOS switches between *applications*. This switches between individual *windows*.

- **Most-recently-used order**, with minimized windows restored and raised when selected.
- **All Spaces and full-screen apps.** Windows on other desktops, other displays, and in full-screen Spaces (including games) are listed, and selecting one switches Spaces. Full-screen windows are labeled, e.g. *Full-screen window · Space 3*.
- **Clean cards.** App icon, cleaned-up window title, and a subtitle such as a browser profile (*Personal*, *Work*) or an editor's project name. Helper processes (Steam, Discord, Slack, Teams) are shown under their parent app, and popups and dropdown menus are filtered out.
- **Grid layout** with mouse hover, click-to-activate, and arrow-key navigation. A small cursor deadzone stops the pointer's starting position from selecting a card.
- **Opens from a cache.** Windows are discovered on a background queue, and the cache is refreshed when you put three fingers down or press <kbd>⌘</kbd>. The panel opens from the cache and updates in place without reshuffling cards.
- **Multi-monitor aware.** Appears on the screen with the mouse cursor.
- **Close or quit from the switcher** with <kbd>⌘</kbd> + <kbd>W</kbd> or <kbd>⌘</kbd> + <kbd>Q</kbd>.

### Trackpad gestures

Reads raw finger contacts from Apple's `MultitouchSupport.framework`.

- **Three-finger swipe** opens the switcher. Keep moving in any direction to move around the card grid, and lift your fingers to switch. Movement follows screen direction (up = row above, right = column to the right) and stops at the edges instead of wrapping.
- **Three-finger tap** sends a middle click. Useful for opening links in background tabs, closing tabs, and panning in CAD and 3D apps.
- **Scroll suppression** during a three-finger gesture and while the switcher is open, so background apps don't scroll.
- **Palm rejection** uses contact size, ellipse axis, bottom-edge and corner zones, finger clustering, and landing-time checks. Four-finger system gestures are left alone.
- **Sleep/wake handling.** Multitouch listeners reconnect after the Mac or display wakes. It has not crashed in testing.

### Keyboard

<kbd>⌘</kbd> + <kbd>Tab</kbd> is intercepted with a low-level `CGEventTap`.

| Shortcut | Action |
| :--- | :--- |
| <kbd>⌘</kbd> + <kbd>Tab</kbd> | Next window |
| <kbd>⇧</kbd> + <kbd>⌘</kbd> + <kbd>Tab</kbd> | Previous window |
| <kbd>←</kbd> <kbd>→</kbd> <kbd>↑</kbd> <kbd>↓</kbd> | Move around the grid |
| <kbd>⌘</kbd> + <kbd>W</kbd> | Close the selected window |
| <kbd>⌘</kbd> + <kbd>Q</kbd> | Quit the selected app |
| <kbd>Return</kbd> / <kbd>Space</kbd> / release <kbd>⌘</kbd> | Switch to the selected window |
| <kbd>Esc</kbd> | Dismiss without switching |

---

## Install

**Requirements:** macOS 27 (the only version tested) and the Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/bitaxura/MacOS-AltTab.git
cd MacOS-AltTab
./build.sh
mv build/TrackpadGestures.app /Applications/
open /Applications/TrackpadGestures.app
```

---

## Permissions

Grant these in **System Settings → Privacy & Security**:

| Permission | Why | Required |
| :--- | :--- | :--- |
| **Accessibility** | Read window lists and titles, raise/close windows, send middle clicks | Yes |
| **Input Monitoring** | Intercept <kbd>⌘</kbd> + <kbd>Tab</kbd> before the Dock, suppress scrolling, read trackpad contacts | Yes |
| **Screen Recording** | Lets macOS provide titles for windows on other Spaces, which can otherwise appear as generic labels | Optional |

If permissions stop working after a rebuild, remove `TrackpadGestures` from the lists with the `−` button and add it again. If you launch the app from Terminal, macOS may attribute these permissions to Terminal instead.

---

## Private APIs

This app uses undocumented interfaces:

- `MultitouchSupport.framework` for raw trackpad data
- SkyLight / CGS functions for Spaces and window focus
- `_AXUIElementGetWindow` and `_AXUIElementCreateWithRemoteToken` for finding windows on other Spaces

These are not supported by Apple and can change or break in any macOS update.

---

## Configuration

The main tunables are constants at the top of [`GestureEngine.swift`](Sources/GestureEngine.swift). Edit them and run `./build.sh` again.

| Setting | Default | Effect |
| :--- | :--- | :--- |
| `swipeActivationThreshold` | `0.035` | Distance needed to open the switcher |
| `switchStepDistanceX` / `Y` | `0.075` / `0.085` | Trackpad distance per card column / row |
| `palmSizeThreshold` | `3.8` | Contact size treated as a palm |
| `palmMajorAxisThreshold` | `36.0` | Ellipse axis treated as a palm |
| `tapMaxDuration` | `0.40` s | Longest three-finger touch that counts as a tap |

The file also holds the remaining tap and palm-margin settings (`tapMaxDrift`, `tapMinDuration`, `tapMaxClusterSpread`, `maxTouchLandingDelta`, `palmBottomMargin`, `palmCornerMarginX` / `Y`).

### Debug logging

```bash
TPG_DEBUG=1 /Applications/TrackpadGestures.app/Contents/MacOS/TrackpadGestures
```

This logs multitouch frames and every window-scan decision (which windows were kept or dropped, and why), so it is very noisy. To keep only the scan decisions:

```bash
TPG_DEBUG=1 /Applications/TrackpadGestures.app/Contents/MacOS/TrackpadGestures 2>&1 | grep "TPG scan"
```

---

## Troubleshooting

- **Switcher doesn't appear on ⌘ Tab:** check Input Monitoring, and check whether another keyboard tool (e.g. Karabiner-Elements) handles <kbd>⌘</kbd> + <kbd>Tab</kbd> first.
- **Gestures clash with macOS:** if three-finger system gestures (Look up, Mission Control) are on, change them to four fingers or turn them off in **System Settings → Trackpad → More Gestures**.
- **Window titles are missing or generic:** confirm Accessibility is enabled. For windows on other Spaces, optionally grant Screen Recording.
- **A window is missing or unexpected:** run with `TPG_DEBUG=1` and look at the `TPG scan` lines for that window.

---

## Project structure

```
├── build.sh                  # Build script
├── Info.plist                # App bundle metadata (LSUIElement = true)
└── Sources/
    ├── main.swift            # Entry point, menu bar item, permission check
    ├── MultitouchBridge.h    # C header for MultitouchSupport.framework
    ├── GestureEngine.swift   # Contact tracking, gestures, palm rejection, middle click
    ├── SwitcherPanel.swift   # Switcher overlay, card grid, activation
    ├── WindowEngine.swift    # Window discovery across Spaces, MRU order, titles
    └── KeyInterceptor.swift  # CGEventTap for shortcuts and scroll suppression
```

---

## License

[MIT](LICENSE)