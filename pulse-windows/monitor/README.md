# Windows video, virtual display and audio

Pulse uses a local FFmpeg installation. **Current PC desktop** captures the current primary display. Install the virtual display to use **Match my Mac** or the fixed Retina and 4K modes. Windows desktop sound and the Mac microphone use independent audio devices. The combinations below support both directions at once.

## Enable hardware video encoding

1. Look up the GPU in NVIDIA's **H.264 (AVC) YUV 4:2:0** column and install the matching driver. [NVIDIA encoder support matrix](https://developer.nvidia.com/video-encode-decode-support-matrix) · [NVIDIA drivers](https://www.nvidia.com/drivers/)
2. Install FFmpeg in PowerShell, then open a new terminal to pick up the updated `PATH`. You can also extract Gyan's x64 build and add its `bin` directory to the current user's `PATH`. [FFmpeg Windows downloads](https://ffmpeg.org/download.html#build-windows) · [Gyan builds](https://www.gyan.dev/ffmpeg/builds/)

   ```powershell
   winget install --id Gyan.FFmpeg --exact
   ```

3. Verify that both `ddagrab` and `h264_nvenc` appear. The third command encodes twelve generated frames. A successful run returns exit code 0.

   ```powershell
   ffmpeg -hide_banner -filters | Select-String 'ddagrab'
   ffmpeg -hide_banner -encoders | Select-String 'h264_nvenc'
   ffmpeg -hide_banner -loglevel error -f lavfi -i color=size=1280x720:rate=60 -frames:v 12 -c:v h264_nvenc -f null -
   $LASTEXITCODE
   ```

## Set up the virtual display

1. On the Windows x64 console, download **VDD.Control.25.7.23.zip** from VirtualDrivers. The published SHA-256 for that file is `a701f2272e9fcf382849b24f913c6dd07597b3b1116525f2e90182f019609154`. Run `Get-FileHash .\VDD.Control.25.7.23.zip -Algorithm SHA256` in the download directory to compare it. [Official 25.7.23 release](https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/tag/25.7.23)
2. Extract the full ZIP, keeping its directories. Open **VDD Control.exe**, install **Virtual Display Driver** and approve the Windows administrator prompt. Use one virtual monitor and the driver's default EDID. In **Device Manager → Display adapters**, check for **Virtual Display Driver**. Pulse recognizes the monitor identifier `MTT1337`.
3. From the `pulse-windows` directory, check the configured modes. The script locates `vdd_settings.xml` through the driver's `VDDPATH` setting and falls back to `C:\VirtualDisplayDriver`. For another XML location, pass `-FilePath` and its path. Exit code 0 means the requested modes are present. If a mode is listed as missing, complete the next step. [VirtualDrivers configuration format](https://github.com/VirtualDrivers/Virtual-Display-Driver/wiki/How-to-configure-the-driver)

   ```powershell
   .\monitor\Configure-Modes.ps1 -Check
   ```

4. If modes are missing, run the following commands with write access to the configuration directory. The script keeps existing modes and saves a backup beside the XML. Disconnect Echo and use the driver's reload action in **VDD Control**. If Windows requests a restart, complete it before connecting.

   ```powershell
   .\monitor\Configure-Modes.ps1
   .\monitor\Configure-Modes.ps1 -Check
   ```

5. Start Pulse in the Windows console session. In Echo, select **Retina below the camera** (2560 × 1600), **Full panel** (2560 × 1664) or **External 4K monitor** (3840 × 2160). Each fixed profile requests 60 Hz. The physical PC screen can go dark during a connection. Pulse restores the previous layout when you disconnect. **Control + Option + I** shows the decoded resolution and the frame rate presented on the Mac.

If Pulse cannot find the monitor, check the device ID below. An empty result calls for checking that the adapter is enabled and uses the default EDID. With an active RDP session, Windows takes the desktop size and refresh rate from its RDP client. Test the fixed Retina profile in the console session.

```powershell
Get-PnpDevice -Class Monitor -PresentOnly | Where-Object InstanceId -like 'DISPLAY\MTT1337\*'
```

## Match a Mac screen or window

**Match my Mac** asks Windows for the usable width and height in Mac points, rounded down to even dimensions for H.264. In full screen, Echo leaves the camera strip clear. For example, a 1710 × 1112-point screen with a 37.5-point camera strip requests a 1710 × 1074 Windows desktop. **Open in a window** uses the content area below the title bar.

The Windows virtual display must offer the requested size at 60 Hz. Alongside the fixed profiles, the configuration script adds 1280 × 800, 1440 × 900 and 1710 × 1074. If a different size is missing, Echo reports the size in use. Substitute the even dimensions Echo requests in the commands below. Run them from `pulse-windows`, then disconnect Echo and reload the virtual display in **VDD Control** before reconnecting.

```powershell
.\monitor\Configure-Modes.ps1 -Width 1200 -Height 750
.\monitor\Configure-Modes.ps1 -Width 1200 -Height 750 -Check
```

To restore an earlier configuration, disconnect Echo and run `.\monitor\Configure-Modes.ps1 -Restore` followed by the backup path the script printed. Reload the virtual display to apply the restored modes.

## Hear the Windows desktop only in Echo

1. Open `mmsys.cpl` on Windows and look under **Playback**. Pulse chooses the first available driver in the order shown below. If neither is installed, download **VB-CABLE for Windows** from VB-Audio, extract the ZIP, run the x64 setup as administrator and restart as directed. [VB-Audio downloads and setup](https://vb-audio.com/Cable/)

   | Available playback device for desktop sound | Separate driver for the Mac microphone |
   | --- | --- |
   | **Steam Streaming Speakers**, if already installed | **Hi-Fi CABLE** or **VB-CABLE** |
   | **CABLE Input**, supplied by standard **VB-CABLE** | **Hi-Fi CABLE** |

2. Leave your preferred PC speakers or headphones selected before connecting. In **Settings → System → Sound → Volume mixer → Apps**, set your browser's output to **Default**. If the browser or site has its own speaker selector, choose the system default there too. On the recording end of a cable used for desktop sound, keep **Listen to this device** off. Disconnect any mixer patch that forwards that cable to the PC speakers.
3. Connect Echo. Pulse saves the playback devices for the Windows **Console**, **Multimedia** and **Communications** roles, sets all three to the selected virtual output and captures that output through WASAPI loopback. If a supported browser is pinned to another device or keeps playing there, Pulse reports the routing issue. Select **Default** and reconnect.
4. Disconnect Echo. Pulse restores each role to its previous device if that role still points to the virtual output it selected. A separate helper also restores the route if setup fails or the host process exits unexpectedly. If Windows or a driver refuses restoration, Pulse reports the error when the host is still running.

**Voicemeeter.** If Voicemeeter is running, Pulse uses the signed VB-Audio Remote DLL supplied with the installed mixer. It temporarily mutes the hardware A buses assigned to recognized physical outputs. Mic strips and virtual B buses keep routing to Windows applications. On disconnect or failure, Pulse restores the hardware buses it muted, provided they still have the same device and mute state. If Pulse cannot identify a hardware output or reach the mixer, the reported error identifies the setting or installation to check. [VB-Audio Voicemeeter Remote API](https://github.com/vburel2018/Voicemeeter-SDK)

## Route the Mac microphone into Windows

1. Choose a microphone cable from the table above. Download **Hi-Fi CABLE & ASIO Bridge** or **VB-CABLE for Windows** from the vendor, extract the package, run its x64 installer as administrator and restart as instructed. [VB-Audio downloads and setup](https://vb-audio.com/Cable/)
2. In `mmsys.cpl`, locate **Hi-Fi Cable Input** under **Playback** and **Hi-Fi Cable Output** under **Recording**. Standard VB-CABLE has **CABLE Input** and **CABLE Output**. Set the playback and recording ends to **48,000 Hz** in **Properties → Advanced**. Hi-Fi Cable requires matching rates in pass-through mode. [VB-Audio reference manual](https://vb-audio.com/Cable/VBCABLE_ReferenceManual.pdf)
3. In Echo, enable **Send my microphone to Windows** and grant macOS microphone access. Pulse receives 48 kHz mono PCM and writes it to the playback end of the microphone cable. It prefers Hi-Fi Cable and skips any cable reserved for desktop sound. In the Windows recording app select the corresponding **Hi-Fi Cable Output** or **CABLE Output**.
4. Speak and watch the recording input meter in Windows. If the meter responds and the recording app is silent, check its microphone selector and Windows **Privacy & security → Microphone** settings.

## Test desktop sound and restoration

Play an unmuted YouTube video on Windows and listen through the usual PC speakers. Connect Echo, keep the video playing and verify that it is audible on the Mac while the PC speakers are silent. With headphones on the Mac, record a short phrase in a Windows app using the microphone cable. Pause YouTube and play the recording in Echo to check that it contains your voice. Resume YouTube, disconnect Echo and confirm that the PC speakers play it again. If you use a separate communications output or Voicemeeter, check those device and mute settings against their starting values.

For a read-only snapshot after building, run `.\.build\native\PulseAudio.exe probe` from `pulse-windows`. It reports the three Windows role assignments, render endpoints, output levels, audio sessions and recognized mixer hardware buses. Take snapshots before connecting, during playback and after disconnecting to compare routing.

For optional host-side packet measurements, quit Pulse and start the installed app with `--audio-meter NEW_FILE`. The destination must be a new file. Run this in PowerShell.

```powershell
$meter = Join-Path $env:TEMP ("Pulse-audio-" + [guid]::NewGuid().ToString("N") + ".json")
$pulse = Join-Path $env:LOCALAPPDATA 'Programs\Pulse-Native\Pulse.exe'
Start-Process -FilePath $pulse -ArgumentList ('--audio-meter "{0}"' -f $meter)
```

Connect Echo, play YouTube, then read the latest completed interval in the same PowerShell window.

```powershell
Get-Content -Raw -LiteralPath $meter | ConvertFrom-Json
```

Pulse rewrites the file about once a second with the endpoint name, interval duration, packet count, PCM byte count and largest absolute 16-bit sample sent in that interval. During continuous playback expect about 50 packets per second, each carrying 960 stereo frames. The diagnostic also reports padded or dropped frames, the spacing between writes, the time spent waiting for the shared transport lock, and the time spent draining the socket. Look for positive `packets`, `pcm_bytes` and `peak_s16` while the video is audible. The file contains aggregate values only. Listen on the Mac to verify playback. Deleting the meter file stops collection.

## Distribution

Pulse's MIT license covers its own source, including the audio helper. Install FFmpeg, graphics and virtual display drivers, Steam audio devices and VB-Audio products from their respective vendors. The Pulse repository distributes its display configuration script and native helper source. Vendor drivers, installers and the Voicemeeter Remote DLL remain subject to their own licenses. FFmpeg's license depends on its build configuration. VB-Audio publishes separate terms for redistributing drivers. [FFmpeg licensing](https://ffmpeg.org/legal.html) · [VB-Audio licensing](https://vb-audio.com/Services/licensing.htm) · [Virtual Display Driver](https://github.com/VirtualDrivers/Virtual-Display-Driver) · [Valve Steam Remote Play](https://store.steampowered.com/remoteplay)
