# Pulse and Echo

Control your Windows PC from a Mac on the same local network. Copy a folder in Finder and paste it into File Explorer, or use your MacBook's microphone in a Windows call.

**Pulse** runs on the signed-in Windows PC and encodes the desktop with NVIDIA NVENC. **Echo** is the native macOS client. It decodes H.264 with VideoToolbox and displays it with Metal. The apps connect directly over TLS and run independently of Sunshine and Moonlight.

## Quick start

The beta builds from source. Download the same version on both computers and connect them to the same trusted LAN. [Download the beta source ZIP](https://github.com/wahammi4-cmd/pulse-echo/archive/refs/tags/v1.0.0-beta.3.zip) · [Read the release notes](https://github.com/wahammi4-cmd/pulse-echo/releases/tag/v1.0.0-beta.3)

**On Windows**, you need an x64 PC, an NVIDIA GPU and driver with H.264 NVENC support, and FFmpeg with `ddagrab` and `h264_nvenc`. Install x64 CPython 3.13 with Tcl/Tk and Visual Studio Build Tools with MSVC x64 and the Windows SDK. From the repository root, run the following in PowerShell. [Windows setup and firewall](pulse-windows/README.md) · [Check GPU and FFmpeg support](pulse-windows/monitor/README.md#enable-hardware-video-encoding)

```powershell
cd pulse-windows
.\Build.ps1
.\Install.ps1
```

Before connecting, check that Windows has **Steam Streaming Speakers** or **VB-CABLE** as a playback device. Pulse needs one of these virtual outputs to send desktop sound to the Mac. Leave your usual PC speakers selected and set your browser's output to **Default**. [Windows audio setup](pulse-windows/monitor/README.md#hear-the-windows-desktop-only-in-echo)

To let the Mac reach Pulse on a Windows **Private** or **Domain** network, run `.\Allow-LAN.ps1` from the same directory in an elevated PowerShell window.

**On the Mac**, you need macOS 14 or later, Metal and hardware H.264 decoding. Install Apple's Command Line Tools with `xcode-select --install` if needed. From the repository root, build and launch Echo. [Mac setup and controls](echo-macos/README.md)

```sh
/bin/bash ./echo-macos/Install-Echo.command
```

**Pair the computers.** Open Pulse from **Start → Pulse and Echo → Pulse**. Click **Export host.json** and transfer the profile directly to the Mac through a trusted channel. In Echo, click **Import Pulse profile…**. Click **Pair Mac** in Pulse and enter the eight-digit PIN in Echo. Choose **Current PC desktop** and click **Connect to desktop** to open the existing Windows display. Echo checks the certificate against the imported profile and saves the pairing in the Mac keychain.

## Retina, window size and frame rate

**Retina below the camera** requests a 2560 × 1600 Windows desktop at 60 Hz. **Match my Mac** uses one Windows pixel per usable Mac point. In full screen it leaves the camera strip clear. With **Open in a window**, it matches the area inside the window. Both profiles require the Windows virtual display driver. For an exact match, the driver must offer the requested mode at 60 Hz. The optional performance overlay shows the resolution Windows is using. [Configure virtual display modes](pulse-windows/monitor/README.md#match-a-mac-screen-or-window)

The stream targets 60 FPS. Press **Control + Option + I** to see how many frames Echo actually receives (**↓**), decodes (**Dec.**) and presents on the Mac display (**Display**) each second. To measure your setup, keep the full-screen desktop in motion for a minute and read the three rates in `~/Library/Logs/Echo/latest-session.csv`. [Display checks](echo-macos/README.md#clipboard-microphone-and-display-checks)

### Measured Retina performance

At 2560 × 1600 on a 13-inch M3 MacBook Air connected over a LAN to a GeForce RTX 3070, Echo received and decoded **60.00 FPS**. Metal confirmed the following presentation rates. The averages and medians are weighted by sample duration.

| Playback interval | Duration | Average presented FPS | Median presented FPS |
| --- | ---: | ---: | ---: |
| Longest interval of continuous presentation | 76 min 19 s | 59.42 | 59.97 |
| First to last presentation, including pauses | 87 min 34 s | 57.46 | 59.96 |

During continuous playback, 1.1% of the time fell below 55 presented FPS. These figures describe normal session playback with unclassified desktop activity. The preceding renderer averaged 53.27 presented FPS in a separate one-minute moving-pattern test.

## Keyboard, clipboard and audio

- Use **Option + Tab** to switch Windows apps inside Echo. Hold Option to keep the switcher open and add Shift to go back. [Mac keyboard shortcuts](echo-macos/README.md#use-mac-editing-shortcuts-in-windows)
- Enable text sharing to use **⌘C** and **⌘V** between apps on both computers. Enable **Share copied files and folders** to paste files or whole folders between Finder and File Explorer in either direction. The receiving app checks each file's SHA-256 before putting the selection on its clipboard. [Clipboard controls](echo-macos/README.md#clipboard-microphone-and-display-checks)
- Windows desktop sound plays through the speakers or headphones selected on the Mac. Pulse restores the PC's previous playback devices when Echo disconnects. [Desktop audio setup and checks](pulse-windows/monitor/README.md#hear-the-windows-desktop-only-in-echo)
- To use the Mac microphone at the same time, reserve a separate virtual cable on Windows and enable **Send my microphone to Windows** in Echo. [Microphone setup](pulse-windows/monitor/README.md#route-the-mac-microphone-into-windows)

Mac-to-Windows controller forwarding is planned, starting with the PlayStation 5 DualSense over USB or Bluetooth. [Changelog and roadmap](CHANGELOG.md)

The project code is licensed under MIT. Drivers and third-party dependencies retain their own licenses. [MIT license](LICENSE)
