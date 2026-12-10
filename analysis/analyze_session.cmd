@echo off
title Stonehearth: analyze session
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0analyze_session.ps1" %*
pause
