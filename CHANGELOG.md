# Changelog

## 1.0.0-beta.3 · 2026-12-02

- Fixed **Option + Tab** in Echo's default keyboard mode. Hold either Option key to cycle through Windows apps and add Shift to reverse direction.
- Fixed an issue where dedicated arrow keys typed 4, 8, 6 and 2 with Windows Num Lock on. The numeric keypad still follows Num Lock.
- Added Mac editing shortcuts for words, paragraphs, lines and documents. Both Option keys use the Mac input source for symbols in text mode. [Keyboard controls](echo-macos/README.md#use-mac-editing-shortcuts-in-windows)

## 1.0.0-beta.2 · 2026-12-02

- Windows desktop audio now follows the Echo session. Pulse routes apps using the Windows default output to **Steam Streaming Speakers** or **VB-CABLE**, captures that output and restores the previous playback devices after disconnect. The Mac microphone uses a separate cable. [Audio setup](pulse-windows/monitor/README.md#hear-the-windows-desktop-only-in-echo)
- Fixed choppy sound when Windows delivered audio a few milliseconds late. Pulse buffers incoming samples and sends 960 stereo frames every 20 ms at 48 kHz. Previously a late callback could insert a silent packet between two real ones.
- Echo resumes stereo playback when Core Audio interrupts the output or the Mac switches audio devices.

## 1.0.0-beta.1 · 2026-12-02

### Display and input

- Corrected the SDR color conversion that made saturated colors look dull. Echo also preserves contrast in small text when macOS scales the image for a Retina display.
- The performance overlay is hidden by default. **Control + Option + I** toggles it. Echo remembers the overlay setting and the last window or full-screen choice.
- Added **Match my Mac**. It requests the size of the Echo window or the usable full-screen area below the camera. Echo shows the active Windows resolution when the virtual display cannot supply an exact match.
- Echo can draw the pointer locally when Pulse supports it. Echo synchronizes playback to the display and holds up to three decoded frames to accommodate irregular arrival times. On supported built-in Retina panels, a full-width native stream avoids an extra scaling pass.
- Added **Measure input latency…** and a Windows test chart. The test measures the time from a test keystroke to its visible response on the Mac. [Input latency test](echo-macos/README.md#measure-input-latency)
- A 2560 × 1600 playback session on an M3 MacBook Air averaged 59.42 presented FPS over 76 minutes of continuous playback. [Measurement results](README.md#measured-retina-performance)

### Clipboard

- Copy files, folders and multiple selections between Finder and File Explorer in either direction. Enable **Share copied files and folders** before connecting. Echo and Pulse verify each file with SHA-256 before publishing the selection to the receiving clipboard.
- A two-computer test verified a 6 MiB binary in each direction, accented names, nested folders, empty files and empty folders. The destination file hashes matched the sources.

## Planned for the next version

- Begin redirecting devices connected to the Mac into Windows, starting with a PlayStation 5 DualSense controller connected over USB or Bluetooth. Testing with a physical controller is pending.
