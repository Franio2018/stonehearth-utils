<#
.SYNOPSIS
  Records where a running Stonehearth spends CPU time and which call stacks
  hold its growing memory, with the Windows Performance Recorder built into Windows.

.DESCRIPTION
  Attach to a running game (save loaded, simulation running, ideally at the
  hidden 4x speed) and run this script. It needs administrator rights and
  re-launches itself elevated if necessary (one UAC prompt).

  1. CPU: samples all threads for -CpuSeconds (default 120 s) -> cpu.etl
  2. Heap: enables heap stack tracking for the game process, takes a heap
     snapshot after -WarmupSeconds, waits -HeapMinutes (default 10), takes a
     second snapshot -> heap_snapshots.etl. Allocations made after tracking was
     enabled and still alive in the second snapshot are the leak candidates,
     each with the call stack that made it.
  Throughout, the game's private memory is logged every 30 s to memory.csv.

  The game keeps running; tracking is disabled again at the end (also on errors).
  The .etl files contain call stacks and addresses, no game code. Still keep
  them out of the repository (they hold local paths and system details).

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File engine_analysis\record_wpr.ps1
#>
[CmdletBinding()]
param(
    [int]$CpuSeconds = 120,
    [int]$WarmupSeconds = 60,
    [int]$HeapMinutes = 10,
    [string]$OutDir = (Join-Path $env:USERPROFILE ('re\wpr\' + (Get-Date -Format 'yyyy-MM-dd_HHmm'))),
    [switch]$SkipCpu,
    [switch]$SkipHeap,
    [switch]$Elevated   # internal: set when the script re-launched itself
)

$ErrorActionPreference = 'Stop'

function Step($msg) { Write-Host ("[{0:HH:mm:ss}] {1}" -f (Get-Date), $msg) }
function Fail($msg) { Write-Host "ERROR: $msg"; exit 1 }

# ---------------------------------------------------------------- elevation
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    if ($Elevated) { Fail 'still not elevated after re-launch' }
    New-Item -ItemType Directory -Force $OutDir | Out-Null
    $log = Join-Path $OutDir 'record_wpr.log'
    Write-Host "WPR needs administrator rights: re-launching elevated (accept the UAC prompt)."
    Write-Host "Progress of the elevated run goes to $log"
    $params = "-CpuSeconds $CpuSeconds -WarmupSeconds $WarmupSeconds -HeapMinutes $HeapMinutes -OutDir '$OutDir' -Elevated"
    if ($SkipCpu) { $params += ' -SkipCpu' }
    if ($SkipHeap) { $params += ' -SkipHeap' }
    $cmd = "& '$PSCommandPath' $params *> '$log'; exit `$LASTEXITCODE"
    try {
        $p = Start-Process powershell -Verb RunAs -Wait -PassThru -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $cmd)
    } catch {
        Fail "elevation was refused or failed: $($_.Exception.Message)"
    }
    if (Test-Path $log) { Get-Content $log }
    exit $p.ExitCode
}

# ---------------------------------------------------------------- preflight
$wpr = Join-Path $env:WINDIR 'System32\wpr.exe'
if (-not (Test-Path $wpr)) { Fail "wpr.exe not found at $wpr" }
New-Item -ItemType Directory -Force $OutDir | Out-Null

$profiles = (& $wpr -profiles) -join "`n"
foreach ($p in 'CPU', 'HeapSnapshot') {
    if ($profiles -notmatch "(?m)^\s*$p\s") { Fail "this Windows' WPR has no built-in '$p' profile" }
}
$status = (& $wpr -status) -join "`n"
if ($status -notmatch 'not recording') {
    Fail "another WPR recording is active; not touching it. 'wpr -status' says:`n$status"
}

$game = Get-Process -Name Stonehearth -ErrorAction SilentlyContinue | Where-Object {
    try { $_.Modules.ModuleName -contains 'stonehearthd.dll' } catch { $false }
} | Select-Object -First 1
if (-not $game) { Fail 'no running Stonehearth.exe with stonehearthd.dll loaded; start the game and load the save first' }
$gamePid = $game.Id
Step "game process: pid $gamePid, private $([math]::Round($game.PrivateMemorySize64 / 1MB)) MB"

