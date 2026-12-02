# Echo para macOS

Echo muestra la consola de Pulse a pantalla completa. La instalación compila la aplicación para la arquitectura del Mac y la abre desde `~/Applications/Echo.app`. Requiere macOS 14 o posterior, las herramientas de línea de comandos de Apple, Metal y decodificación H.264 por hardware.

Desde esta carpeta, ejecuta el instalador. Si aún faltan las herramientas de Apple, ejecuta `xcode-select --install` y espera a que termine la instalación.

```sh
/bin/bash ./Instalar-Echo.command
```

En Pulse para Windows, pulsa **Exportar host.json** y transfiere ese descriptor al Mac. En Echo elige **Importar perfil de Pulse…**. El descriptor contiene la dirección, el puerto y la huella pública del PC. En Pulse pulsa **Emparejar Mac**. Introduce el PIN de ocho cifras en Echo y pulsa **Conectar al escritorio**. Para cambiar de PC, importa su descriptor. [Guía del anfitrión Windows](../pulse-windows/README.md)

El perfil **Retina bajo la cámara** usa 2560 × 1600. **Panel completo** solicita 2560 × 1664 y **Monitor externo 4K** solicita 3840 × 2160. Los tres perfiles solicitan 60 FPS. Si estabas usando Windows App, verifica primero que ves y controlas el escritorio en Echo. Sal de Echo con **Control + Opción + Esc**, pulsa **Pasar de Windows App a Retina** en Pulse y vuelve a conectar. Windows devuelve la sesión a la consola con los programas abiertos.

Con **Compartir texto copiado durante la sesión** activado, copia texto en el Bloc de notas de Windows con **⌘C**, oculta Echo con **Control + Opción + H** y pégalo en TextEdit con **⌘V**. Copia una frase distinta en TextEdit, vuelve a Echo desde el Dock y pégala en Windows. Durante la sesión el límite es de 500 000 bytes UTF-8 por copia.

Para enviar voz, selecciona el micrófono deseado en **Ajustes del Sistema → Sonido → Entrada** y activa **Enviar mi micrófono a Windows** en Echo. Concede el permiso de micrófono cuando lo solicite macOS. En la aplicación de Windows selecciona **CABLE Output** o **Hi-Fi Cable Output**, según el controlador instalado. **Control + Opción + M** alterna el micrófono durante la sesión. [Configuración del cable de audio](../pulse-windows/monitor/GUIA.md)

**Control + Opción + I** muestra el contador. La flecha indica los FPS recibidos, **Dec.** los decodificados por VideoToolbox y **Pantalla** los fotogramas nuevos que Metal confirma como presentados. Echo guarda las muestras en `~/Library/Logs/Echo/ultima-sesion.csv` y reemplaza el registro en la siguiente conexión. Para medir un minuto, mantén una animación continua y guarda el CSV antes de volver a conectar.

Para compilar en otra carpeta sin abrir la aplicación, pasa la ruta de destino al instalador.

```sh
/bin/bash ./Instalar-Echo.command --solo-compilar "$TMPDIR/Echo.app"
```
