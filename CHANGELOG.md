# Changelog

## Unreleased

### Changed
- The panel is now a compact studio console: 400×620 instead of the 860 pt scrolling stack, with **Sound / Controls / Spatial** tabs, a pinned transport, and a 400×560 minimum when opened as a window. Noise, EQ and the transport stay in the first view; nothing important lives below the fold.
- Noise control became the hero of the Sound tab: a three-way selector on a recessed well, a 20-segment ambient meter with drag, arrow-key and VoiceOver control, and a Focus on Voice row that appears only in ambient mode.
- The equalizer is a live curve over five faders instead of a rack with a dashed line. The curve redraws while dragging, double-clicking a fader resets that band, and the whole rack still writes once per drag. EQ presets moved into the module header.
- A new visual system replaces the previous card stack: warm faceplate, graphite wells, one copper signal colour, and authored light/dark palettes. The active tab, selected noise mode, faders, meter and battery share the copper accent; green is reserved for connection/charging, orange for refusals, red for low battery.
- Connection and failure are the same console surface: model, status, a readable error well, a larger primary action, and a direct link to Bluetooth Settings. The connecting state no longer repeats “connecting” twice.
- Custom faders and the ambient meter are keyboard- and VoiceOver-accessible; the transport and every menu remain native. Settings that the headset refuses still report the refusal and snap back to the headset's value.
- The menu-bar panel's content now clips above the footer and scrolls inside the active tab, so the transport is always reachable at the 400×560 minimum.
- Power Off now lands on a **Turned off** panel with a Connect action, instead of immediately trying to reconnect to the headset the user just switched off.

