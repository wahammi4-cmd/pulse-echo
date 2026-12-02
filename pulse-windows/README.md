# Pulse para Windows

Pulse comparte la sesión de escritorio de Windows con Echo en macOS a través de la red local. Captura la pantalla con DXGI, codifica H.264 con NVIDIA NVENC y envía el audio del escritorio con WASAPI. Echo puede enviar teclado, ratón, texto del portapapeles y audio de su micrófono. El anfitrión funciona como aplicación del usuario con la sesión iniciada.

## Compilar e instalar

1. En un PC Windows x64, instala **CPython 3.13 de 64 bits** con Tcl/Tk y **Build Tools para Visual Studio** con la carga **Desarrollo para el escritorio con C++**, MSVC x64 y Windows SDK. La compilación usa un entorno virtual bajo `.build` y descarga las dependencias de `requirements.txt`. [Python para Windows](https://www.python.org/downloads/windows/) · [Herramientas de C++ de Microsoft](https://learn.microsoft.com/en-us/cpp/build/vscpp-step-0-installation?view=msvc-170)
2. Abre PowerShell en la carpeta `pulse-windows` del repositorio. Ejecuta los dos comandos con tu cuenta habitual. Si tienes varios Python, usa `.\Compilar.ps1 -Python` seguido de la ruta del `python.exe` de 3.13 x64.

   ```powershell
   .\Compilar.ps1
   .\Instalar.ps1
   ```

   El primer comando compila `src/PulseDisplay.cpp` y crea `dist/Pulse.exe`. El segundo instala el ejecutable en `%LOCALAPPDATA%\Programs\Pulse-Native` y crea el acceso **Inicio → Pulse y Echo → Pulse**. Para actualizar, termina tu transmisión, cierra Pulse y repite ambos comandos. La identidad y los emparejamientos se conservan.
3. Instala el controlador NVIDIA y FFmpeg con `ddagrab` y `h264_nvenc` en el PC que va a transmitir. La pantalla virtual habilita los perfiles Retina y 4K. El cable de audio virtual permite usar el micrófono del Mac en aplicaciones Windows. La guía incluye descargas oficiales, comprobaciones y pasos independientes para cada función. [Preparar vídeo, monitor y micrófono](monitor/GUIA.md)
4. Conecta los dos equipos a la misma LAN de confianza. Pulse escucha en una IPv4 de un perfil **Privado** o **Dominio**. Para permitir conexiones desde esa subred, ejecuta `.\Permitir-en-LAN.ps1` en PowerShell como administrador desde esta carpeta. Si elevas con una cuenta distinta o instalaste en otra carpeta, pasa `-Programa` con la ruta completa del `Pulse.exe` instalado. La regla se limita a ese ejecutable, TCP **48770** y la subred local.

## Emparejar un Mac por primera vez

1. Abre **Pulse** en Windows. En el primer arranque genera una clave privada y un certificado TLS propios y empieza con una lista de equipos vacía. Los guarda para ese usuario y PC en `%LOCALAPPDATA%\Pulse\Identity`. Cada usuario debe ejecutar la aplicación en su propio equipo para generar esa identidad.
2. Pulsa **Exportar host.json** y pasa ese archivo directamente al Mac por un medio de confianza. El descriptor público contiene los campos `host`, `port` y `cert_sha256`. La huella identifica el certificado del PC al que quieres conceder el control.
3. En el cliente Echo del repositorio, carga ese descriptor siguiendo sus instrucciones. Pulsa **Emparejar Mac** en Pulse e introduce en Echo el PIN de ocho cifras. Caduca a los tres minutos y se consume al emparejar. Echo verifica la huella del certificado antes de enviar el PIN. Windows guarda un resumen criptográfico del token de acceso.
4. Elige **Escritorio** para la pantalla principal actual, o **Retina bajo la cámara** para solicitar 2560 × 1600 a 60 Hz en la consola con el monitor virtual. Al salir de Echo, Pulse restaura la disposición anterior. **Olvidar equipos** en Pulse revoca los emparejamientos de este usuario.

Si tienes varias interfaces de red, puedes iniciar el ejecutable con `--bind-ip` seguido de la IPv4 de la interfaz local deseada. También puedes exportar el descriptor con `--export-host` y una ruta de destino. El descriptor se puede volver a exportar si cambia la dirección del PC. Publica sólo las fuentes del componente. Conserva `host.json`, certificados, credenciales, registros y configuraciones de hardware en los equipos a los que pertenecen.

## Verificar la instalación

- Selecciona **Control + Opción + I** en Echo y mueve una ventana. Comprueba por separado el tamaño recibido, los FPS decodificados y las presentaciones en **Pantalla**.
- Para compartir texto entre sistemas, activa la opción de portapapeles en Echo. Copia una frase en el Bloc de notas con **⌘C**, pégala en el Mac y prueba el recorrido inverso con **⌘V** en Windows.
- Para comprobar el micrófono, activa su envío en Echo, selecciona **CABLE Output** o **Hi-Fi Cable Output** en la aplicación Windows y graba unos segundos.
- Para probar la identidad y el emparejamiento del código fuente, ejecuta la orden siguiente desde `pulse-windows` después de compilar. La prueba usa dos carpetas temporales y deja intacta la instalación del usuario.

  ```powershell
  .\.build\venv\Scripts\python.exe -B -m unittest discover -s tests -v
  ```

El código de Pulse se distribuye bajo la [licencia MIT del repositorio](../LICENSE). Los controladores y las dependencias mantienen sus propias licencias.
