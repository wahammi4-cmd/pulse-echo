# Pulse and Echo

**Pulse** is a remote desktop host for Windows. **Echo** is its native macOS client. Together they let you control a signed-in Windows PC from a Mac on the same local network. Pulse captures the desktop and encodes H.264 video with NVIDIA NVENC. Echo displays it using VideoToolbox and Metal. The apps connect directly over TLS and run independently of Sunshine and Moonlight.

## Quick start

Get a copy of this repository on both computers and connect them to the same trusted LAN.

**On Windows**, you need an x64 PC, an NVIDIA GPU and driver with H.264 NVENC support, and FFmpeg with `ddagrab` and `h264_nvenc`. Install x64 CPython 3.13 with Tcl/Tk and Visual Studio Build Tools with MSVC x64 and the Windows SDK. From the repository root, run the following in PowerShell. [Windows setup and firewall](pulse-windows/README.md) · [Check GPU and FFmpeg support](pulse-windows/monitor/README.md#enable-hardware-video-encoding)

```powershell
cd pulse-windows
.\Build.ps1
.\Install.ps1
```

To let the Mac reach Pulse on a Windows **Private** or **Domain** network, run `.\Allow-LAN.ps1` from the same directory in an elevated PowerShell window.

**On the Mac**, you need macOS 14 or later, Metal and hardware H.264 decoding. Install Apple's Command Line Tools with `xcode-select --install` if needed. From the repository root, build and launch Echo. [Mac setup and controls](echo-macos/README.md)

```sh
/bin/bash ./echo-macos/Install-Echo.command
```

**Pair the computers.** Open Pulse from **Start → Pulse and Echo → Pulse**. Click **Export host.json** and transfer the profile directly to the Mac through a trusted channel. In Echo, click **Import Pulse profile…**. Click **Pair Mac** in Pulse and enter the eight-digit PIN in Echo. Choose **Current PC desktop** and click **Connect to desktop** to open the existing Windows display. Echo checks the certificate against the imported profile and saves the pairing in the Mac keychain.

## Retina, window size and frame rate

**Retina below the camera** requests a 2560 × 1600 Windows desktop at 60 Hz. **Match my Mac** uses one Windows pixel per usable Mac point. In full screen it leaves the camera strip clear. With **Open in a window**, it matches the area inside the window. Both profiles require the Windows virtual display driver. For an exact match, the driver must offer the requested mode at 60 Hz. Echo shows the actual resolution when a different mode is selected. [Configure virtual display modes](pulse-windows/monitor/README.md#match-a-mac-screen-or-window)

The stream targets 60 FPS. Press **Control + Option + I** to see how many frames Echo actually receives (**↓**), decodes (**Dec.**) and presents on the Mac display (**Display**) each second. To measure your setup, keep the full-screen desktop in motion for a minute and read the three rates in `~/Library/Logs/Echo/latest-session.csv`. [Display checks](echo-macos/README.md#clipboard-microphone-and-display-checks)

A one-minute full-screen test at 2560 × 1600 on an Apple M3 MacBook Air and an NVIDIA GeForce RTX 3070 received **59.98 FPS**, decoded **60.00 FPS** and presented **53.27 FPS**. These figures are from a moving Windows desktop on a LAN.

## Clipboard and audio

- Enable text sharing to use **⌘C** and **⌘V** between apps on both computers. Enable **Share copied files and folders** to paste files or whole folders between Finder and File Explorer in either direction. The receiving app checks each file's SHA-256 before putting the selection on its clipboard. [Clipboard controls](echo-macos/README.md#clipboard-microphone-and-display-checks)
- Listen to Windows desktop audio on the Mac. To use the Mac microphone in a Windows app, install a supported virtual audio cable on Windows and enable **Send my microphone to Windows** in Echo. [Microphone setup](pulse-windows/monitor/README.md#route-the-mac-microphone-into-windows)

Mac-to-Windows controller forwarding is planned, starting with the PlayStation 5 DualSense over USB or Bluetooth. [Changelog and roadmap](CHANGELOG.md)

The project code is licensed under MIT. Drivers and third-party dependencies retain their own licenses. [MIT license](LICENSE)
