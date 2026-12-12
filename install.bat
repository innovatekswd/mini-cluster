@echo off
rem MiniCluster installer for Windows - Command Prompt / double-click entry point.
rem
rem Downloads the latest install.ps1 and runs it with the execution policy
rem bypassed for this run only, asking for Administrator rights if needed.
rem Arguments are passed through:
rem   install.bat                       install or upgrade to the latest release
rem   install.bat -Version 1.24.1       a specific release
rem   install.bat -Port 9000            custom port
rem   install.bat -Uninstall            remove (data is kept)
rem
rem Set MINICLUSTER_NO_PAUSE=1 to skip the closing "press any key" (scripts, CI).
setlocal

net session >nul 2>&1
if errorlevel 1 (
    echo Requesting Administrator rights...
    if "%~1"=="" (
        powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    ) else (
        powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -ArgumentList '%*' -Verb RunAs"
    )
    exit /b
)

rem Use install.ps1 beside this file when present (a cloned or downloaded copy
rem of this repository); otherwise fetch the current one.
set "SCRIPT=%~dp0install.ps1"
if not exist "%SCRIPT%" (
    set "SCRIPT=%TEMP%\minicluster-install.ps1"
    echo Downloading installer...
    powershell -NoProfile -ExecutionPolicy Bypass -Command "[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12; $ProgressPreference='SilentlyContinue'; Invoke-WebRequest -UseBasicParsing -Uri 'https://raw.githubusercontent.com/innovatekswd/mini-cluster/main/install.ps1' -OutFile $env:TEMP\minicluster-install.ps1"
    if errorlevel 1 (
        echo Could not download the installer.
        set RC=1
        goto :done
    )
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" %*
set RC=%ERRORLEVEL%
if not "%RC%"=="0" echo. & echo Installer failed with exit code %RC%.

:done
if not defined MINICLUSTER_NO_PAUSE pause
exit /b %RC%
