# Vídeo, pantalla virtual y micrófono en Windows

La captura de vídeo requiere una GPU NVIDIA con codificación H.264 mediante NVENC y una copia local de FFmpeg. Para transmitir la pantalla principal puedes usar el perfil **Escritorio**. Instala el monitor virtual si quieres que Echo elija la resolución y el refresco en la consola de Windows. Instala el cable de audio si quieres usar el micrófono del Mac como entrada de una aplicación Windows.

## 1. Preparar la codificación de vídeo

1. Busca tu GPU en la columna **H.264 (AVC) YUV 4:2:0** e instala el controlador NVIDIA correspondiente al equipo. [Matriz de compatibilidad de NVIDIA](https://developer.nvidia.com/video-encode-decode-support-matrix) · [Controladores de NVIDIA](https://www.nvidia.com/drivers/)
2. En PowerShell, instala la distribución de FFmpeg para Windows y abre un terminal nuevo para actualizar el `PATH`. También puedes descargar la compilación x64 de Gyan, extraerla y añadir su carpeta `bin` al `PATH` del usuario que ejecuta Pulse. [Descargas de FFmpeg para Windows](https://ffmpeg.org/download.html#build-windows) · [Compilaciones de Gyan](https://www.gyan.dev/ffmpeg/builds/)

   ```powershell
   winget install --id Gyan.FFmpeg --exact
   ```

3. Comprueba que aparecen el filtro `ddagrab` y el codificador `h264_nvenc`. La última orden prueba NVENC con doce imágenes generadas por FFmpeg sin capturar el escritorio. Debe terminar con código 0.

   ```powershell
   ffmpeg -hide_banner -filters | Select-String 'ddagrab'
   ffmpeg -hide_banner -encoders | Select-String 'h264_nvenc'
   ffmpeg -hide_banner -loglevel error -f lavfi -i color=size=1280x720:rate=60 -frames:v 12 -c:v h264_nvenc -f null -
   $LASTEXITCODE
   ```

## 2. Instalar el monitor para los perfiles Retina y 4K

1. En la consola local de Windows x64 descarga **VDD.Control.25.7.23.zip** de VirtualDrivers. El SHA-256 que publica el proveedor para este archivo es `a701f2272e9fcf382849b24f913c6dd07597b3b1116525f2e90182f019609154`. Puedes comprobarlo en PowerShell con `Get-FileHash .\VDD.Control.25.7.23.zip -Algorithm SHA256` desde la carpeta de descarga. [Publicación oficial 25.7.23](https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/tag/25.7.23)
2. Extrae todo el ZIP conservando sus subcarpetas. Abre **VDD Control.exe**, elige instalar **Virtual Display Driver** y acepta el aviso de administrador de Windows. Deja un monitor virtual y el EDID predeterminado del controlador. En **Administrador de dispositivos → Adaptadores de pantalla** debe aparecer **Virtual Display Driver**. Pulse reconoce el monitor por el identificador `MTT1337`.
3. Desde la carpeta `pulse-windows`, comprueba los modos del XML. El script localiza `vdd_settings.xml` mediante el valor `VDDPATH` del controlador y utiliza `C:\VirtualDisplayDriver` como ruta predeterminada. Con `-Archivo` puedes indicarle la ruta de otra instalación. El código 0 indica que los tres modos ya están configurados. El código 1 junto a una línea «pendiente» indica que falta algún modo. [Estructura del XML de VirtualDrivers](https://github.com/VirtualDrivers/Virtual-Display-Driver/wiki/How-to-configure-the-driver)

   ```powershell
   powershell.exe -NoProfile -File .\monitor\Preparar-Modos.ps1 -Comprobar
   ```

4. Si faltan modos, ejecuta el script con una cuenta que pueda escribir en la carpeta de configuración. Conserva los modos y ajustes existentes y guarda una copia del XML junto al original. Con Echo desconectado, usa la acción de recarga del controlador en **VDD Control**. Si Windows solicita reiniciar, hazlo antes de probar la conexión.

   ```powershell
   powershell.exe -NoProfile -File .\monitor\Preparar-Modos.ps1
   powershell.exe -NoProfile -File .\monitor\Preparar-Modos.ps1 -Comprobar
   ```

5. Inicia Pulse en la sesión de consola y conecta Echo con **Retina bajo la cámara** (2560 × 1600), **Panel completo** (2560 × 1664) o **4K** (3840 × 2160). Los tres perfiles solicitan 60 Hz. Durante la conexión el monitor físico puede oscurecerse. Al salir, Pulse restaura la disposición previa. **Control + Opción + I** en Echo permite comprobar la resolución recibida y los FPS presentados por el Mac.

Si Pulse no reconoce el monitor, comprueba su identificador con la siguiente orden. Si la lista está vacía, revisa que el adaptador esté habilitado y use el EDID predeterminado. En una sesión RDP, Windows determina el tamaño y el refresco desde su cliente. La prueba de Retina se hace en la consola interactiva.

```powershell
Get-PnpDevice -Class Monitor -PresentOnly | Where-Object InstanceId -like 'DISPLAY\MTT1337\*'
```

## 3. Recibir el micrófono del Mac

1. Descarga **VB-CABLE para Windows** desde VB-Audio. Extrae el ZIP completo, ejecuta como administrador el instalador correspondiente a Windows x64, pulsa **Install Driver** y reinicia Windows según indica el proveedor. Pulse también reconoce **Hi-Fi CABLE & ASIO Bridge**. Basta con instalar uno de los dos. [Descarga e instalación de VB-Audio](https://vb-audio.com/Cable/)
2. Escribe `mmsys.cpl` en Inicio. En **Reproducción** busca **CABLE Input** y en **Grabar**, **CABLE Output**. Si usas Hi-Fi Cable, los nombres son **Hi-Fi Cable Input** y **Hi-Fi Cable Output**. En **Propiedades → Opciones avanzadas**, selecciona un formato a **48 000 Hz** para ambos extremos. Hi-Fi Cable requiere la misma frecuencia en los dos y funciona en el modo normal de paso directo. Mantén tus altavoces o auriculares como salida predeterminada para que Pulse también capture el sonido del escritorio mediante WASAPI. [Manual de VB-CABLE y Hi-Fi Cable](https://vb-audio.com/Cable/VBCABLE_ReferenceManual.pdf)
3. En Echo activa **Enviar mi micrófono a Windows** y concede a Echo acceso al micrófono en macOS. Pulse recibe PCM mono a 48 kHz y lo envía al lado de reproducción del cable. En la aplicación de Windows que grabará tu voz, elige **CABLE Output** o **Hi-Fi Cable Output** como micrófono. Si tienes ambos instalados, Pulse intenta primero Hi-Fi Cable.
4. Habla y comprueba el medidor de la entrada en Windows. Si el medidor responde pero la aplicación sigue en silencio, comprueba su selector de micrófono y el permiso **Privacidad y seguridad → Micrófono** de Windows.

## Distribución

El repositorio entrega las fuentes de Pulse y este editor de modos. Cada usuario obtiene los controladores, FFmpeg y las herramientas de NVIDIA directamente de sus proveedores. Para distribuir posteriormente un binario, revisa las condiciones de esa compilación concreta. FFmpeg aplica LGPL o GPL según cómo se haya compilado, y VB-Audio publica condiciones específicas para distribuir VB-CABLE junto con otros productos. [Licencias de FFmpeg](https://ffmpeg.org/legal.html) · [Condiciones de VB-Audio](https://vb-audio.com/Services/licensing.htm) · [Proyecto Virtual Display Driver](https://github.com/VirtualDrivers/Virtual-Display-Driver)
