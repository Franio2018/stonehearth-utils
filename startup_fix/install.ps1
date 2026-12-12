# Builds startup_fix\ui\app.js: startup_fix_prefix.js followed by the game's own
# stonehearth/ui/root/js/app.js, read from your copy of the game. The game's file
# is not shipped with this mod. Run it once after copying the startup_fix folder
# into the game's mods folder, and again after a game update. Windows PowerShell 5.1.
#
#   powershell -ExecutionPolicy Bypass -File install.ps1
#   powershell -ExecutionPolicy Bypass -File install.ps1 -GameDir "D:\Games\Stonehearth"
#   powershell -ExecutionPolicy Bypass -File install.ps1 -Source C:\path\app.js   (a plain copy, for tests)
param(
   [string]$GameDir = 'C:\Program Files (x86)\Steam\steamapps\common\Stonehearth',
   [string]$Source = ''
)
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$prefix = [IO.File]::ReadAllText((Join-Path $here 'startup_fix_prefix.js'))

if ($Source) {
   $original = [IO.File]::ReadAllText($Source)
   $from = $Source
} else {
   Add-Type -AssemblyName System.IO.Compression.FileSystem
   $smod = Join-Path $GameDir 'mods\stonehearth.smod'
   $zip = [IO.Compression.ZipFile]::OpenRead($smod)
   try {
      $entry = $zip.Entries | Where-Object { ($_.FullName -replace '\\', '/') -match '(^|/)ui/root/js/app\.js$' } | Select-Object -First 1
      if (-not $entry) { throw "ui/root/js/app.js not found in $smod" }
      $reader = New-Object IO.StreamReader($entry.Open(), [Text.Encoding]::UTF8)
      try { $original = $reader.ReadToEnd() } finally { $reader.Close() }
      $from = "$smod!$($entry.FullName)"
   } finally {
      $zip.Dispose()
   }
}

if ($original -notmatch 'App = Ember\.Application\.createWithMixins') { throw "unexpected app.js (no App creation) in $from" }
if ($original.Contains('startup_fix')) { throw "$from already contains startup_fix" }

$outDir = Join-Path $here 'ui'
New-Item -ItemType Directory -Force $outDir | Out-Null
$out = Join-Path $outDir 'app.js'
[IO.File]::WriteAllText($out, $prefix + "`r`n" + $original, (New-Object Text.UTF8Encoding($false)))
"startup_fix: wrote $out ($((Get-Item $out).Length) bytes) from $from"
