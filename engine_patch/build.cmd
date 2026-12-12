@echo off
rem Builds version.dll with zig (https://ziglang.org, tested with 0.17.1).
rem Usage: build.cmd [path\to\zig.exe]
setlocal
set ZIG=%~1
if "%ZIG%"=="" set ZIG=zig
"%ZIG%" cc -target x86_64-windows-gnu -shared -O2 -s -Wall -o "%~dp0version.dll" "%~dp0version_proxy.c" -luser32 -lgdi32
if errorlevel 1 exit /b 1
echo built %~dp0version.dll
