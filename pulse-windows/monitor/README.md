# Windows video, virtual display and microphone

Pulse uses a local FFmpeg installation. **Current PC desktop** captures the current primary display. Install the virtual display to use **Match my Mac** or the fixed Retina and 4K modes. Install a virtual audio cable to send the Mac microphone to Windows apps.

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

## Route the Mac microphone into Windows

1. Download **VB-CABLE for Windows**, extract the full ZIP, run the x64 installer as administrator, click **Install Driver** and restart as the vendor instructs. Pulse also supports **Hi-Fi CABLE & ASIO Bridge**. One cable driver is sufficient. [VB-Audio downloads and setup](https://vb-audio.com/Cable/)
2. Open `mmsys.cpl`. Find **CABLE Input** under **Playback** and **CABLE Output** under **Recording**. For Hi-Fi Cable, the endpoints are **Hi-Fi Cable Input** and **Hi-Fi Cable Output**. Set both to **48,000 Hz** in **Properties → Advanced**. Hi-Fi Cable requires the same sample rate at both ends in normal pass-through mode. Keep speakers or headphones as the default playback device so Pulse can capture desktop audio with WASAPI. [VB-Audio reference manual](https://vb-audio.com/Cable/VBCABLE_ReferenceManual.pdf)
3. In Echo, enable **Send my microphone to Windows** and grant microphone access on macOS. Pulse receives 48 kHz mono PCM and writes it to the playback end of the cable. In the Windows app, choose **CABLE Output** or **Hi-Fi Cable Output** as the microphone. Pulse tries Hi-Fi Cable first if both are installed.
4. Speak and watch the recording input meter in Windows. If the meter responds and the recording app is silent, check its microphone selector and the Windows **Privacy & security → Microphone** settings.

## Distribution

This repository contains the Pulse source and the display-mode configuration script. Obtain drivers, FFmpeg and NVIDIA tools from their respective vendors. Check the licenses of the specific binaries you plan to redistribute. FFmpeg's license depends on its build configuration. VB-Audio publishes separate terms for bundling its drivers. [FFmpeg licensing](https://ffmpeg.org/legal.html) · [VB-Audio licensing](https://vb-audio.com/Services/licensing.htm) · [Virtual Display Driver](https://github.com/VirtualDrivers/Virtual-Display-Driver)
