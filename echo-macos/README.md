# Echo for macOS

Echo displays and controls a Windows desktop streamed by Pulse. It requires macOS 14 or later, Metal and hardware H.264 decoding. The installer builds Echo for the Mac running it and launches `~/Applications/Echo.app`.

## Install and connect

1. Install Apple's Command Line Tools if needed with `xcode-select --install`. From the `echo-macos` directory, run the installer.

   ```sh
   /bin/bash ./Install-Echo.command
   ```

2. In Pulse on Windows, click **Export host.json** and transfer the file directly to your Mac. It contains the PC's address, port and public certificate fingerprint. In Echo, click **Import Pulse profile…** and select the file. Import a new profile when switching PCs. [Windows setup](../pulse-windows/README.md)
3. In Pulse, click **Pair Mac**. Enter the eight-digit PIN in Echo, choose a display profile and click **Connect to desktop**. Echo reuses the saved pairing on subsequent connections.

| Profile in Echo | Windows desktop |
| --- | --- |
| Retina below the camera | 2560 × 1600 at 60 Hz, below the MacBook camera |
| Full panel | 2560 × 1664 at 60 Hz |
| External 4K monitor | 3840 × 2160 at 60 Hz |
| Current PC desktop | The current desktop dimensions and source refresh rate |
| Match my Mac | One Windows pixel per usable Mac point, rounded down to even dimensions, at 60 Hz |

**Match my Mac** uses the active macOS display scaling. In full screen it fits the desktop below the camera. For example, a 1710 × 1112-point display with a 37.5-point top inset requests **1710 × 1074**. Select **Open in a window** for a resizable desktop. The initial content area is 1280 × 800 points when it fits. The title bar is outside that area.

While you drag a window edge, Echo scales the current image proportionally. When you release it, Echo requests the new size if the Windows virtual display supports it. The window stays open while Pulse switches modes and Echo reconnects. The green window button or **Control + Command + F** switches between windowed and full-screen views. If the driver lacks a requested mode, Echo displays the size Windows is using. You can add a mode on the PC. [Windows virtual display setup](../pulse-windows/monitor/README.md)

When the exact mode is missing at connection time, Echo looks for a Windows mode within 2% of the Mac viewport's aspect ratio. It prefers a mode that covers the viewport in both dimensions. For a 1710 × 1074 viewport with a choice of 1920 × 1080 or 2560 × 1600, Echo requests 2560 × 1600. If no mode has a similar shape, it selects the closest width and height.

When an older Pulse cannot negotiate **Match my Mac**, Echo tries the fixed **Retina** profile once with the saved pairing. The desktop shows the actual dimensions and a reminder to update Pulse. Echo keeps your window choice and tries **Match my Mac** on the next connection.

The three fixed-size profiles and **Match my Mac** use the Windows virtual display. If you use Windows App, first verify that Echo displays the desktop and accepts input. Leave Echo with **Control + Option + Esc**, click **Switch from Windows App to Retina** in Pulse, then reconnect. The Windows session keeps its programs open.

## Use Mac editing shortcuts in Windows

With the Windows desktop focused, **Option + Tab** switches windows. Hold either Option key and press Tab again to move through the list. Add **Shift** to go back, then release Option to activate the highlighted window. Press **Esc** while holding Option to cancel. **Command + Tab** still switches Mac apps.

The four arrow keys move the caret in Windows text fields. Hold **Shift** to extend a selection. In Echo's default text mode, **Option + Left/Right** moves by word and **Option + Up/Down** moves by paragraph. **Command + Left/Right** moves to the start or end of a line, and **Command + Up/Down** moves to the start or end of the document. Add **Shift** to select the same distance. The Windows app determines word and paragraph boundaries.

Either Option key also works with the Mac input source for typing accents and symbols. Press **Control + Option + K** to switch to physical keyboard mode when an app or game needs Windows key combinations. Press it again to return to Mac text editing.

## Clipboard, microphone and display checks

