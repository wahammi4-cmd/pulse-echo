# Windows video, virtual display and microphone

Pulse uses a local FFmpeg installation. The **Escritorio actual del PC** profile captures the current primary desktop. Install the optional virtual display for the fixed Retina and 4K modes and a virtual audio cable to use the Mac microphone in Windows apps.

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
3. From the `pulse-windows` directory, check the configured modes. The script locates `vdd_settings.xml` through the driver's `VDDPATH` setting and falls back to `C:\VirtualDisplayDriver`. To select a different XML file, pass `-Archivo` and its path. Exit code 0 means all three modes are present. Code 1 with a `pendiente` entry means a mode is missing. [VirtualDrivers configuration format](https://github.com/VirtualDrivers/Virtual-Display-Driver/wiki/How-to-configure-the-driver)

   ```powershell
   powershell.exe -NoProfile -File .\monitor\Preparar-Modos.ps1 -Comprobar
   ```

4. If modes are missing, run the following commands with write access to the configuration directory. The script keeps existing modes and saves a backup beside the XML. Disconnect Echo and use the driver's reload action in **VDD Control**. If Windows requests a restart, complete it before connecting.

   ```powershell
   powershell.exe -NoProfile -File .\monitor\Preparar-Modos.ps1
   powershell.exe -NoProfile -File .\monitor\Preparar-Modos.ps1 -Comprobar
   ```

5. Start Pulse in the Windows console session. In Echo, select **Retina bajo la cámara** (2560 × 1600), **Panel completo** (2560 × 1664) or **Monitor externo 4K** (3840 × 2160). Each fixed profile requests 60 Hz. The physical PC screen can go dark during the connection. Pulse restores the previous display layout when you disconnect. **Control + Option + I** shows the decoded resolution and the frame rate presented on the Mac.

If Pulse cannot find the monitor, check the device ID below. An empty result calls for checking that the adapter is enabled and uses the default EDID. With an active RDP session, Windows takes the desktop size and refresh rate from its RDP client. Test the fixed Retina profile in the console session.

```powershell
Get-PnpDevice -Class Monitor -PresentOnly | Where-Object InstanceId -like 'DISPLAY\MTT1337\*'
```

## Route the Mac microphone into Windows

1. Download **VB-CABLE for Windows**, extract the full ZIP, run the x64 installer as administrator, click **Install Driver** and restart as the vendor instructs. Pulse also supports **Hi-Fi CABLE & ASIO Bridge**. One cable driver is sufficient. [VB-Audio downloads and setup](https://vb-audio.com/Cable/)
2. Open `mmsys.cpl`. Find **CABLE Input** under **Playback** and **CABLE Output** under **Recording**. For Hi-Fi Cable, the endpoints are **Hi-Fi Cable Input** and **Hi-Fi Cable Output**. Set both to **48,000 Hz** in **Properties → Advanced**. Hi-Fi Cable requires the same sample rate at both ends in normal pass-through mode. Keep speakers or headphones as the default playback device so Pulse can capture desktop audio with WASAPI. [VB-Audio reference manual](https://vb-audio.com/Cable/VBCABLE_ReferenceManual.pdf)
3. In Echo, enable **Enviar mi micrófono a Windows** and grant microphone access on macOS. Pulse receives 48 kHz mono PCM and writes it to the playback end of the cable. In the Windows app, choose **CABLE Output** or **Hi-Fi Cable Output** as the microphone. Pulse tries Hi-Fi Cable first if both are installed.
4. Speak and watch the recording input meter in Windows. If the meter responds and the recording app is silent, check its microphone selector and the Windows **Privacy & security → Microphone** settings.

## Distribution

This repository contains the Pulse source and the display-mode configuration script. Obtain drivers, FFmpeg and NVIDIA tools from their respective vendors. Check the licenses of the specific binaries you plan to redistribute. FFmpeg's license depends on its build configuration. VB-Audio publishes separate terms for bundling its drivers. [FFmpeg licensing](https://ffmpeg.org/legal.html) · [VB-Audio licensing](https://vb-audio.com/Services/licensing.htm) · [Virtual Display Driver](https://github.com/VirtualDrivers/Virtual-Display-Driver)
