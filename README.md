<p align="center">
  <img src="Assets/AppIcon-1024.png" width="150" alt="Capture120 icon">
</p>

<h1 align="center">Capture120</h1>

<p align="center">
  <b>Play your console on your Mac: sharper, smoother, with low lag.</b><br>
  Capture120 takes the picture from a capture card, upscales it to your screen's full resolution and makes
  in-between frames, so a 30 fps game plays at 60 fps, or 120 fps on a 120 Hz screen.
</p>

<p align="center">
  <a href="https://github.com/GauraangMalikk/Capture120/releases/latest"><img src="https://img.shields.io/github/v/release/GauraangMalikk/Capture120" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/macOS-26%2B-blue" alt="macOS 26+">
  <img src="https://img.shields.io/badge/Apple%20Silicon-required-lightgrey" alt="Apple Silicon">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0-green" alt="GPL-3.0"></a>
</p>

---

## What it costs your Mac

Measured on a MacBook Pro (Apple M5 Pro, 48 GB, macOS 27.3) during a real two-hour PS5 session: 1080p from
the capture card, 4K on the monitor, frame generation on.

| | While playing |
|---|---|
| **Disk** | 1.2 MB for the app, plus a log that stays under 1 MB |
| **Memory** | 537 MB |
| **Processor (CPU)** | 15 s of processor time per minute (a quarter of one core) |
| **Graphics (GPU)** | about 55 % (the whole Mac) |

"Record 2 s for tuning" (⌘⇧R) saves about 190 MB each time you use it, and only then.

## What you get

- **Smoother.** 30 fps games play at 60 fps, or at 120 fps on a 120 Hz screen. The in-between frames are
  made on your Mac's GPU in a few milliseconds each.
- **Sharper.** The card's 1080p picture is scaled to your screen's real pixels (4K on a 4K monitor) with
  edge-aware upscaling and sharpening, instead of a blurry stretch.
