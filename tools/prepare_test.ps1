# Prepare Test: everything that has to happen before a measured play session.
#
#    prepare_test.cmd                         baseline: all probes, nothing switched off
#    prepare_test.cmd -Variant no_hydrology   A/B test with one load source off
#    prepare_test.cmd -Variant list           show the variants
#
# Steps (the game must be closed):
#    1. back up saved_games to saved_games_backup_<yyyy-MM-dd_HHmm>
#    2. copy this repo's mods into the game's mods folder
#    3. set the load_switch variant in user_settings.json (backup kept next to it)
#    4. start session_monitor if it is not running yet
# It never starts or stops the game.

param(
   [string]$Variant = 'baseline',
   [string]$GameDir = 'C:\Program Files (x86)\Steam\steamapps\common\Stonehearth',
   [string[]]$Mods = @('trace_leak_fix', 'ai_finder_fix', 'memory_probe', 'sim_probe', 'leak_probe', 'load_switch'),
   [switch]$NoBackup,
   [switch]$NoMonitor
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot

$variants = [ordered]@{
   baseline             = @{}
   no_hydrology         = @{ hydrology = $false }
   no_farm_sunlight     = @{ farm_sunlight = $false }
   no_static_poll       = @{ static_scenario_poll = $false }
   all_off              = @{ hydrology = $false; farm_sunlight = $false; static_scenario_poll = $false }
}
if ($Variant -eq 'list' -or -not $variants.Contains($Variant)) {
   Write-Host 'Warianty (-Variant):'
   foreach ($k in $variants.Keys) {
      $off = @($variants[$k].Keys)
      Write-Host ("  {0,-18} {1}" -f $k, $(if ($off.Count) { 'wylaczone: ' + ($off -join ', ') } else { 'nic nie wylaczone' }))
   }
   if ($Variant -ne 'list') { throw "nieznany wariant: $Variant" }
   return
}

if (Get-Process -Name Stonehearth -ErrorAction SilentlyContinue) {
   throw 'Gra jest uruchomiona. Zamknij ja recznie i uruchom ten skrypt ponownie (skrypt nie zamyka gry).'
}

# 1. saves
if (-not $NoBackup) {
   $saves = Join-Path $GameDir 'saved_games'
   $backup = Join-Path $GameDir ('saved_games_backup_' + (Get-Date -Format 'yyyy-MM-dd_HHmm'))
   if (Test-Path -LiteralPath $backup) { throw "kopia juz istnieje: $backup" }
   Write-Host "kopia zapisow -> $backup"
   Copy-Item -LiteralPath $saves -Destination $backup -Recurse
   $n = @(Get-ChildItem -LiteralPath $backup -Recurse -File).Count
   $m = @(Get-ChildItem -LiteralPath $saves -Recurse -File).Count
   if ($n -ne $m) { throw "kopia niepelna: $n z $m plikow" }
   Write-Host "  $n plikow skopiowanych"
}

# 2. mods
$modsDir = Join-Path $GameDir 'mods'
foreach ($mod in $Mods) {
   $src = Join-Path $repo $mod
   if (-not (Test-Path -LiteralPath (Join-Path $src 'manifest.json'))) { throw "brak moda w repo: $src" }
   $dst = Join-Path $modsDir $mod
   if (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Recurse -Force }
   Copy-Item -LiteralPath $src -Destination $dst -Recurse
   # notes for people are not part of the mod
   # (-Include is ignored together with -LiteralPath in PowerShell 5.1, so filter here)
   Get-ChildItem -LiteralPath $dst -Recurse -File | Where-Object { $_.Extension -in '.md', '.txt' } | Remove-Item -Force
   if (-not (Test-Path -LiteralPath (Join-Path $dst 'manifest.json'))) { throw "instalacja $mod nieudana" }
   Write-Host "mod zainstalowany: $mod"
}

# 3. load_switch settings
$settingsPath = Join-Path $GameDir 'user_settings.json'
$settingsText = [IO.File]::ReadAllText($settingsPath)
$settings = $settingsText | ConvertFrom-Json
$wanted = $variants[$Variant]
$current = $null
if ($settings.mods.PSObject.Properties['load_switch']) { $current = $settings.mods.load_switch }
$same = $true
foreach ($name in 'hydrology', 'farm_sunlight', 'static_scenario_poll') {
   $want = if ($wanted.Contains($name)) { $wanted[$name] } else { $true }
   $have = $true
   if ($current -and $current.PSObject.Properties[$name]) { $have = [bool]$current.$name }
   if ($want -ne $have) { $same = $false }
}
if (-not $same) {
   Copy-Item -LiteralPath $settingsPath -Destination ($settingsPath + '.bak_' + (Get-Date -Format 'yyyy-MM-dd_HHmm'))
   $switches = [pscustomobject]@{
      hydrology = -not ($wanted.Contains('hydrology'))
      farm_sunlight = -not ($wanted.Contains('farm_sunlight'))
      static_scenario_poll = -not ($wanted.Contains('static_scenario_poll'))
   }
   if ($settings.mods.PSObject.Properties['load_switch']) { $settings.mods.load_switch = $switches }
   else { $settings.mods | Add-Member -NotePropertyName load_switch -NotePropertyValue $switches }
   $out = $settings | ConvertTo-Json -Depth 50
   [IO.File]::WriteAllText($settingsPath, $out, (New-Object Text.UTF8Encoding $false))
   Write-Host "user_settings.json: wariant $Variant (poprzednia wersja zachowana jako .bak_*)"
} else {
   Write-Host "user_settings.json: wariant $Variant juz ustawiony"
}
if ($Variant -ne 'baseline') {
   Write-Host 'UWAGA: wariant wylacza czesc symulacji. Graj na kopii zapisu i wroc do -Variant baseline po tescie.' -ForegroundColor Yellow
}

# 4. monitor
if (-not $NoMonitor) {
   $running = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -match 'session_monitor' }
   if ($running) {
      Write-Host "session_monitor juz dziala (pid $($running.ProcessId -join ', ')); jesli zostal uruchomiony przed ta aktualizacja, zamknij jego okno i uruchom ten skrypt jeszcze raz, zeby zbieral native.csv"
   } else {
      Start-Process explorer.exe -ArgumentList ('"' + (Join-Path $repo 'session_monitor\start_monitor.cmd') + '"')
      Write-Host 'session_monitor uruchomiony w osobnym oknie'
   }
}

Write-Host "`nGotowe. Uruchom gre. Po sesji: analysis\analyze_session.cmd"
