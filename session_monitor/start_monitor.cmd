@echo off
title Stonehearth session monitor
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0session_monitor.ps1" %*
pause
