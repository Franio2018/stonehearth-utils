@echo off
title Stonehearth: prepare test session
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0prepare_test.ps1" %*
pause
