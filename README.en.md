# MicStay

[简体中文](README.md) · **English**

A tiny macOS menu bar app that keeps selected microphones awake, so Bluetooth headsets respond right away when you start voice input instead of lagging or dropping off.

## Why MicStay

Many Bluetooth headsets drop their voice channel or go into low-power sleep seconds after recording stops. The next time you trigger dictation or push-to-talk, the first second or two gets clipped—or the headset disconnects altogether. MicStay keeps your chosen mic stream open in the background so it stays ready.

Most macOS Bluetooth audio tools block headset mics so music stays in stereo. MicStay does the opposite for workflows built around frequent voice input. While active, if the same headset is also set as your audio output, playback stays in lower-quality call mode and battery drains faster—use separate speakers for music, or simply toggle MicStay off when you don't need the mic.

## Features

- Check status and toggle keep-alive right from the menu bar
- Pick and remember one or more headsets without touching your other mics
- Automatically activate when a chosen headset connects and release it on disconnect
- Read and immediately discard audio buffers in memory—no recording, no disk writes, and no network requests

## Requirements & Permissions

Works on both Apple Silicon and Intel Macs.

Microphone permission is required on first use. While MicStay is active, macOS shows its standard orange microphone indicator in the menu bar.

## License

[MIT License](LICENSE)
