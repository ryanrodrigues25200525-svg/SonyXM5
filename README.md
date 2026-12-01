# Sony XM5 for macOS

A native, minimal macOS menu-bar app and CLI for **Sony WH-1000XM5** headphones: noise control, 10-preset 6-band EQ, DSEE Extreme, connection priority, Speak-to-Chat, auto pause, auto power off, playback transport, plus **Spatial Audio with live WH-1000XM5 head tracking** and an optional **7.1 virtual surround Core Audio HAL driver**.

No Chromium, no Electron, no background Bluetooth helper daemon: pure Swift 6, SwiftUI, `IOBluetooth` RFCOMM, `IOKit` HID, and Core Audio.

<p align="center">
  <img src="docs/listen-dark.png" width="260" alt="Listen tab (Dark)" />
  <img src="docs/listen-light.png" width="260" alt="Listen tab (Light)" />
  <img src="docs/headset-dark.png" width="260" alt="Headset tab (Dark)" />
</p>

## Architecture

```text
Sources/
  SonyMDR/     Sony MDR v2 protocol library (frame codec, RFCOMM transport, session, typed device)
  SonyXM5/     Minimal SwiftUI menu-bar app, HID head tracker, and binaural spatial engine
  xm5ctl/      CLI for scripting, raw frames, and round-trip protocol checks
Driver/
  SonyXM5Spatial.c   Lightweight 8-channel 7.1 virtual Core Audio HAL AudioServerPlugIn
Tests/
  SonyMDRTests/      Unit tests for framing, EQ writes, notifications, and disconnect lifecycle
scripts/
  make_app.sh        Builds release SonyXM5.app (with SonyXM5Spatial.driver bundled inside)
  build_driver.sh    Compiles Driver/SonyXM5Spatial.c into build/SonyXM5Spatial.driver
  install_driver.sh  Installs SonyXM5Spatial.driver to /Library/Audio/Plug-Ins/HAL/
  uninstall_driver.sh Removes SonyXM5Spatial.driver and restarts coreaudiod
```

## Build & Install

Requires macOS 15+ and Xcode / Swift 6 toolchain.

```sh
./scripts/make_app.sh                  # builds build/SonyXM5.app + bundled 7.1 HAL driver
cp -R build/SonyXM5.app /Applications/
open /Applications/SonyXM5.app         # headphones icon appears in the menu bar
```

The app runs as `LSUIElement` (menu-bar only, no Dock icon) and connects automatically to a paired WH-1000XM5 over Bluetooth RFCOMM.

Optional launch flags for development:
- `-showWindow`: open the panel in a resizable window
- `-appearance light|dark`: pin light or dark mode
- `-snapshot <path> [-tab listen|headset] [-scenario ambient|nc|off|notice|failed|connecting|poweredOff]` (debug builds): render offscreen PNG snapshots

### Spatial Audio & 7.1 Virtual Driver

- **Stereo HRTF + Live Head Tracking** works out of the box using a Core Audio process tap and your WH-1000XM5's built-in `#AndroidHeadTracker#1.0` Bluetooth HID IMU (`UsagePage 0x20`, `Usage 0xE1`).
- **Discrete 7.1 Surround** requires installing the included `SonyXM5Spatial.driver` Core Audio HAL plug-in—either click **Install 7.1** inside the app or run:
  ```sh
  ./scripts/install_driver.sh
  ```
  To remove it later:
  ```sh
  ./scripts/uninstall_driver.sh
  ```
- Note: macOS will ask for **Bluetooth** permission (headset control), **Audio Capture** permission (stereo process tap), and **Microphone** permission (required by macOS TCC to read the 7.1 virtual loopback input stream).

### CLI (`xm5ctl`)

```sh
swift build -c release --product xm5ctl
.build/release/xm5ctl state                    # full typed snapshot
.build/release/xm5ctl set noise ambient 12     # off | nc | ambient [level]
.build/release/xm5ctl set dsee on
.build/release/xm5ctl set priority connection  # sound | connection
.build/release/xm5ctl set stc on | autopause on | touch off | multipoint on
.build/release/xm5ctl set poweroff never       # removed | never
.build/release/xm5ctl set preset 0xA2          # EQ preset id
.build/release/xm5ctl set band 0 +6            # band index, dB
.build/release/xm5ctl raw 66 02 01             # raw frame + reply
.build/release/xm5ctl notify 10                # stream unsolicited notifications
.build/release/xm5ctl test                     # write/read-back every setting, then restore
```

### Tests

```sh
swift test
```

## How It Works

### Bluetooth Control Channel (`SonyMDR`)
Sony headphones expose settings over a Bluetooth Classic RFCOMM serial channel (MDR v2 UUID), separate from A2DP audio. `SonySession` serializes framed `[type, seq, ...payload]` commands with alternating sequence ACKs and routes unsolicited notifications to an `AsyncStream`. `SonyDevice` reads the headset's capability tables during `start()`, writes atomic multi-band EQ frames (`0x58`), updates live on `0x59` / `0x69` / `0x25` notifications, and verifies setters by read-back so refused writes are surfaced honestly rather than faked in the UI.

### Spatial Audio & Head Tracking (`SpatialAudio.swift`, `HeadTracker.swift`)
- **Head tracking:** Reads live 14-byte AOSP Head Tracker HID input reports directly from the WH-1000XM5 IMU via `IOHIDManager`, decodes the axis-angle rotation vector into smoothed relative yaw with gentle auto-recentering, and powers down the IMU when disabled to preserve battery.
- **Binaural rendering:** `StudioSpatialRenderer` uses a flat-response Brown-Duda spherical head model (Woodworth fractional ITD delay + smooth 1-pole acoustic head-shadowing + subtle damped studio early reflections) with constant-power stereo crossfeed and automatic 7.1 surround detection when discrete surround channels are present.

## Verified Behaviour

Tested live against **WH-1000XM5 (Firmware 2.5.1)** on macOS:

| Capability | Write | Read-back |
|---|---|---|
| Noise Cancelling / Ambient (1–20) / Off | ✅ | ✅ |
| Focus on Voice | ✅ | ✅ |
| EQ presets & 6-band ±10 dB faders (atomic write) | ✅ | ✅ |
| DSEE Extreme (auto-disabled on LDAC) | ✅ | ✅ |
| Connection Priority (Sound quality / Stable) | ✅ | ✅ |
| Speak-to-Chat (on/off, sensitivity, resume timer) | ✅ | ✅ |
| Pause When Removed / Auto Power Off | ✅ | ✅ |
| Playback transport & Power Off | ✅ | — |
| Spatial Audio + WH-1000XM5 HID Head Tracking | ✅ | — |
| Touch Panel | ❌ refused by FW 2.5.1 | — |
| Connect to 2 Devices (Multipoint) | ❌ refused by FW 2.5.1 | — |

On FW 2.5.1, the headset refuses `0xD8` writes for Touch Panel and Multipoint by echoing the previous value. The UI surfaces the refusal and snaps the switch back to the headset's real state.

## Limitations

- Fixed EQ presets (`0x00–0x17`) are read-only; editing any band writes to `Custom` (`0xA0`).
- DSEE Extreme is unavailable while LDAC is active.
- Only WH-1000XM5 has been verified end-to-end. Other Sony MDR v2 headsets (WH-1000XM6, WF-1000XM5, ULT WEAR) share the protocol and capability tables, but are untested.
- Independent open-source project; not affiliated with Sony.

## License

MIT — see [LICENSE](LICENSE).
