# Changelog

## Unreleased

### Display and input

- Corrected the SDR color conversion that made saturated colors look dull. Echo also preserves contrast in small text when macOS scales the image for a Retina display.
- Added **Match my Mac**. It requests the size of the Echo window or the usable full-screen area below the camera. Echo shows the active Windows resolution when the virtual display cannot supply an exact match.
- Echo can draw the pointer locally when Pulse supports it. The interactive video path presents the newest decoded frame at the next display refresh.
- Added **Measure input latency…** and a Windows test chart. The test measures the time from a test keystroke to its visible response on the Mac. [Input latency test](echo-macos/README.md#measure-input-latency)

### In progress for this version

- Copying files and folders through the clipboard in both directions between macOS and Windows is under development. End-to-end verification is pending.

## Planned for the next version

- Begin redirecting devices connected to the Mac into Windows, starting with a PlayStation 5 DualSense controller connected over USB or Bluetooth. Testing with a physical controller is pending.
