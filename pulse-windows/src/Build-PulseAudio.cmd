@echo off
setlocal
if "%~1"=="" (
    echo Usage: %~nx0 BUILD_DIRECTORY 1>&2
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
cl.exe /nologo /EHsc /std:c++17 /O2 /MT /W4 /utf-8 /DUNICODE /D_UNICODE "%~dp0PulseAudio.cpp" /Fo"%OUT%\PulseAudio.obj" /Fe"%OUT%\PulseAudio.exe" /link /INCREMENTAL:NO ole32.lib uuid.lib runtimeobject.lib wintrust.lib crypt32.lib shell32.lib
exit /b %ERRORLEVEL%
:missing
echo Install Visual Studio Build Tools with MSVC C++ x64 and the Windows SDK. 1>&2
exit /b 1
