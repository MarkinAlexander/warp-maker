@echo off
rem WARP-MAKER launcher (ASCII only). UI language is Russian inside the ps1.
title WARP-MAKER
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0warp-maker.ps1" %*
if not "%ERRORLEVEL%"=="0" echo.
if not "%ERRORLEVEL%"=="0" echo Finished with code %ERRORLEVEL%
pause
