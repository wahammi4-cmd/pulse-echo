@echo off
setlocal
if "%~1"=="" (
    echo Uso: %~nx0 DIRECTORIO_DE_COMPILACION 1>&2
    exit /b 2
)
set "OUT=%~f1"
if not exist "%OUT%\" mkdir "%OUT%" || exit /b 1
if /i "%VSCMD_ARG_TGT_ARCH%"=="x64" goto compile
set "VSW=%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe"
if not exist "%VSW%" goto missing
set "VSROOT="
for /f "usebackq delims=" %%I in (`"%VSW%" -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath`) do set "VSROOT=%%I"
if not defined VSROOT goto missing
call "%VSROOT%\Common7\Tools\VsDevCmd.bat" -no_logo -arch=x64 -host_arch=x64
if errorlevel 1 exit /b 1
:compile
cl.exe /nologo /EHsc /std:c++17 /O2 /MT /W4 /utf-8 /DUNICODE /D_UNICODE "%~dp0PulseDisplay.cpp" /Fo"%OUT%\PulseDisplay.obj" /Fe"%OUT%\PulseDisplay.exe" /link /INCREMENTAL:NO dxgi.lib user32.lib wtsapi32.lib
exit /b %ERRORLEVEL%
:missing
echo Instala Visual Studio Build Tools con MSVC C++ x64 y el Windows SDK. 1>&2
exit /b 1