- **Copy text.** Enable **Share copied text during the session**. In Windows Notepad, copy a phrase with **⌘C**. Hide Echo with **Control + Option + H** and paste into TextEdit with **⌘V**. Copy another phrase in TextEdit, return to Echo and paste in Windows. The limit is 500,000 UTF-8 bytes per copy.
- **Copy from Finder to Windows.** Before connecting, enable **Share copied files and folders**. Copy files or folders in Finder with **⌘C**, switch to Echo, open the destination in File Explorer and press **⌘V**. If the transfer is still running, Echo holds the paste until Windows confirms the files. Switching away from Echo, typing or clicking another target cancels the pending paste. When Echo displays **Ready to paste in Windows**, you can paste again in your chosen destination.
- **Copy from Windows to Finder.** During the session, select items in File Explorer and press **⌘C**. Wait for **Ready to paste in Finder** in Echo, switch to Finder, open a destination folder and press **⌘V**. Echo puts native file URLs on the Mac clipboard after verifying every file. Multiple selections, nested folders, empty folders and empty files are supported. Copying something else on the Mac during receipt keeps that newer clipboard. File sharing starts off, remembers your choice and works independently of text sharing. The transfer uses the existing pairing.
- **Hear Windows on the Mac.** Choose your speakers or headphones in macOS **System Settings → Sound → Output**. Echo follows the Mac's output and resumes playback when the audio device becomes available after an interruption.
- **Send microphone audio.** Select your input in macOS **System Settings → Sound → Input**. Enable **Send my microphone to Windows** in Echo and grant microphone access when prompted. In the Windows app, select **CABLE Output** or **Hi-Fi Cable Output**. **Control + Option + M** toggles the microphone during a session. [Windows audio setup](../pulse-windows/monitor/README.md)
- **Check the frame rate.** The performance overlay is hidden by default. Press **Control + Option + I**. The overlay shows the decoded pixel dimensions. The down arrow counts received frames, **Dec.** counts decoded frames and **Display** counts new frames that Metal confirms were presented. Keep motion on screen for 60 seconds with Echo in front. Copy `~/Library/Logs/Echo/latest-session.csv` before starting another session.
- **Leave the desktop.** Press **Control + Option + Esc** or close the desktop window.

Echo stages received files in `~/Library/Caches/local.pulse.echo/ClipboardFiles`. When file sharing connects, it removes abandoned partial transfers and completed selections older than seven days, keeping the selection currently on the clipboard. Pasting into a Finder destination creates an independent copy there.

## Measure input latency

To measure the delay from a key press in Echo to the new frame presented on the Mac, build the test chart on the PC. Open an x64 Visual Studio Developer Command Prompt in `pulse-windows\tests` and run the following command. [Windows test chart](../pulse-windows/tests/LatencyChart.cpp)

```bat
cl /nologo /O2 /std:c++17 /EHsc LatencyChart.cpp user32.lib gdi32.lib /link /SUBSYSTEM:WINDOWS
```

Connect with the **2560 × 1600 Retina** profile, run `LatencyChart.exe` on Windows and give its window focus. In Echo, choose **Measure input latency…** from the Echo menu or press **Control + Option + L**. Press **F8** once per prompt, waiting for the count to advance each time. On some Mac keyboards, hold **Fn** to send F8. Echo compares six presses with its normal display-paced queue and six showing the latest decoded frame. The normal queue holds up to three frames. The local `~/Library/Logs/Echo/input-latency.csv` contains the queue policy, sample number and elapsed times to decode and display.

## Build and test

To build without launching Echo, pass a destination named `Echo.app`.

```sh
/bin/bash ./Install-Echo.command --build-only "$TMPDIR/Echo.app"
```

From the same directory, run `/bin/bash tests/test-video-color.sh` to check Metal color conversion with generated BT.601 and BT.709 samples. Run `python3 tests/test-file-clipboard.py` for a local TLS file-transfer test with a private pasteboard, or `/bin/bash tests/test-legacy-pulse.sh` to verify the connection flow for older hosts. These tests run locally.

Run `/bin/bash tests/test-navigation-keys.sh` to check the Windows task switcher, Mac editing shortcuts and modifier releases when Echo loses focus.

Run `/bin/bash tests/test-audio-playback.sh` with an available Mac output to check that both stereo channels resume after repeated Core Audio interruptions. The test mutes its own mixer while checking the signal.
