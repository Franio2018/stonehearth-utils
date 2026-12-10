# Session Monitor: runs next to Stonehearth, changes nothing in the game.
#
# Every game launch gets its own folder in logs/sessions/<start time>/:
#    stonehearth.log  - everything the game wrote to its log during that session.
#                       The game itself sometimes wipes its log mid-session (seen
#                       under memory pressure), so the file is tailed continuously
#                       and appended here; a wipe only adds a marker line.
#    memory.csv       - one row per sample: game process memory and free system memory.
#    monitor.txt      - what the monitor saw: start, log wipes, warnings, end.
#    native.csv       - every NativeEveryMinutes: how the game's address space is
#                       made up (private / mapped / image memory, private memory by
#                       allocation size class) and its GPU memory. Shows whether
#                       the growth is many small blocks, a few big ones, or the
#                       graphics driver. Read-only: Windows is only asked for the
#                       layout, the game's memory itself is never read.
#    native_sizes.csv - the same moment: how many private allocations of each size
#                       exist (sizes seen at least 5 times).
#
# Start it before or during play and leave the window open; it waits for the
# game, follows every session until the game exits and then waits for the next.
#
#    start_monitor.cmd
#    start_monitor.cmd -KillAboveGB 24      (also close the game past 24 GB)

param(
   [string]$GameDir = 'C:\Program Files (x86)\Steam\steamapps\common\Stonehearth',
   [string]$OutDir = (Join-Path $PSScriptRoot '..\logs\sessions'),
   [string]$ProcessName = 'Stonehearth',
   [int]$SampleSeconds = 15,
   [int]$TailSeconds = 2,
   # 0 = never touch the game. Otherwise kill it once its private memory passes this.
   [double]$KillAboveGB = 0,
   [double]$WarnCommitFreeGB = 4,
   # 0 = no native.csv
   [int]$NativeEveryMinutes = 5
)

$ErrorActionPreference = 'Stop'
$nativeReady = $false
if ($NativeEveryMinutes -gt 0) {
   try {
      Add-Type -Path (Join-Path $PSScriptRoot 'NativeMap.cs')
      $nativeReady = $true
   } catch {
      Write-Host "native snapshots disabled: $($_.Exception.Message)"
   }
}
$logPath = Join-Path $GameDir 'stonehearth.log'
$SIG_BYTES = 26   # '2026-10-24 08:47:32.305057' - first timestamp identifies the file's content

function Write-Event($session, $text) {
   $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $text
   Write-Host $line
   if ($session) { Add-Content -LiteralPath $session.events -Value $line -Encoding UTF8 }
}

function Find-MainProcess {
   $all = @(Get-CimInstance Win32_Process -Filter "Name='$ProcessName.exe'")
   $ids = $all | ForEach-Object { $_.ProcessId }
   # The UI runs as child processes with the same exe name.
   $main = $all | Where-Object { $ids -notcontains $_.ParentProcessId } | Select-Object -First 1
   if (-not $main) { return $null }
   try { return Get-Process -Id $main.ProcessId } catch { return $null }
}

function Get-ChildPrivateMB($mainId) {
   $sum = 0
   foreach ($p in Get-CimInstance Win32_Process -Filter "Name='$ProcessName.exe' AND ParentProcessId=$mainId") {
      try { $sum += (Get-Process -Id $p.ProcessId).PrivateMemorySize64 } catch { }
   }
   return [math]::Round($sum / 1MB)
}

