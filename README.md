<p align="center"><img src="docs/icon.png" alt="PomoGlass app icon: a white stopwatch on a frosted grey glass square" width="128"></p>

# PomoGlass

A Pomodoro timer for the macOS menu bar, made of Liquid Glass.

<p align="center">
  <img src="docs/screenshot.png" alt="The PomoGlass panel: a frosted timer drop reading 25:00 over a sunset wallpaper, with mode buttons, session circles and play controls" width="390">
  &nbsp;
  <img src="docs/settings.png" alt="The same panel with settings open: timer, alarm and look options below the controls" width="390">
</p>

PomoGlass lives in your menu bar. Click it and a small panel of clear glass drops down,
showing the desktop through it. The timer and the round buttons are frosted glass drops
on that panel, as in Control Center. Everything else is told apart only by how much white
it carries. No colours, no tints.

## Features

- **Focus, short break, long break.** 25 / 5 / 15 minutes by default. Adjust the selected mode's length with the small arrows in the mode tile; lengths are remembered between launches.
- **Session circles.** One circle per focus session, so the number of circles is how many sessions until the long break: full = done, empty = not done. Click a circle to correct the count. After the last one comes a long break, and then the circles reset. To empty them by hand, press and hold the reset button (a clock in a circular arrow) in the top-right corner until its ring closes. The number of circles per cycle can be set (2–7).
- **Alarm.** The chosen system sound plays three times, louder than the UI sounds, plus a notification with **Stop alarm** and **Start break / Start focus** actions.
- **UI sounds.** Soft, low thuds for start, pause, skip, reset and the other controls, synthesised in the app (no audio files). They can be turned off in Settings and follow macOS's UI sound effects setting.
- **Menu bar.** Shows a timer icon while idle; once a phase starts, only the remaining time, dimmed while paused.
- **Settings.** Circles per cycle, auto-start of the next phase, alarm sound, language, UI sounds, open at login, quit.
- **Languages.** English and Turkish. Follows the system language by default, or can be set in Settings.
- **Accessibility.** VoiceOver labels, Reduce Motion, Reduce Transparency, Increase Contrast and Show Borders are respected.

## Keyboard

| Key | Action |
|---|---|
| Space | Start / pause |
| Esc | Close the panel |
| ⌘Q | Quit |

## Requirements

- macOS 26 (Tahoe) or later
- Xcode 26 or later to build (the Liquid Glass SDK). No Xcode project is needed: the build uses `swiftc` directly.

## Install with Homebrew

```sh
brew install --cask keeper24/tap/pomoglass
```

This installs a prebuilt universal app (Apple Silicon and Intel) into `/Applications`.
Building needs Xcode (not only the command line tools): `actool` compiles the app icon,
`Icon/PomoGlass.icon`, which you can open and edit in Icon Composer.

The app is signed ad hoc, not notarized, so the cask clears macOS's quarantine flag
after installing; otherwise macOS would refuse to open it. If you'd rather not, build
it yourself as below. Update with `brew upgrade --cask pomoglass`.

## Build from source

```sh
git clone https://github.com/keeper24/pomoglass.git
cd pomoglass
./build.sh --install
```

`build.sh` builds `build/PomoGlass.app`. With `--install` it also copies the app to
`~/Applications` and opens it. Run `./build.sh` alone to build without installing.

The app is signed ad hoc, which is enough to run it on the Mac that built it.
`./build.sh --release` builds the universal zip used for GitHub releases and the cask.

## Privacy

PomoGlass makes no network requests and collects nothing. It asks for one permission,
notifications, to show the alarm.

## Adding a language

1. Copy `Resources/tr.lproj` to `Resources/<code>.lproj` (for example `de.lproj`) and translate the right-hand side of each line in `Localizable.strings`. The English text on the left is the key.
2. Add the code to `CFBundleLocalizations` in `build.sh`.
3. Optionally add it to `AppLanguage` in `PomoGlass.swift` so it shows up in the language picker.

## Design notes

- The panel is `Glass.clear`. The timer, the round buttons and all the tiles are `Glass.regular` drops
  in one `GlassEffectContainer`: frosted, bending light along their rims. That is glass on
  glass, which Apple advises against; it is a deliberate choice for the look. The round
  buttons inside a tile and the "on" states are plain white fills.
- Under the panel's glass sits a fixed, hue-free frost (a behind-window blur), so the
  panel stays readable over busy wallpapers. Reduce Transparency and Increase Contrast
  make it frostier and add a neutral dimming.
- The window stays at its tallest size, with a transparent area below the panel, so
  opening the settings never resizes it mid-animation.

## License

[MIT](LICENSE)
