# Pulse for Windows

Pulse streams the signed-in Windows desktop to Echo on a Mac over the local network. It captures the screen with DXGI, encodes H.264 with NVIDIA NVENC and captures desktop audio with WASAPI. Echo sends keyboard and pointer input and can share clipboard text and microphone audio.

## Build and install

1. Install **64-bit CPython 3.13** with Tcl/Tk and **Visual Studio Build Tools** with the **Desktop development with C++** workload, the x64 MSVC compiler and the Windows SDK. The build creates a virtual environment under `.build` and installs the versions listed in `requirements.txt`. [Python for Windows](https://www.python.org/downloads/windows/) · [Microsoft C++ Build Tools](https://learn.microsoft.com/en-us/cpp/build/vscpp-step-0-installation?view=msvc-170)
2. Open PowerShell in the `pulse-windows` directory. Run both commands as your usual Windows user. If you have multiple Python installations, pass `-Python` followed by the full path to the 64-bit Python 3.13 executable.

   ```powershell
   .\Build.ps1
   .\Install.ps1
   ```

   The build compiles the native display and audio helpers from `src/PulseDisplay.cpp` and `src/PulseAudio.cpp` and bundles them in `dist/Pulse.exe`. The installer places Pulse in `%LOCALAPPDATA%\Programs\Pulse-Native` and adds **Start → Pulse and Echo → Pulse**. To update, end the stream, quit Pulse and run both commands again. Existing pairings survive an update.
3. Install the NVIDIA driver and FFmpeg with `ddagrab` and `h264_nvenc`. The virtual display enables the Retina, 4K and **Match my Mac** profiles. Desktop audio needs **Steam Streaming Speakers** or **VB-CABLE** on Windows. Using the Mac microphone at the same time requires a separate virtual cable. [GPU, display and audio setup](monitor/README.md)
4. Put both devices on the same trusted LAN. Pulse listens on an IPv4 address with a Windows **Private** or **Domain** network profile. To allow the installed executable through Windows Firewall, run `.\Allow-LAN.ps1` in an elevated PowerShell window. If you elevate as another user or installed elsewhere, pass `-Program` and the full path to the installed `Pulse.exe`. The rule covers that executable, TCP port **48770** and the local subnet.

## Pair a Mac

1. Launch Pulse. On first run, it creates a private key, a TLS certificate and an empty pairing list in `%LOCALAPPDATA%\Pulse\Identity`. Each host generates its own identity.
2. Click **Export host.json**. Transfer that file directly to the Mac through a trusted channel. It contains `host`, `port` and the public certificate fingerprint in `cert_sha256`.
3. Import the profile in Echo. Click **Pair Mac** in Pulse and enter the eight-digit PIN in Echo. The PIN expires after three minutes and can be used once. Echo verifies the certificate fingerprint before sending the PIN. Windows stores a hash of the access token. [Echo setup](../echo-macos/README.md)
4. In Echo, select **Current PC desktop** for the existing primary display, **Retina below the camera** for a fixed 2560 × 1600 mode or **Match my Mac** for the usable Mac screen or window size. When Echo disconnects, Pulse restores the previous display layout. **Forget devices** revokes this Windows user's saved pairings.

With multiple network interfaces, launch Pulse with `--bind-ip` and the IPv4 address of the desired local interface. To export a profile from the command line, pass `--export-host` and a destination path. Export again if the PC's address changes. Keep host profiles, private keys, pairing data, logs and machine-specific settings on their owning devices.

## Verify

- Move a window while the Echo overlay is visible (**Control + Option + I**). Check the decoded dimensions and **Display**, the number of frames presented per second on the Mac.
- To measure input delay, run the Windows latency chart and choose **Measure input latency…** in Echo. The test times how long a test keystroke takes to produce a visible change on the Mac. [Echo test instructions](../echo-macos/README.md#measure-input-latency) · [Windows latency chart](tests/LatencyChart.cpp)
- Enable clipboard sharing in Echo. Use **⌘C** to copy text from Notepad and paste it on the Mac. Copy a different phrase on the Mac and paste it in Windows with **⌘V**.
- Play a video in a Windows browser with its output set to **Default**. Check that you hear it on the Mac and that the PC speakers are silent. Disconnect Echo while the video plays and check that sound returns to the PC. [Desktop audio setup and checks](monitor/README.md#hear-the-windows-desktop-only-in-echo)
- Enable the microphone in Echo. In a Windows recording app, select the dedicated **Hi-Fi Cable Output** or **CABLE Output** and record a short phrase while the video plays. Pause the video and play back the recording to check your voice.
- After building, run the identity, session, audio routing and file clipboard tests from `pulse-windows`. They use temporary directories and loopback TLS.

  ```powershell
  .\.build\venv\Scripts\python.exe -B -m unittest discover -s tests -v
  ```

Pulse source is licensed under MIT. Drivers and dependencies retain their own licenses. [Project license](../LICENSE)
