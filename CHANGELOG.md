# Changelog

All notable changes to Capture120 are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/). Versions 1.0–1.6 were made and used privately before the
first public release; they are listed so the changes from MacFrameGen are all on record.

## [Unreleased]

## [1.7.0] - 2026-12-18

First public release, under the name Capture120.

### Changed

- New name and icon.
- Start opens the picture on the largest screen that isn't the MacBook's own.
- The log and recordings for tuning go to `~/Library/Logs/Capture120`.

### Added

- Builds and self-tests on every push, and a downloadable app with every release.

## [1.6.0] - 2026-12-18

### Changed

- Start puts the picture full screen on the external monitor and moves the controls to the middle of the
  MacBook's screen. With one screen, nothing changes.
- The fps readout is off at start (⌘F shows it).
- Only the chosen capture card going away stops the game. Other cameras (an iPhone used as a webcam, say)
  can come and go. A capture card is picked over other cameras whenever nothing is running.

### Added

- Record 2 seconds for tuning (⌘⇧R): saves the next 60 new game frames as raw files, to look at a problem
  frame by frame.

## [1.5.0] - 2026-12-17

### Added

- No moving picture for 10 minutes: the screen may sleep again. 30 minutes: Stop, which lets go of the card.

### Changed

- On screens faster than 83 Hz, at most one frame a minute is left out to keep the delay short (was up to
  dozens a minute at 120 Hz).

## [1.4.0] - 2026-12-17

### Changed

- Frame generation: a match between two plain patches (sky, a wall) costs extra; when two movements both fit,
  the one whose picture the other can't explain wins; good movement spreads to neighbours; soft edges where
  movement differs; things in front no longer get holes. Against real game frames that were held back:
  fast turns on foot 24.3 → 26.0 dB, on a bike in the sun 21.2 → 23.2 dB. The 12 test scenes: 38.5 → 42.9 dB.
- Scene cuts are found by comparing the spread of light in the part both frames share, so fast camera turns
  are no longer mistaken for cuts.
- A finished frame goes to the screen at once; the app only waits for frames that aren't ready. On a 4K 60 Hz
  monitor: typical 86 → 76 ms from the card to the screen, same fps.

## [1.3.0] - 2026-12-16

### Added

- A frame queue: after a game hitch, an in-between frame whose moment has passed is left out, and a frame too
  many in line is removed. Before, every hitch pushed all later frames back a refresh.
- The log splits the delay into planned time, waiting and the screen.

## [1.2.0] - 2026-12-16

### Changed

- The motion search reaches ±384 px sideways per game frame (was ±192).
- A spot only one real frame can see (beside your car, past the edge of the picture) is taken from that frame.
  Before, it always came from the later one, which pasted dark pieces in fast movement.

## [1.1.0] - 2026-12-16

### Added

- Stops cleanly when the capture card or a screen disappears, and refuses Start for 20 seconds after a drop.
- An event log with fps and delay.

### Changed

- Frame generation: the coarse search no longer favours "not moving"; the last step works at full resolution
  in quarter pixels; sharper sampling between pixels (Catmull-Rom); pixels that stay still for 8 frames (map,
  text) are kept; a scene cut shows the real frame. 12 test scenes: 33.1 → 38.4 dB.
- The card's settings are only touched when they really differ.

## [1.0.0] - 2026-12-16

### Added

- Picture scaling to the screen's real pixels: edge smoothing (FXAA method), sharpening, edge-aware scaling
  (AMD FSR 1 EASU) and a last light sharpening (AMD FSR 1 RCAS).
- A demo source to test without a capture card: `--autostart --demo <picture>`.

### Changed

- Full screen draws the panel's own pixels; colours are tagged sRGB.
- Start refuses while another frame generation app is using the card.

### Removed

- Game window mode (frame generation for games running on the Mac itself).

---

# MacFrameGen, before Capture120

Capture120 grew from MacFrameGen by Pablo Souza. Its changes up to the version Capture120 started from:

## [0.2.0] - 2026-11-25

### Added

- The Mac and its display stay awake while MacFrameGen is running, so the screen doesn't dim or
  sleep while you play with a controller.

## [0.1.0] - 2026-11-24

First release.

### Added

- Real-time frame generation for UVC capture cards (tested with an Elgato Game Capture Neo and a PS5):
  30 → 60 fps (2×) or 30 → 120 fps on a 120 Hz screen (4×).
- Two frame generators: a fast Metal shader (about 4 ms per 1080p frame, the default) and Apple's
  VideoToolbox low-latency interpolator (about 14 ms).
- Repeated-frame detection that works with console HDR on and off.
- Extra in-between frames when the game dips below its target frame rate (shader only).
- Low-latency scheduling and a dedicated presenter thread: about 40 ms capture → screen in full screen.
- On-screen readout (⌘F): game fps → output fps, latency, and the game's estimated render resolution.
- Console HDR fix for the dark picture the card produces when the console outputs HDR, with a strength slider.
- Recordable output window, and sharing the card with OBS.
- Game window mode for games running on the Mac.

[Unreleased]: https://github.com/GauraangMalikk/Capture120/compare/v1.7.0...HEAD
[1.7.0]: https://github.com/GauraangMalikk/Capture120/releases/tag/v1.7.0
[0.2.0]: https://github.com/PabloVSouza/MacFrameGen/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/PabloVSouza/MacFrameGen/releases/tag/v0.1.0