$drive = (Get-Item $OutDir).PSDrive
if ($drive.Free -lt 10GB) { Fail ("less than 10 GB free on {0}: ({1:N1} GB)" -f $drive.Name, ($drive.Free / 1GB)) }

$memCsv = Join-Path $OutDir 'memory.csv'
'time,phase,private_mb,working_set_mb' | Set-Content $memCsv -Encoding ASCII
function Sample($phase) {
    $g = Get-Process -Id $gamePid -ErrorAction SilentlyContinue
    if (-not $g) { Fail 'the game process exited during the recording' }
    $line = '{0:HH:mm:ss},{1},{2},{3}' -f (Get-Date), $phase,
        [math]::Round($g.PrivateMemorySize64 / 1MB), [math]::Round($g.WorkingSet64 / 1MB)
    Add-Content $memCsv $line -Encoding ASCII
    return [math]::Round($g.PrivateMemorySize64 / 1MB)
}
function Wait-Sampling($seconds, $phase) {
    $end = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $end) {
        $mb = Sample $phase
        Write-Host ("  {0}: {1} MB private, {2:N0} s left" -f $phase, $mb, ($end - (Get-Date)).TotalSeconds)
        Start-Sleep -Seconds ([math]::Min(30, [math]::Max(1, ($end - (Get-Date)).TotalSeconds)))
    }
}
function Wpr([string[]]$a) {
    $out = & $wpr @a 2>&1
    if ($LASTEXITCODE -ne 0) { throw "wpr $($a -join ' ') failed ($LASTEXITCODE): $($out -join ' ')" }
}

@(
    "started: $(Get-Date -Format s)",
    "pid: $gamePid",
    "image: $($game.Path)",
    "stonehearthd.dll sha256: $((Get-FileHash (Join-Path (Split-Path $game.Path) 'stonehearthd.dll')).Hash)",
    "windows: $([Environment]::OSVersion.VersionString)",
    "cpu_seconds: $CpuSeconds, warmup_seconds: $WarmupSeconds, heap_minutes: $HeapMinutes"
) | Set-Content (Join-Path $OutDir 'info.txt') -Encoding ASCII

$snapshotEnabled = $false
$recording = $false
try {
    # ------------------------------------------------------------ CPU
    if (-not $SkipCpu) {
        Step "CPU sampling for $CpuSeconds s"
        Wpr @('-start', 'CPU', '-filemode'); $recording = $true
        Wait-Sampling $CpuSeconds 'cpu'
        Step 'saving cpu.etl (can take a minute)'
        Wpr @('-stop', (Join-Path $OutDir 'cpu.etl')); $recording = $false
    }

    # ------------------------------------------------------------ heap
    if (-not $SkipHeap) {
        Step 'enabling heap stack tracking for the game process'
        Wpr @('-snapshotconfig', 'heap', '-pid', "$gamePid", 'enable'); $snapshotEnabled = $true
        Wpr @('-start', 'HeapSnapshot', '-filemode'); $recording = $true
        Wait-Sampling $WarmupSeconds 'warmup'
        Step 'heap snapshot 1'
        Wpr @('-singlesnapshot', 'heap', "$gamePid")
        Sample 'snapshot1' | Out-Null
        Wait-Sampling ($HeapMinutes * 60) 'heap'
        Step 'heap snapshot 2'
        Wpr @('-singlesnapshot', 'heap', "$gamePid")
        Sample 'snapshot2' | Out-Null
        Step 'saving heap_snapshots.etl (can take several minutes)'
        Wpr @('-stop', (Join-Path $OutDir 'heap_snapshots.etl')); $recording = $false
    }
} catch {
    Write-Host "ERROR: $($_.Exception.Message)"
    $failed = $true
} finally {
    if ($recording) { & $wpr -cancel 2>&1 | Out-Null; Write-Host '  recording cancelled' }
    if ($snapshotEnabled) {
        & $wpr -snapshotconfig heap -pid $gamePid disable 2>&1 | Out-Null
        Write-Host '  heap stack tracking disabled'
    }
}
if ($failed) { exit 1 }

Step 'done'
Get-ChildItem $OutDir | ForEach-Object { Write-Host ("  {0,-22} {1,10:N0} KB" -f $_.Name, ($_.Length / 1KB)) }
Write-Host "  folder: $OutDir"
