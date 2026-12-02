# Pulse and Echo

Stream and control a Windows desktop from a Mac on the same local network. Pulse encodes the desktop with NVIDIA NVENC. Echo decodes H.264 with VideoToolbox and displays it in a window or full screen with Metal. Use the Mac keyboard and trackpad, copy text in both directions, listen to Windows audio or send the Mac microphone to a Windows app.

## Install

On a 64-bit Windows PC, install a supported NVIDIA driver and FFmpeg with `ddagrab` and `h264_nvenc`. Building Pulse requires 64-bit CPython 3.13 and the Microsoft C++ Build Tools. Run these commands from the repository root in PowerShell. [Windows setup](pulse-windows/README.md) · [GPU, virtual display and microphone](pulse-windows/monitor/README.md)

```powershell
cd pulse-windows
.\Build.ps1
.\Install.ps1
```

On a Mac with macOS 14 or later, Metal and hardware H.264 decoding, install Apple's Command Line Tools with `xcode-select --install` if needed. From the repository root, build and launch Echo. [Mac setup and controls](echo-macos/README.md)

```sh
/bin/bash ./echo-macos/Install-Echo.command
```

## Pair the two computers

1. In Pulse, click **Export host.json** and transfer the file directly to the Mac. In Echo, click **Import Pulse profile…** and select it.
2. In Pulse, click **Pair Mac**. Enter the eight-digit PIN in Echo, choose a display profile and click **Connect to desktop**. Echo verifies the PC's TLS certificate against the imported profile and saves the pairing in the Mac keychain.

## Choose a display size

**Match my Mac** requests a Windows desktop with one pixel per point of usable Mac space. Select **Open in a window** to match the inside of a resizable window. In full screen, Echo reserves the strip around the MacBook camera. Windows needs a matching 60 Hz virtual display mode. If the driver reports a different size, Echo shows the size in use. [Configure virtual display modes](pulse-windows/monitor/README.md#set-up-the-virtual-display)

For a fixed 2560 × 1600 stream below the MacBook camera, select **Retina below the camera**. Select **Current PC desktop** to use the PC's existing primary display. Press **Control + Option + I** to see the decoded dimensions and frame rates for reception, decoding and presentation. The fixed-size profiles request 60 FPS.

For changes in this version and plans for the next one, see the [changelog](CHANGELOG.md).

The project code is available under the MIT license. Drivers and third-party dependencies have their own licenses. [MIT license](LICENSE)