### Fixed
- The app pegged one CPU core for the entire life of the connection. The RFCOMM worker thread pumped its run loop with `RunLoop.run(mode:before:)`, but a run loop with no attached source returns immediately instead of sleeping, so the "wait" was a busy loop at 100% on a background thread (observed as ~95% in Activity Monitor). The worker now attaches an `NSMachPort` source before opening the channel, so the pump blocks until an IOBluetooth callback or its tick, and `close()` wakes it with `perform` instead of waiting out the tick.
- Toggling DSEE Extreme could fail with "The headset refused to change DSEE Extreme" while the headset had in fact applied it: the write is acknowledged before it takes effect, so the immediate read-back still showed the old value. The setter now polls for up to a second before reporting a refusal.
- `xm5ctl test` restores the EQ preset it started from; writing a band moves the headset onto Custom, so restoring only the levels left the preset changed.
- Virtual-speaker width is remembered across launches (`spatial.width` in the app's defaults); the toggle itself still starts off, because starting a system-wide audio tap mutes every other app and an app launched at login should not do that silently.
- `-spatialTest` logs the effective width, so the stored setting can be checked without touching the UI.
- `SONY_DEBUG` was re-read through `ProcessInfo.environment` on every received frame and every write, allocating a dictionary copy on the RX path; it is resolved once per transport.

## 1.0 — 2026-11-01

First working release, verified against WH-1000XM5 firmware 2.5.1.

### Added
- `SonyMDR` protocol library: frame codec, RFCOMM transport over `IOBluetooth`, request/response session with sequence matching, notification stream, capability negotiation from the support-function tables.
- `SonyDevice` typed layer with `DeviceState` snapshots and setters that verify by read-back, throwing `DeviceError.refused` when the headset keeps the old value: noise cancelling / ambient (1-20) / off, focus on voice, EQ presets and 6 bands, DSEE Extreme, connection priority, Speak-to-Chat (state, sensitivity, resume timer), auto pause, auto power off, touch panel, multipoint, playback transport, power off.
- `SonyXM5` menu-bar extra: header with model, firmware, codec, live battery; noise control, equalizer, sound, behaviour cards; transport and power-off in the footer. `-showWindow` opens the same panel as a normal window for UI testing.
- `xm5ctl` CLI: `state`, `set …`, `raw`, `notify`, `test` (writes every setting, checks read-back, restores the original state).
- `scripts/make_app.sh`: builds and ad-hoc signs `build/SonyXM5.app` with the `LSUIElement` / Bluetooth usage plist.

### Changed
- The footer gained a **Quit** action beside Power Off. The app is an `LSUIElement` menu-bar extra, so it has no Dock icon or app menu to quit from, and the button also carries ⌘Q for when the panel has focus.
- The panel resizes: the standalone window carries a live resize control with a 400×520 minimum, form rows stretch with it, and the noise control caps at 460 pt so it stays centred instead of spreading across a wide window. The menu-bar popover keeps its fitted size.
- Noise Control is an icon picker rather than a text segmented control: a head glyph with a solid ring for Noise Cancellation, a plain head for Off, a dashed ring for Transparency, each with its label underneath. The active mode sits on a solid accent chip with a white glyph, so the current state is readable at a glance rather than inferred from a faint tint.
- "Off" is modelled as noise control *disabled* (no mode) all the way through the view, so the picker highlights Off when the headset reports it rather than matching a fabricated `NoiseMode` raw value.
- Spatial Audio is now a binaural virtual-speaker stage instead of an `AVAudioEnvironmentNode` with a centred source, which rendered left and right identically and therefore added latency for no effect: each channel is delayed by its speaker's interaural time difference and leaks into the far ear through a 1.8 kHz head-shadow low-pass. `width` scales both from plain stereo (0) to speakers at ear level (1). Exposed in the panel as a Virtual Speakers toggle with a Width slider.
- Equalizer is a graphic rack: six vertical faders built on the real `NSSlider.isVertical` control (no rotated or hand-drawn sliders), each with its live level above and band label below, committing to the headset once per drag instead of per pixel.
- Preset recall lives in the Equalizer section header as a borderless menu, so the rack and its current preset read as one control.
- Speak-to-Chat sensitivity and resume-timer rows appear only while Speak-to-Chat is on.
- The panel is one surface instead of a stack of `Form` cards: `DesignSystem.swift` holds the tokens (row height, divider inset, radius, type sizes) and the `PanelGroup` / `SettingRow` / `SelectMenu` components, so sections differ by spacing and a 10.5 pt tracked caption rather than by a border. Every numeric readout is tabular.
- Selectable rows (connection priority, voice detection, resume timer, auto power off, EQ preset) are borderless value-plus-chevron menus rather than full-width popup buttons, which out-weighed the switches beside them at 400 pt.
- The equalizer bay draws a dashed 0 dB scale line behind the faders, the header's battery carries a level-accurate symbol and a thin meter tinted only when low, and the footer centres the transport with Power Off set apart rather than in the button run.
- The menu-bar popover is a fixed 860 pt tall panel that scrolls; the standalone window still resizes from 400×520. Both open the same `ControlsPanel`.
- `-appearance light|dark` pins the panel appearance for screenshots.

### Fixed
- Toggles and faders exposed no accessibility name: VoiceOver announced six unnamed checkboxes. Rows now label their control with the row title, and each fader reads its band and level.
- DSEE Extreme stayed enabled while LDAC was active, where Sony drops it; the row is disabled and says why.
- The session pump wrote a line to stderr for every received frame, which flooded the console.
- Spatial Audio never actually spatialised: naming the output device as the aggregate's main/clock sub-device makes Core Audio hand the tap back as a mono downmix (measured: L/R correlation 0.97, both channels identical). A tap-only aggregate delivers true stereo (correlation 0.003, left channel carrying only its own 440 Hz, right only its 660 Hz) at the tap's own 48 kHz with zero underruns and zero dropped frames over 10 s.
- The spatial ring started reading the instant the first tap buffer arrived, so every burst boundary starved the render: 18 silent blocks per 10 s through the XM5. It now waits for a 60 ms head start and drops the oldest audio instead of the newest when the two clocks drift.
- `xm5ctl notify` no longer fails to compile against a non-`nonisolated` notification stream.
- Recalling a preset overwrote that preset's stored curve with the levels on screen: a `0x58` write is both a selection *and* a curve write on FW 2.5.1. Selection now sends the preset id with a zero band count, which the headset answers with the recalled bands, so presets stay read-only.

### Known limits
- Touch-panel and multipoint writes are refused by FW 2.5.1; the UI reports the refusal.
