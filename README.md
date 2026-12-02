# Pulse y Echo

Muestra y controla el escritorio de Windows desde un Mac en la misma red local. Pulse captura el escritorio con DXGI y codifica H.264 con NVIDIA NVENC. Echo decodifica el vídeo con VideoToolbox y lo presenta con Metal. Ambos incluyen sonido, teclado, ratón y portapapeles. Echo también puede enviar el micrófono del Mac.

**En el PC.** Necesitas Windows x64, una GPU NVIDIA compatible con NVENC y FFmpeg con `ddagrab` y `h264_nvenc`. Para compilar, instala CPython 3.13 x64 y las herramientas de C++ de Microsoft. Abre PowerShell en la carpeta descargada y ejecuta los comandos siguientes. La guía de Windows explica cómo permitir Pulse en la red privada, instalar el monitor virtual para Retina y preparar el micrófono. [Instalación de Pulse](pulse-windows/README.md) · [Vídeo, monitor y audio](pulse-windows/monitor/GUIA.md)

```powershell
cd pulse-windows
.\Compilar.ps1
.\Instalar.ps1
```

**En el Mac.** Necesitas macOS 14 o posterior y las herramientas de línea de comandos de Apple. La configuración de referencia es un MacBook Air M3. Abre Terminal en la carpeta descargada y ejecuta el instalador. Si falta el compilador, ejecuta `xcode-select --install`, completa el diálogo de Apple y vuelve a lanzar el instalador. [Instalación y controles de Echo](echo-macos/README.md)

```sh
/bin/bash ./echo-macos/Instalar-Echo.command
```

**Primer emparejamiento.** Abre Pulse en Windows, pulsa **Exportar host.json** y pasa ese archivo al Mac por un medio de confianza. En Echo pulsa **Importar perfil de Pulse…** y selecciona el archivo. En Windows pulsa **Emparejar Mac**, escribe el PIN de ocho cifras en Echo y elige **Conectar al escritorio**. Cada PC genera su propia identidad. Echo comprueba la huella de su certificado TLS y guarda el emparejamiento en el llavero del Mac.

**Pantalla Retina.** En el Air de 13 pulgadas, elige **Retina bajo la cámara · 2560 × 1600 · 60 FPS**. Para usar el monitor físico de Windows, selecciona **Escritorio actual del PC**. La frecuencia del perfil es un objetivo. Con **Control + Opción + I** puedes comprobar la resolución de los fotogramas decodificados y las tasas de recepción, decodificación y presentación de tu sesión.

**Licencia.** El código del proyecto se distribuye bajo MIT. Los controladores y las dependencias se obtienen de sus respectivos proveedores. [Licencia MIT](LICENSE)
