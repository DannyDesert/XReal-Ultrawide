# UltraXReal

**Open-source Nebula replacement for macOS. Your screen in XReal Air glasses, fixed in space – simple to use, with a safe way back.**

<p align="center">
  <img src="https://img.shields.io/badge/macOS-13.0%2B-blue" alt="macOS">
  <img src="https://img.shields.io/badge/Swift-5.9-orange" alt="Swift">
  <img src="https://img.shields.io/badge/License-MIT-green" alt="License">
  <br><br>
  <a href="https://github.com/DannyDesert/XReal-Ultrawide/releases/latest/download/UltraXReal-v2.0.0.dmg">
    <img src="https://img.shields.io/github/v/release/DannyDesert/XReal-Ultrawide?label=Download%20DMG&color=brightgreen&style=for-the-badge" alt="Download DMG">
  </a>
</p>

---

## View Modes

Switch from the menu bar in a second:

| Mode | What you see |
|---|---|
| **Laptop Only** | The glasses stay dark |
| **Glasses Only** | Your desktop is only visible in the glasses, the laptop panel turns dark (great on a train) |
| **Same Picture on Both** | The glasses show your laptop screen |
| **Glasses as Second Screen** | The glasses are an additional screen |

In the three glasses modes the picture **stays fixed in space**: turn your head and it stays put, like a real monitor in front of you. Head tracking uses the glasses' built-in IMU at 1000 Hz and a Metal renderer that draws every frame for the moment it appears.

Need more room? Show **up to three screens** side by side, curved around you: turn your head to look at the left or right one. On the Mac they are separate displays, so every screen holds its own windows.

```
XReal Air IMU (1 kHz) → hidapi → Fusion AHRS → head pose + prediction
                                                       ↓
macOS screen → ScreenCaptureKit → IOSurface → Metal ray cast per pixel
                                                       ↓
                                       Fullscreen window on the glasses
```

**Always a way back:** press **⇧⌘X**, unplug the glasses, lock the Mac or let it sleep, and the laptop screen comes back. Even if the app crashes, macOS restores the displays by itself.

An expert mode keeps the classic **static ultrawide** (a 21:9 virtual display mirrored to the glasses, no head tracking).

---

## Install

### Homebrew (recommended)

```bash
brew tap DannyDesert/ultraxreal
brew install --cask ultraxreal
```

### Direct Download

