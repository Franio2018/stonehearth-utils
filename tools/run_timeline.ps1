# Run Timeline: drive one unattended measurement session (tests A + B + C of
# TESTING.md in one run) on a game that is already loaded (start_session.ps1).
#
#    run_timeline.ps1 [-PlayMin 45] [-PauseMin 30] [-MinimizedMin 20] [-Play2Min 30]
#
# Phases: play (speed 1) -> pause, window visible -> pause, window minimized ->
# play. Each phase change is written to phases.csv in the newest session folder
# (time,phase) and to the console. During the second play phase ui_heap_sample
# runs once (10 min). Safety: if free commit memory drops below -MinCommitFreeGB
# the game is paused and the script stops. It never closes the game.

param(
   [int]$PlayMin = 45,
   [int]$PauseMin = 30,
   [int]$MinimizedMin = 20,
   [int]$Play2Min = 30,
   [double]$MinCommitFreeGB = 3,
   [int]$HeapSampleMin = 10,
   # speed of the second play phase: 1 play, 2 fast forward, 4 the hidden third speed
   [int]$Play2Speed = 1,
   [int]$Play1Speed = 1,
   # the first play phase is already running (restarted timeline): don't mark it again
   [switch]$ContinuePlay
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot
$eval = Join-Path $PSScriptRoot 'ui_eval.ps1'
$session = Get-ChildItem (Join-Path $repo 'logs\sessions') -Directory | Sort-Object Name | Select-Object -Last 1
$phases = Join-Path $session.FullName 'phases.csv'
if (-not (Test-Path $phases)) { 'time,phase' | Set-Content -Encoding ascii $phases }

Add-Type @"
using System; using System.Runtime.InteropServices;
public static class TlWin {
 [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
 [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
 [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, IntPtr p);
 [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
 [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint a, uint b, bool f);
 [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h);
 [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
}
"@

function Say($m) { Write-Host ((Get-Date -Format 'HH:mm:ss') + ' ' + $m) }
function Mark($phase) {
   ((Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ',' + $phase) | Add-Content -Encoding ascii $phases
   Say "phase: $phase"
}
function Game { Get-Process Stonehearth -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1 }
function Ui($js) {
   for ($i = 0; $i -lt 3; $i++) { try { return (& $eval $js) } catch { Start-Sleep 5 } }
   Say "UI call failed: $js"
}
function Set-Speed($s) { Ui "radiant.call('stonehearth:set_player_game_speed', $s); 'ok'" | Out-Null }
function Focus-Game {
   $p = Game; if (-not $p) { return }
   $h = $p.MainWindowHandle
   $fg = [TlWin]::GetForegroundWindow(); $t1 = [TlWin]::GetWindowThreadProcessId($fg, [IntPtr]::Zero); $me = [TlWin]::GetCurrentThreadId()
   [TlWin]::AttachThreadInput($me, $t1, $true) | Out-Null
   [TlWin]::ShowWindow($h, 9) | Out-Null; [TlWin]::BringWindowToTop($h) | Out-Null; [TlWin]::SetForegroundWindow($h) | Out-Null
   [TlWin]::AttachThreadInput($me, $t1, $false) | Out-Null
}
function Minimize-Game { $p = Game; if ($p) { [TlWin]::ShowWindow($p.MainWindowHandle, 6) | Out-Null } }

# Waits $minutes, checking the game and commit memory every 30 s. Returns $false to stop.
function Wait-Phase([double]$minutes, [scriptblock]$during) {
   $end = (Get-Date).AddMinutes($minutes)
   $started = $false
   while ((Get-Date) -lt $end) {
      if (-not (Game)) { Say 'game is gone'; Mark 'game_gone'; return $false }
      $free = (Get-CimInstance Win32_OperatingSystem).FreeVirtualMemory / 1MB
      if ($free -lt $MinCommitFreeGB) {
         Say ("commit free {0:N1} GB < {1} GB: pausing the game and stopping" -f $free, $MinCommitFreeGB)
         Set-Speed 0; Mark 'safety_pause'; return $false
      }
      if ($during -and -not $started) { $started = $true; & $during }
      Start-Sleep 30
   }
   return $true
}

Say "session folder: $($session.FullName)"
Focus-Game; Set-Speed $Play1Speed; Mark ('play_x' + $Play1Speed)
if (-not (Wait-Phase $PlayMin $null)) { return }

Set-Speed 0; Mark 'pause_visible'
if (-not (Wait-Phase $PauseMin $null)) { return }

Minimize-Game; Mark 'pause_minimized'
if (-not (Wait-Phase $MinimizedMin $null)) { return }

Focus-Game; Start-Sleep 5; Set-Speed $Play2Speed; Mark ('play2_x' + $Play2Speed)
$sample = {
   Say "ui_heap_sample ($HeapSampleMin min) in the background"
   $script:heapJob = Start-Job -ScriptBlock { param($s, $m, $o) & $s -Minutes $m -OutDir $o 2>&1 | Out-String } `
      -ArgumentList (Join-Path $repo 'ui_probe\ui_heap_sample.ps1'), $HeapSampleMin, $session.FullName
}
if (-not (Wait-Phase $Play2Min $sample)) { return }
if ($script:heapJob) { Receive-Job $script:heapJob -Wait | Write-Host }

Set-Speed 0; Mark 'end_paused'
Say 'timeline finished; the game is left running, paused'