function Start-Session($proc) {
   $started = $proc.StartTime
   $dir = Join-Path $OutDir ($started.ToString('yyyy-MM-dd_HHmmss'))
   New-Item -ItemType Directory -Force -Path $dir | Out-Null
   $s = [pscustomobject]@{
      proc = $proc
      started = $started
      archive = Join-Path $dir 'stonehearth.log'
      csv = Join-Path $dir 'memory.csv'
      events = Join-Path $dir 'monitor.txt'
      native = Join-Path $dir 'native.csv'
      sizes = Join-Path $dir 'native_sizes.csv'
      lastNative = [datetime]::MinValue
      offset = [int64]0
      sig = $null
      wipes = 0
      lastSample = [datetime]::MinValue
      warnedCommit = $false
   }
   # Monitor restarted mid-session: carry on after what is already archived,
   # as long as the game has not wiped its log since (nothing would line up then).
   if (Test-Path -LiteralPath $s.archive) {
      $archived = (Get-Item -LiteralPath $s.archive).Length
      $current = if (Test-Path -LiteralPath $logPath) { (Get-Item -LiteralPath $logPath).Length } else { 0 }
      $wiped = Select-String -LiteralPath $s.archive -Pattern '^===== \[session_monitor\]' -Quiet
      if (-not $wiped -and $archived -le $current) {
         $s.offset = $archived
      } else {
         Add-Content -LiteralPath $s.archive -Encoding ASCII -Value ("`r`n===== [session_monitor] {0} monitor restarted, log copied again from its start =====" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
      }
   }
   if (-not (Test-Path -LiteralPath $s.csv)) {
      Set-Content -LiteralPath $s.csv -Encoding ASCII -Value 'time,pid,private_mb,working_set_mb,handles,threads,cpu_s,ui_private_mb,ram_free_mb,commit_free_mb'
   }
   if ($nativeReady -and -not (Test-Path -LiteralPath $s.native)) {
      Set-Content -LiteralPath $s.native -Encoding ASCII -Value ('time,pid,private_commit_mb,mapped_mb,image_mb,reserved_mb,private_exec_mb,allocations,' +
         'lt64k_mb,64k_1m_mb,1m_16m_mb,16m_256m_mb,ge256m_mb,lt64k_n,64k_1m_n,1m_16m_n,16m_256m_n,ge256m_n,gpu_dedicated_mb,gpu_shared_mb,took_ms')
      Set-Content -LiteralPath $s.sizes -Encoding ASCII -Value 'time,size_kb,count'
   }
   Write-Event $s ("session start: pid {0}, game started {1:yyyy-MM-dd HH:mm:ss}, saving to {2}" -f $proc.Id, $started, $dir)
   return $s
}

# The game rewrites its log at launch; until then the file still holds the
# previous session and must not be copied.
function Test-OldLog($sig, $sessionStart) {
   $t = [datetime]::MinValue
   if (-not [datetime]::TryParseExact($sig.Substring(0, 19), 'yyyy-MM-dd HH:mm:ss', $null, 'None', [ref]$t)) { return $false }
   # The parsed time has whole seconds only.
   return $t -lt $sessionStart.AddSeconds(-1)
}

function Copy-NewLogBytes($s) {
   if (-not (Test-Path -LiteralPath $logPath)) { return }
   $fs = [IO.File]::Open($logPath, 'Open', 'Read', 'ReadWrite, Delete')
   try {
      $len = $fs.Length
      if ($len -lt $SIG_BYTES) {
         if ($len -lt $s.offset) { $s.offset = 0; $s.sig = $null }
         return
      }
      $buf = New-Object byte[] $SIG_BYTES
      [void]$fs.Read($buf, 0, $SIG_BYTES)
      $sig = [Text.Encoding]::ASCII.GetString($buf)

      # Nothing archived yet means the change is the game's normal rewrite at launch.
      if ($s.offset -gt 0 -and (($s.sig -and $sig -ne $s.sig) -or $len -lt $s.offset)) {
         $s.wipes++
         $note = "game rewrote stonehearth.log (wipe #{0}); {1:N0} bytes already archived, new file starts {2}" -f $s.wipes, $s.offset, $sig
         Write-Event $s $note
         Add-Content -LiteralPath $s.archive -Encoding ASCII -Value ("`r`n===== [session_monitor] {0} {1} =====" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $note)
         $s.offset = 0
      }
      $s.sig = $sig
      if (Test-OldLog $sig $s.started) { return }
      if ($len -le $s.offset) { return }

      [void]$fs.Seek($s.offset, 'Begin')
      $out = [IO.File]::Open($s.archive, 'Append', 'Write', 'Read')
      try {
         $chunk = New-Object byte[] 1048576
         while ($s.offset -lt $len) {
            $n = $fs.Read($chunk, 0, [int][math]::Min($chunk.Length, $len - $s.offset))
            if ($n -le 0) { break }
            $out.Write($chunk, 0, $n)
            $s.offset += $n
         }
      } finally { $out.Dispose() }
   } finally { $fs.Dispose() }
}

function Write-Sample($s) {
   $p = $s.proc
   $p.Refresh()
   $os = Get-CimInstance Win32_OperatingSystem
   $privMB = [math]::Round($p.PrivateMemorySize64 / 1MB)
   $commitFreeMB = [math]::Round($os.FreeVirtualMemory / 1KB)
   $row = '{0},{1},{2},{3},{4},{5},{6},{7},{8},{9}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $p.Id, $privMB,
      [math]::Round($p.WorkingSet64 / 1MB), $p.HandleCount, $p.Threads.Count, [math]::Round($p.TotalProcessorTime.TotalSeconds),
      (Get-ChildPrivateMB $p.Id), [math]::Round($os.FreePhysicalMemory / 1KB), $commitFreeMB
   Add-Content -LiteralPath $s.csv -Encoding ASCII -Value $row
   Write-Host ("{0:HH:mm}  game {1:N1} GB, system commit free {2:N1} GB, log archived {3:N1} MB" -f (Get-Date), ($privMB / 1KB), ($commitFreeMB / 1KB), ($s.offset / 1MB))

   if (-not $s.warnedCommit -and $commitFreeMB -lt $WarnCommitFreeGB * 1KB) {
      $s.warnedCommit = $true
      Write-Event $s ("WARNING: only {0:N1} GB of system commit left, the PC may crash soon" -f ($commitFreeMB / 1KB))
   }
   if ($KillAboveGB -gt 0 -and $privMB -gt $KillAboveGB * 1KB) {
      Write-Event $s ("game uses {0:N1} GB > {1} GB limit, closing it" -f ($privMB / 1KB), $KillAboveGB)
      Copy-NewLogBytes $s
      Stop-Process -Id $p.Id -Force
   }
}

function Get-GpuMB($procId) {
   # Class names are not localized, unlike Get-Counter paths. Missing on some drivers.
   $dedicated, $shared = 0, 0
   try {
      foreach ($g in Get-CimInstance Win32_PerfFormattedData_GPUPerformanceCounters_GPUProcessMemory -Filter "Name LIKE 'pid_$($procId)_%'") {
         $dedicated += [double]$g.DedicatedUsage
         $shared += [double]$g.SharedUsage
      }
   } catch { return @('', '') }
   return @([math]::Round($dedicated / 1MB), [math]::Round($shared / 1MB))
}

function Write-Native($s) {
   $t0 = Get-Date
   $snap = [NativeMap]::Take($s.proc.Id)
   $gpu = Get-GpuMB $s.proc.Id
   $mb = { param($b) [math]::Round($b / 1MB) }
   $time = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
   $cols = @($time, $s.proc.Id, (& $mb $snap.PrivateCommit), (& $mb $snap.MappedCommit), (& $mb $snap.ImageCommit),
      (& $mb $snap.Reserved), (& $mb $snap.PrivateExec), $snap.PrivateAllocations)
   $cols += $snap.ClassBytes | ForEach-Object { & $mb $_ }
   $cols += $snap.ClassCount
   $cols += $gpu
   $cols += [math]::Round(((Get-Date) - $t0).TotalMilliseconds)
   Add-Content -LiteralPath $s.native -Encoding ASCII -Value ($cols -join ',')
   $rows = foreach ($kv in $snap.Sizes.GetEnumerator()) {
      if ($kv.Value -ge 5) { '{0},{1},{2}' -f $time, ($kv.Key / 1KB), $kv.Value }
   }
   if ($rows) { Add-Content -LiteralPath $s.sizes -Encoding ASCII -Value $rows }
}

Write-Event $null "session monitor running; waiting for $ProcessName (log: $logPath)"
while ($true) {
   $proc = Find-MainProcess
   if (-not $proc) { Start-Sleep -Seconds 5; continue }

   $s = Start-Session $proc
   while (-not $proc.HasExited) {
      try {
         Copy-NewLogBytes $s
         if (((Get-Date) - $s.lastSample).TotalSeconds -ge $SampleSeconds) {
            $s.lastSample = Get-Date
            Write-Sample $s
         }
         if ($nativeReady -and ((Get-Date) - $s.lastNative).TotalMinutes -ge $NativeEveryMinutes) {
            $s.lastNative = Get-Date
            try { Write-Native $s } catch {
               if (-not $proc.HasExited) { Write-Event $s "native snapshot failed (continuing): $($_.Exception.Message)" }
            }
         }
      } catch {
         if (-not $proc.HasExited) { Write-Event $s "monitor error (continuing): $($_.Exception.Message)" }
      }
      Start-Sleep -Seconds $TailSeconds
   }
   try { Copy-NewLogBytes $s } catch { }
   Write-Event $s ("session end: game exited, {0:N1} MB of log archived, {1} log wipe(s)" -f ($s.offset / 1MB), $s.wipes)
}