**[Download UltraXReal-v2.0.0.dmg](https://github.com/DannyDesert/XReal-Ultrawide/releases/latest/download/UltraXReal-v2.0.0.dmg)** — Open the DMG, drag to Applications, launch.

> **Gatekeeper warning?** macOS will block the first launch because the app uses a private API and isn't notarized. Fix:
> ```bash
> xattr -cr /Applications/UltraXReal.app
> ```
> Or: **System Settings > Privacy & Security**, scroll down, click **"Open Anyway"**.

---

## Getting Started

1. Connect your XReal Air via USB-C and launch UltraXReal. It lives in the menu bar.
2. A short **setup guide** walks you through it:
   - **Screen recording permission** – needed to show your screen in the glasses. Nothing is saved or sent.
   - **Calibration** – lay the glasses on a table for about 15 seconds.
   - **Shortcuts** – try **⇧⌘R** (center picture) and **⇧⌘X** (back to the laptop).
3. Pick a mode from the menu. Done.

The menu stays simple: mode, **Center Picture**, **Picture Size**, **Text Size**, **Screens**, **Travel Mode**, **Open at Login**. Everything technical is behind **Expert Mode**. English and German are included.

---

## Features

**A picture that stays still**
- Pose prediction from a line fit over the last 10 ms of gyro data, with acceleration in fast movements – compensates the display delay without lag or jitter
- Scan-out compensation: every row is drawn for the head pose at the moment the glasses show it
- Own frame timing on the display's vsync for steady frames at 120 Hz
- Sharp text in motion (Catmull-Rom filtering, sRGB-correct blending, soft borders)

**Uses the glasses' own factory calibration**
- Field of view, optical center and lens distortion are read from every pair of glasses – no guessing, no sliders
- Factory gyroscope and accelerometer bias

**No drift**
- The remaining gyroscope error is learned whenever the glasses lie still – also in Laptop Only mode, so it stays current without you noticing
- Robust against movement during learning: an outlier cannot spoil the calibration
- Learns how the error changes with temperature, per pair of glasses

**Up to three screens**
- One, two or three virtual screens, each its own macOS display with its own windows
- Curved around you, so each screen faces you when you turn to it – or in a flat row
- Optionally curved screens, like a curved monitor: every column is equally far away, so the edges stay sharp
- The middle screen holds the menu bar; the mouse moves between them as they stand in front of you

**Travel Mode**
- When the train or car takes a curve and you stay turned away, the picture slowly comes back in front of you

**Expert Mode**
- Fine-tune latency, field of view, scan-out compensation, curvature and gap of the screens, how much each screen is curved
- Recalibrate, head tracking sensitivity, live readings
- Static ultrawide mode (2560×1080, 3440×1440 or 3840×1080)

---

## How It Works

### Virtual Display
Uses Apple's private `CGVirtualDisplay` API – the same API used by [BetterDisplay](https://github.com/waydabber/BetterDisplay) and [FluffyDisplay](https://github.com/tml1024/FluffyDisplay). In Glasses Only mode the virtual display becomes the main display and the laptop panel is darkened. The display configuration is applied for the app's lifetime only, so macOS undoes it on exit or crash.

### Head Tracking
The XReal Air contains an ICM-42688-P IMU. UltraXReal reads it over USB HID with a vendored C driver based on [xrealair-sdk-macos](https://github.com/adidoes/xrealair-sdk-macos) and fuses it with the [Fusion](https://github.com/xioTechnologies/Fusion) AHRS. Up/down and tilt are corrected by gravity; left/right can only be kept stable by an accurate gyroscope bias, which is why the app keeps learning it.

### Rendering
The display is a plane fixed in space. For each pixel of the glasses the fragment shader casts a ray in the direction the glasses' optics show it – from the factory calibration – rotates it by the predicted head pose and samples the captured screen where it hits.

---

## Requirements

- **macOS 13.0 (Ventura)** or later
- **XReal Air** glasses (original, Air 2, Air 2 Pro, or Air 2 Ultra) via USB-C
- **Screen recording permission** (the setup guide asks for it)
- **Xcode 15+** to build from source

## Build from Source

```bash
git clone https://github.com/DannyDesert/XReal-Ultrawide.git
cd XReal-Ultrawide
open UltraXReal/UltraXReal.xcodeproj
```

1. In Xcode, select **"Sign to Run Locally"** under Signing & Capabilities
2. Build and run (`Cmd + R`)
3. The UltraXReal icon appears in your menu bar

All C dependencies (hidapi, Fusion, xreal-imu) are vendored — no external packages to install.

---

## Project Structure

```
UltraXReal/
├── UltraXReal.xcodeproj
└── UltraXReal/
    ├── UltraXRealApp.swift              # @main entry point
    ├── AppDelegate.swift                # Menu bar, view modes, hotkeys, safe return
    ├── SetupGuide.swift                 # Setup guide on first start
    ├── VirtualDisplayManager.swift      # CGVirtualDisplay lifecycle
    ├── DisplayMirrorHelper.swift        # Display arrangement, mirroring, blackout
    ├── DisplayResolution.swift          # Resolution presets
    ├── Settings.swift                   # UserDefaults persistence
    ├── CGVirtualDisplay-Bridge.h        # Bridging header for private API
    ├── en.lproj/, de.lproj/             # English and German texts
    │
    ├── Spatial/                         # Display fixed in space
    │   ├── XRealIMUService.swift        # IMU reader, rate estimate, lens data, temperature model
    │   ├── SpatialTracker.swift         # Pose prediction, travel mode
    │   ├── SpatialRenderer.swift        # Capture → Metal → glasses, frame timing
    │   └── SpatialShaders.metal         # Per-pixel ray cast
    │
    └── Vendor/                          # Vendored C dependencies
        ├── hidapi/                      # USB HID library (macOS IOKit)
        ├── fusion/                      # AHRS sensor fusion
        └── xreal-imu/                   # XReal Air IMU driver, bias learning
```

## Known Limitations

- **Private API** – `CGVirtualDisplay` is undocumented by Apple and could break in a future macOS update.
- **No App Store** – private API and USB HID access mean distribution via GitHub/Homebrew only.
- **3DoF only** – the XReal Air tracks rotation, not position. Leaning towards the picture does not bring it closer.
- **Slow sideways drift is possible** until the glasses have lain still once (a few seconds are enough), and right after a large temperature change.

## Contributing

Contributions welcome! Some ideas:

- [ ] CGDisplayStream fallback for macOS 13 ScreenCaptureKit compatibility
- [ ] Use the mounting angle between IMU and display from the factory calibration
- [ ] Window management helpers (snap to left/right halves)
- [ ] DMG background image

## References

- [xrealair-sdk-macos](https://github.com/adidoes/xrealair-sdk-macos) — C driver for XReal Air IMU on macOS
- [Fusion](https://github.com/xioTechnologies/Fusion) — AHRS sensor fusion library
- [sidecar-portrait-macos](https://github.com/toho-stdio/sidecar-portrait-macos) — ScreenCaptureKit → Metal → external display pattern
- [Breezy Desktop](https://github.com/wheaney/breezy-desktop) — Linux spatial desktop for XR glasses (ideas for scan-out compensation and smooth follow)
- [ar-drivers-rs](https://github.com/badicsalex/ar-drivers-rs) — Layout of the factory display calibration
- [FluffyDisplay](https://github.com/tml1024/FluffyDisplay) — Simple CGVirtualDisplay wrapper
- [BetterDisplay](https://github.com/waydabber/BetterDisplay) — Production virtual display manager
- [macOS Headers — CGVirtualDisplay](https://github.com/w0lfschild/macOS_headers/blob/master/macOS/Frameworks/CoreGraphics/1336/CGVirtualDisplay.h) — Private API headers

## License

[MIT](LICENSE) — do whatever you want with it.