- **Low lag.** Every frame goes to the screen the moment it is ready, and a hitch in the game never pushes
  the frames after it back. Typical **76 ms** from the capture card to a 4K monitor, measured over 45 minutes
  of play ([how it's measured](#low-lag)).
- **Press Start and play.** With a monitor connected, the game opens full screen there and the controls
  move to your MacBook's screen. If the card is unplugged, Capture120 stops cleanly; if no game is playing,
  it lets the screen sleep.
- **Free and open source** (GPL-3.0).

<p align="center"><img src="docs/how-it-works.svg" alt="Capture card → keep new frames → find motion → make in-between frames → upscale and sharpen → pace → your screen"></p>

## Works with

Anything that sends a picture over HDMI to a capture card. Nothing in Capture120 is tuned to one game:
its rules look at the whole picture, so every game works. It was tested and tuned on a PS5 playing GTA VI.

| Source | |
|---|---|
| **PS5** | Tested, with an Elgato Game Capture Neo |
| **PS4, Xbox Series X\|S, Xbox One, Nintendo Switch, gaming PC, Steam Deck (docked)** | Should work the same way. [Tell us how it goes.](https://github.com/GauraangMalikk/Capture120/issues) |
| **Cameras, laptops, retro consoles, other HDMI video** | Works. Frame generation is tuned for games; for films, turn it off (⌘G) to avoid the "soap opera" look |
| **Netflix, Blu-ray, streaming boxes** | No: they keep copy protection (HDCP) on, so the card only gets a black picture |

Consoles need HDCP turned off too. **PS5:** *Settings › System › HDMI › Enable HDCP* off. **Xbox:** turn off
*Allow HDCP* in the TV and display settings.

## Sharper

![Plain stretch to 4K next to Capture120](docs/sharper.jpg)

Four saved frames, made smaller (960×540) and scaled back up to 1080p, compared with the real 1080p frame:

| Upscaler | Closeness to the real frame | Fine detail | Halos |
|---|---|---|---|
| **Capture120** | **36.9 dB** | 92 % | **0.01 %** |
| Apple MetalFX (spatial) | 36.2 dB | 105 % | 0.18 % |
| Apple low-latency super resolution | 35.7 dB | 94 % | 0.58 % |
| Plain stretch | 35.2 dB | 55 % | |

Higher dB is closer to the real frame. Fine detail: 100 % is as much as the real frame has; more than that
is extra sharpening. Halos: pixels with a bright or dark ring around edges.

## Smoother

![In-between frames from fast movement, next to the real frame](docs/smoother.jpg)

Each row is an in-between frame made from the frames before and after it, next to the real frame that was
held back for the test. On 12 such test scenes:

| Frame generator | Closeness to the real frame |
|---|---|
| **Capture120** | **42.9 dB** |
| Apple ML (`VTLowLatencyFrameInterpolation`) | 34.8 dB |
| MacFrameGen 0.2 (the app Capture120 grew from) | 33.1 dB |

10 dB more means about a tenth of the error. What makes the difference:

- Follows fast camera turns, up to 384 px per frame, without black patches.
- Things in front (your car, your character) stay solid. The background they uncover is taken from the frame
  that can actually see it.
- The map, text and crosshair stay still while the world moves behind them.
- A scene cut shows the real frame instead of a blend of two scenes.
- Plain areas like sky and walls no longer give wrong motion to their neighbours.

## Low lag

Capture120 measures, for every frame, the time from the card delivering it to the screen showing it, and
writes a summary to its log once a minute. Over 45 minutes of a PS5 game on a 4K 60 Hz monitor: typical
**76 ms** (56–107 ms), 60 fps, no missed refreshes. That does not include the card's own delay or the
monitor's own processing.

Part of that time can't be avoided: an in-between frame needs the next real frame, and a 30 fps game sends
one every 33 ms. Capture120 keeps the rest short:

- A finished frame is drawn at once, instead of waiting for a fixed time slot. (Before this was added:
  typical 86 ms on the same setup.)
- After a hitch in the game, an in-between frame whose moment has passed is skipped, so the delay doesn't
  build up.
- For the very lowest lag, turn frame generation off (⌘G) and keep the sharper picture.

## Install

1. Download `Capture120-<version>.zip` from [Releases](https://github.com/GauraangMalikk/Capture120/releases/latest).
2. Unzip it and move **Capture120.app** to Applications.
3. Open it. The app isn't notarized by Apple, so macOS blocks it the first time: go to
   *System Settings › Privacy & Security* and click **Open Anyway**.
4. Allow **Camera** (to read the capture card) and **Microphone** (to play the sound from the card).

You need an Apple Silicon Mac with macOS 26 or later, and a capture card that shows up on the Mac as a
camera (UVC), such as the Elgato Game Capture Neo.

## Use

1. Connect the console to the card's HDMI in, and the card to the Mac.
2. Open Capture120, pick the card and press **Start** (⌘↩).
3. With a monitor connected, the game opens full screen there and the controls go to your MacBook's screen.
   With only one screen, it opens in a window you can make full screen.

| Shortcut | |
|---|---|
| ⌘↩ | Start / Stop |
| ⌘G | Frame generation on / off (to compare) |
| ⌘P | Improved picture on / off (to compare) |
| ⌘F | Show fps and lag on the picture |
| ⌘⇧R | Save the next 2 seconds of frames, to report a problem |

**Settings:** *Method*: the fast GPU shader (default) or Apple ML. *Mode*: 2× (30 → 60 fps) or 4× (30 → 120
fps, for 120 Hz screens). *Sharpness* and *Edge smoothing*. *Fix console HDR*: with HDR on in the console,
the card tone-maps the picture and it looks dark; this brings it back. *Drop repeated frames*: keep it on
for 30 fps games.

To stream or record, capture the Capture120 window in OBS. The log is at
`~/Library/Logs/Capture120/Capture120.log`.

## Build from source

```bash
git clone https://github.com/GauraangMalikk/Capture120.git
cd Capture120
./build.sh
./scripts/test.sh
open build/Capture120.app
```

Needs the Xcode Command Line Tools. To try it without a capture card:
`open build/Capture120.app --args --autostart --demo <picture.png>`.

## Known limits

- A thin line (a palm trunk, a pole, a fence) moving in front of a busy background can show as two faint
  copies in the in-between frames. Being worked on.
- The console HDR fix was fitted for the Elgato Game Capture Neo.
- Tested with a 1080p60 capture card; 4K capture cards are untested.

## Credits

- Built on [MacFrameGen](https://github.com/PabloVSouza/MacFrameGen) by Pablo Souza (GPL-3.0), which
  brought capture, Metal frame generation and the low-latency presenter. The first commit in this repository
  is MacFrameGen 0.2.0 unchanged; [CHANGELOG.md](CHANGELOG.md) lists everything changed since.
- Upscaling follows AMD FidelityFX Super Resolution 1.0 (EASU and RCAS), MIT License, see
  [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Edge smoothing follows the FXAA method by Timothy Lottes.

## License

GPL-3.0, see [LICENSE](LICENSE).

Capture120 is not affiliated with Sony, Microsoft, Nintendo, Valve, Elgato, Apple, AMD or Rockstar Games.
PlayStation and PS5 are trademarks of Sony Interactive Entertainment, Xbox of Microsoft, Nintendo Switch of
Nintendo, Grand Theft Auto of Take-Two Interactive. The screenshots are from GTA VI on a PS5 and only show
what Capture120 does to a picture.
