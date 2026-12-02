# Pulse and Echo

Stream a Windows desktop to a Mac on the same local network. Pulse captures the Windows desktop and encodes H.264 with NVIDIA NVENC. Echo decodes it with VideoToolbox and displays it full screen with Metal. You can control Windows with the Mac keyboard and trackpad, share text in both directions, listen to Windows audio and use the Mac microphone in a Windows app.

## Install

**Windows.** Use a 64-bit Windows PC with a supported NVIDIA GPU, the NVIDIA driver and FFmpeg with `ddagrab` and `h264_nvenc`. To build Pulse, install 64-bit CPython 3.13 and the Microsoft C++ Build Tools. Run these commands from the repository root in PowerShell. [Windows setup](pulse-windows/README.md) · [GPU, virtual display and microphone](pulse-windows/monitor/GUIA.md)

```powershell
cd pulse-windows
.\Compilar.ps1
.\Instalar.ps1
```

**Mac.** Echo requires macOS 14 or later, Metal and hardware H.264 decoding. Install Apple's Command Line Tools with `xcode-select --install` if needed. From the repository root, run the command below to build and launch Echo. [Mac setup and controls](echo-macos/README.md)

```sh
/bin/bash ./echo-macos/Instalar-Echo.command
```

## Pair the two computers

1. In Pulse, click **Exportar host.json** (Export host profile). Transfer the file directly to your Mac. In Echo, click **Importar perfil de Pulse…** (Import Pulse profile) and select it.
2. In Pulse, click **Emparejar Mac** (Pair Mac). Enter the eight-digit PIN in Echo and click **Conectar al escritorio** (Connect to desktop). Echo verifies the PC's TLS certificate against the imported profile and stores the pairing in the Mac keychain.
3. On a 13-inch Retina MacBook Air, select **Retina bajo la cámara** for a 2560 × 1600 stream below the camera. You can keep your preferred macOS display scaling. Select **Escritorio actual del PC** to stream the current Windows desktop. **Control + Option + I** shows the decoded size and separate rates for received, decoded and presented frames. The Retina profile requests 60 FPS.

The project code is available under the MIT license. Drivers and third-party dependencies have their own licenses. [MIT license](LICENSE)
