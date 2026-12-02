# Echo for macOS

Echo displays and controls a Pulse desktop full screen. It requires macOS 14 or later, Metal and hardware H.264 decoding. The installer builds for the architecture of the Mac running it and opens `~/Applications/Echo.app`. The button names below match the Spanish interface.

## Install and connect

1. Install Apple's Command Line Tools if needed with `xcode-select --install`. From the `echo-macos` directory, run the installer.

   ```sh
   /bin/bash ./Instalar-Echo.command
   ```

2. In Pulse for Windows, click **Exportar host.json** and transfer the exported profile directly to the Mac. It contains the PC's address, port and public certificate fingerprint. In Echo, click **Importar perfil de Pulse…** and select the file. Import a new profile when switching to a different PC. [Windows setup](../pulse-windows/README.md)
3. In Pulse, click **Emparejar Mac**. Enter the eight-digit PIN in Echo, choose a display profile and click **Conectar al escritorio**. Echo reuses the saved pairing on later connections.

| Profile shown in Echo | Windows capture |
| --- | --- |
| Retina bajo la cámara | 2560 × 1600 at 60 Hz, below the MacBook camera |
| Panel completo | 2560 × 1664 at 60 Hz |
| Monitor externo 4K | 3840 × 2160 at 60 Hz |
| Escritorio actual del PC | Current desktop size and source refresh rate |

The fixed-size profiles need the Windows virtual display. Your macOS display scaling controls the size of the Mac interface. Echo reports the dimensions of the video it actually decodes. If Windows App is open, check that Echo displays the desktop and accepts input before switching. Leave Echo with **Control + Option + Esc**, click **Pasar de Windows App a Retina** in Pulse and reconnect in Echo. Windows keeps the programs in that session open.

## Clipboard, microphone and frame rate

- **Copy text.** Enable **Compartir texto copiado durante la sesión**. In Windows Notepad, copy a phrase with **⌘C**. Hide Echo with **Control + Option + H** and paste into TextEdit with **⌘V**. Copy a different phrase in TextEdit, return to Echo from the Dock and paste in Windows. The limit is 500,000 UTF-8 bytes per copy.
- **Send microphone audio.** Select the input in macOS **System Settings → Sound → Input**. Enable **Enviar mi micrófono a Windows** in Echo and grant microphone access when macOS asks. In the Windows app, select **CABLE Output** or **Hi-Fi Cable Output**. **Control + Option + M** toggles the microphone during a session. [Windows audio configuration](../pulse-windows/monitor/GUIA.md)
- **Check smoothness.** Press **Control + Option + I**. The down arrow counts received frames, **Dec.** counts decoded frames and **Pantalla** counts new frames Metal confirms were presented. For a one-minute test, keep motion on screen for the full minute. Copy `~/Library/Logs/Echo/ultima-sesion.csv` before reconnecting. Each connection starts a new log.

To build into a different directory without launching the app, supply a destination named `Echo.app`.

```sh
/bin/bash ./Instalar-Echo.command --solo-compilar "$TMPDIR/Echo.app"
```

From the same directory, run `/bin/bash tests/test-video-color.sh` to check the Metal color conversion with generated BT.601 and BT.709 samples. The test runs locally without connecting to a PC.
