# MicStay

[简体中文](README.md) · **English**

A lightweight macOS menu bar utility that keeps selected audio input streams open, reducing wake-up delay when Bluetooth headsets and similar devices resume from idle sleep.

## Why MicStay

Many Bluetooth headsets—and some audio interfaces with power-saving behavior—drop their voice channel or enter a low-power state seconds after recording stops. When you trigger dictation, voice input, or a call again, the first few seconds are often missed, or the device disconnects altogether. MicStay keeps selected input streams open in the background so they remain ready.

## Features

- **Works with any input device**: Supports Bluetooth, USB, built-in microphones, Continuity Camera, aggregate, and virtual audio inputs
- **Separate selection and saved list**: Clicking an item in the main list generally applies to the current session only; use **Manage Saved Devices** to save devices across launches (changing a saved device's checkmark in the main list also updates its saved launch state)
- **Opt-in by default**: Starts disabled on a clean install—never pre-selects a microphone or requests microphone access until you enable it
- **Sleep and restart recovery**: Stops streams before system sleep and restores them after wake or audio service restarts
- **Launch at Login**: Supports starting automatically when you log in
- **Bilingual UI**: Supports Simplified Chinese and English interfaces, following macOS language settings by default
- **Strictly local and offline**: Reads and immediately discards audio data in memory—never recording, analyzing audio content, writing to disk, or making network requests

## Usage Notes & Limitations

- **Bluetooth call mode and battery impact**: When an active Bluetooth headset is also set as your system audio output, macOS stays in two-way call mode, which may lower playback quality (such as switching to mono call mode) and increase battery drain depending on your device and connection. When the microphone is not needed, disable MicStay in the menu or switch audio output to another device.
- **System-layer scope**: MicStay manages input streams strictly at the macOS audio layer and does not modify device firmware or hardware power policies, so results vary by hardware model and connection.
- **Menu status and system indicator**: Statuses such as "Active" and "Disabled" reflect whether MicStay is currently maintaining an input stream—not whether the microphone itself is muted or used by another app. While streams are active, macOS displays its standard orange menu bar microphone indicator.

## Requirements & Installation

Requires **macOS 13.0 or later** on Apple Silicon (`arm64`) or Intel (`x86_64`) Macs.

Prebuilt archives (`universal`, `arm64`, `x86_64`, plus `SHA256SUMS.txt`) are available on [Releases](https://github.com/vcme86/mic-stay/releases). Choose `universal` if you are unsure of your Mac architecture.

Open-source builds use an **ad-hoc signature** (`codesign --sign -`) without an Apple Developer ID or notarization. Moving `MicStay.app` to `/Applications` does not bypass macOS security checks; on first launch, verify the download source and click **Open Anyway** in **System Settings → Privacy & Security** rather than disabling Gatekeeper globally. Microphone permission is requested when enabling MicStay, and because ad-hoc signatures rotate their code identity on rebuilds, macOS may ask to re-allow Gatekeeper, permissions, or login items after updating.

## Building from Source

Requires Xcode or Apple Command Line Tools (`build.sh` copies the prebuilt [AppIcon.icns](Resources/AppIcon.icns) directly, so full Xcode is optional for local builds). From the repository root:

```sh
bash scripts/run-tests.sh
bash scripts/build.sh --arch host
```

Pass `--arch host` to compile only for your current Mac architecture (ideal for daily use or local development), or omit it for a universal binary at `build/MicStay.app`. Run `bash scripts/release.sh` to package all three release archives and `SHA256SUMS.txt` (requires full Xcode for cross-architecture compilation). Only run `swift scripts/generate-icon.swift` when modifying the app icon script itself.

## Feedback & Security

- Open a GitHub Issue for bug reports or feature suggestions
- Please report security issues privately through GitHub Security Advisories instead of posting public details

## License

[MIT License](LICENSE)
