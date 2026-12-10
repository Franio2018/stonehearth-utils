# Analyze Session: finds what grows together with Stonehearth's memory.
#
# Reads one session folder written by session_monitor (memory.csv, native.csv,
# stonehearth.log with the probe mods' lines) and writes next to it:
#    analysis.txt  - the report: memory growth (overall, paused vs running), and
#                    every measured series ranked by how well it follows memory
#    windows.csv   - every series per time window, for Excel
#    analysis.html - chart of memory and the best matching series
#
#    analyze_session.ps1                        newest session
#    analyze_session.ps1 -Session <folder>
#    analyze_session.ps1 -Compare               one line per session (A/B tests)
#
# How to read the ranking:
#    r_diff   correlation of per-window CHANGES (series vs process memory).
#             Both rising steadily is not enough to score high here; the series
#             must speed up and slow down when memory does. Best evidence.
#    r_rate   correlation of the series' value with the memory growth RATE.
#             Fits per-interval things: costs, "made" counts, frames.
#    r_level  correlation of levels. Anything that rises over time scores high,
#             so use it only to shortlist.
#    MB/unit  memory growth per unit of series growth (for counts of objects:
#             roughly how big one leaked object would have to be).

param(
   [string]$Session,
   [string]$SessionsDir = (Join-Path $PSScriptRoot '..\logs\sessions'),
   [int]$WindowMinutes = 10,
   # load and the first autosave are left out
   [int]$SkipMinutes = 15,
   [switch]$Compare,
   [int]$Top = 20
)

$ErrorActionPreference = 'Stop'
$inv = [Globalization.CultureInfo]::InvariantCulture
# numbers in the reports look the same on every system
[Threading.Thread]::CurrentThread.CurrentCulture = $inv

function Parse-Time([string]$s) {
   return [datetime]::ParseExact($s.Substring(0, 19), 'yyyy-MM-dd HH:mm:ss', $inv)
}

function To-Double([string]$s) {
   return [double]::Parse($s, $inv)
}

function Fmt([double]$v, [int]$digits = 2) {
   if ([double]::IsNaN($v)) { return '-' }
   return $v.ToString('F' + $digits, $inv)
}

# Series: name -> List of [time, value] pairs ------------------------------------

function New-Store {
   return New-Object 'System.Collections.Generic.Dictionary[string,System.Collections.Generic.List[object]]'
}

function Add-Point($store, [string]$name, [datetime]$t, [double]$v) {
   $list = $null
   if (-not $store.TryGetValue($name, [ref]$list)) {
      $list = New-Object 'System.Collections.Generic.List[object]'
      $store[$name] = $list
   }
   $list.Add(@($t, $v))
}

function Read-Csv($store, [string]$path, [string]$prefix) {
   if (-not (Test-Path -LiteralPath $path)) { return 0 }
   $rows = Import-Csv -LiteralPath $path
   foreach ($row in $rows) {
      $t = Parse-Time $row.time
      foreach ($p in $row.PSObject.Properties) {
         if ($p.Name -in 'time', 'pid') { continue }
         $v = 0.0
         if ([double]::TryParse([string]$p.Value, [Globalization.NumberStyles]::Float, $inv, [ref]$v)) {
            Add-Point $store ($prefix + $p.Name) $t $v
         }
      }
   }
   return @($rows).Count
}

$kvRegex = [regex]'([A-Za-z_][\w.:/@#-]*)=(-?\d+(?:\.\d+)?)'
$costRegex = [regex]'(?:^|\| )(.+?) (\d+)ms x(\d+)'
$liveRegex = [regex]'(\w+) (\d+) \(\+\d+ made\)'

function Add-Kv($store, [string]$prefix, [string]$text, [datetime]$t) {
   foreach ($m in $kvRegex.Matches($text)) {
      Add-Point $store ($prefix + $m.Groups[1].Value) $t (To-Double $m.Groups[2].Value)
   }
}

# Reads the probe lines out of stonehearth.log. Returns extra facts about the session.
function Read-Log($store, [string]$path) {
   $info = @{ speed = (New-Object 'System.Collections.Generic.List[object]'); switches = ''; lines = 0; first = $null; last = $null }
   if (-not (Test-Path -LiteralPath $path)) { return $info }
   $categoryCounts = @{}
   $allCategories = New-Object 'System.Collections.Generic.HashSet[string]'
   $minuteBucket = $null
   # every category seen so far gets a point each minute, 0 when it was silent
   $flush = {
      foreach ($k in $categoryCounts.Keys) { [void]$allCategories.Add($k) }
      foreach ($k in $allCategories) { Add-Point $store ('log.' + $k) $minuteBucket ([int]$categoryCounts[$k]) }
   }
   foreach ($line in [IO.File]::ReadLines($path)) {
      if ($line.Length -lt 30 -or $line[4] -ne '-' -or $line[10] -ne ' ') { continue }
      $t = $null
      try { $t = Parse-Time $line } catch { continue }
      $info.lines++
      if (-not $info.first) { $info.first = $t }
      $info.last = $t

      # log volume per category, per minute
      $parts = $line.Split('|')
      if ($parts.Count -ge 5) {
         $cat = $parts[3].Trim()
         $minute = $t.AddSeconds(-$t.Second)
         if ($minute -ne $minuteBucket) {
            if ($minuteBucket) { . $flush }
            $categoryCounts = @{}
            $minuteBucket = $minute
         }
         if ($cat) { $categoryCounts[$cat] = 1 + [int]$categoryCounts[$cat] }
         if ($line.Contains('game loop exhausted')) { $categoryCounts['game_loop_exhausted'] = 1 + [int]$categoryCounts['game_loop_exhausted'] }
      }

      $i = $line.IndexOf('[probe_metrics] ')
      if ($i -ge 0) {
         $rest = $line.Substring($i + 16)
         $sp = $rest.IndexOf(' ')
         if ($sp -le 0) { continue }
         $source = $rest.Substring(0, $sp)
         $body = $rest.Substring($sp + 1)
         if ($source -eq 'speed') {
            $m = $kvRegex.Match($body)
            if ($m.Success) { $info.speed.Add(@($t, (To-Double $m.Groups[2].Value))) }
         } elseif ($source -eq 'switch') {
            $info.switches = $body.Trim()
         }
         Add-Kv $store ($source + '.') $body $t
         continue
      }

      $i = $line.IndexOf('[memory_probe] ')
      if ($i -ge 0) {
         $body = $line.Substring($i + 15)
         if ($body -match '^(server|client) t=') {
            $side = $Matches[1]
            Add-Kv $store ("mem_probe.$side.") ($body -replace '^\w+ t=\d+m ', '') $t
         }
         continue
      }

      $i = $line.IndexOf('[sim_probe] ')
      if ($i -ge 0) {
         $body = $line.Substring($i + 12)
         if ($body -match '^t=\d+m ') {
            Add-Kv $store 'sim.' ($body -replace '^t=\d+m ', '') $t
         } elseif ($body -match '^\s+timers: (.*)') {
            foreach ($m in [regex]::Matches($Matches[1], '(\w+) (\d+)/(\d+) active')) {
               Add-Point $store ('sim.timers_' + $m.Groups[1].Value) $t (To-Double $m.Groups[2].Value)
               Add-Point $store ('sim.timers_active_' + $m.Groups[1].Value) $t (To-Double $m.Groups[3].Value)
            }
         } elseif ($body -match '^\s+(timer cost|gameloop cost) (\d+)ms: (.*)') {
            $kind = $Matches[1] -replace ' ', '_'
            Add-Point $store ("sim.$kind") $t (To-Double $Matches[2])
            foreach ($m in $costRegex.Matches($Matches[3])) {
               Add-Point $store ("sim.$kind." + $m.Groups[1].Value.Trim()) $t (To-Double $m.Groups[2].Value)
            }
         } elseif ($body -match '^\s+live after gc \(took (\d+)ms, lua=([\d.]+)MB\): (.*)') {
            Add-Point $store 'sim.full_gc_ms' $t (To-Double $Matches[1])
            Add-Point $store 'sim.lua_after_gc_mb' $t (To-Double $Matches[2])
            foreach ($m in $liveRegex.Matches($Matches[3])) {
               Add-Point $store ('sim.live.' + $m.Groups[1].Value) $t (To-Double $m.Groups[2].Value)
            }
         } elseif ($body -match '^\s+entities (\d+) ') {
            Add-Point $store 'sim.entities' $t (To-Double $Matches[1])
         }
      }
   }
   if ($minuteBucket) { . $flush }
   return $info
}

# Statistics ------------------------------------------------------------------------

function Get-Slope($points) {
   # least squares, value per minute; points are [time, value]
   $n = $points.Count
   if ($n -lt 2) { return [double]::NaN }
   $t0 = $points[0][0]
   $sx = 0.0; $sy = 0.0; $sxx = 0.0; $sxy = 0.0
   foreach ($p in $points) {
      $x = ($p[0] - $t0).TotalMinutes; $y = $p[1]
      $sx += $x; $sy += $y; $sxx += $x * $x; $sxy += $x * $y
   }
   $d = $n * $sxx - $sx * $sx
   if ($d -eq 0) { return [double]::NaN }
   return ($n * $sxy - $sx * $sy) / $d
}

function Get-Corr([double[]]$a, [double[]]$b) {
   $n = 0; $sa = 0.0; $sb = 0.0
   for ($i = 0; $i -lt $a.Length; $i++) {
      if ([double]::IsNaN($a[$i]) -or [double]::IsNaN($b[$i])) { continue }
      $n++; $sa += $a[$i]; $sb += $b[$i]
   }
   if ($n -lt 4) { return [double]::NaN }
   $ma = $sa / $n; $mb = $sb / $n
   $cov = 0.0; $va = 0.0; $vb = 0.0
   for ($i = 0; $i -lt $a.Length; $i++) {
      if ([double]::IsNaN($a[$i]) -or [double]::IsNaN($b[$i])) { continue }
      $da = $a[$i] - $ma; $db = $b[$i] - $mb
      $cov += $da * $db; $va += $da * $da; $vb += $db * $db
   }
   if ($va -le 0 -or $vb -le 0) { return [double]::NaN }
   return $cov / [math]::Sqrt($va * $vb)
}

function Get-Diffs([double[]]$v) {
   $d = New-Object double[] ([math]::Max(0, $v.Length - 1))
   for ($i = 1; $i -lt $v.Length; $i++) { $d[$i - 1] = $v[$i] - $v[$i - 1] }
   return $d
}

# Mean of each window; windows with no point stay NaN.
function Get-WindowMeans($points, $edges) {
   $w = $edges.Count - 1
   $sum = New-Object double[] $w
   $cnt = New-Object int[] $w
   $j = 0
   foreach ($p in $points) {
      $t = $p[0]
      if ($t -lt $edges[0] -or $t -ge $edges[$w]) { continue }
      while ($j -lt $w - 1 -and $t -ge $edges[$j + 1]) { $j++ }
      if ($t -lt $edges[$j]) { $j = 0; while ($j -lt $w - 1 -and $t -ge $edges[$j + 1]) { $j++ } }
      $sum[$j] += $p[1]; $cnt[$j]++
   }
   $out = New-Object double[] $w
   for ($i = 0; $i -lt $w; $i++) { $out[$i] = if ($cnt[$i] -gt 0) { $sum[$i] / $cnt[$i] } else { [double]::NaN } }
   return $out
}

# Memory growth split by game speed: each pair of samples counts for the state
# the game was in at the first sample.
function Get-SpeedSplit($memPoints, $speedEvents, $serverFrames) {
   $res = @{ running_mb = 0.0; running_min = 0.0; paused_mb = 0.0; paused_min = 0.0; source = '' }
   if ($speedEvents.Count -gt 0) {
      $res.source = 'leak_probe (zmiany predkosci gry)'
      $state = { param($t)
         $speed = $null
         foreach ($e in $speedEvents) { if ($e[0] -le $t) { $speed = $e[1] } else { break } }
         return $speed
      }
   } elseif ($serverFrames -and $serverFrames.Count -gt 0) {
      $res.source = 'przyblizenie: minuty z frames=0 w memory_probe = pauza'
      $state = { param($t)
         foreach ($f in $serverFrames) {
            if ($f[0] -ge $t -and ($f[0] - $t).TotalSeconds -le 60) { return $f[1] }
         }
         return $null
      }
   } else {
      return $null
   }
   for ($i = 1; $i -lt $memPoints.Count; $i++) {
      $a = $memPoints[$i - 1]; $b = $memPoints[$i]
      $min = ($b[0] - $a[0]).TotalMinutes
      if ($min -le 0 -or $min -gt 5) { continue }
      $s = & $state $a[0]
      if ($null -eq $s) { continue }
      if ($s -gt 0) { $res.running_mb += $b[1] - $a[1]; $res.running_min += $min }
      else { $res.paused_mb += $b[1] - $a[1]; $res.paused_min += $min }
   }
   return $res
}

# One session ----------------------------------------------------------------------------

function Analyze([string]$dir, [switch]$Quiet) {
   $store = New-Store
   $memRows = Read-Csv $store (Join-Path $dir 'memory.csv') 'proc.'
   [void](Read-Csv $store (Join-Path $dir 'native.csv') 'native.')
   $ui = Join-Path $dir 'ui.csv'
   [void](Read-Csv $store $ui 'ui_cdp.')
   $info = Read-Log $store (Join-Path $dir 'stonehearth.log')

   $mem = $null
   if (-not $store.TryGetValue('proc.private_mb', [ref]$mem) -or $mem.Count -lt 8) {
      throw "brak memory.csv albo za malo probek w $dir"
   }
   $start = $mem[0][0].AddMinutes($SkipMinutes)
   $end = $mem[$mem.Count - 1][0]
   $after = @($mem | Where-Object { $_[0] -ge $start })

   $frames = $null
   [void]$store.TryGetValue('mem_probe.server.frames', [ref]$frames)
   $split = Get-SpeedSplit $after $info.speed $frames

   $citizens = $null
   $maxCitizens = ''
   if ($store.TryGetValue('sim.citizens', [ref]$citizens)) { $maxCitizens = ($citizens | ForEach-Object { $_[1] } | Measure-Object -Maximum).Maximum }

   $summary = [pscustomobject]@{
      session = Split-Path $dir -Leaf
      minutes = [math]::Round(($end - $mem[0][0]).TotalMinutes)
      start_mb = $mem[0][1]
      end_mb = $mem[$mem.Count - 1][1]
      slope = Get-Slope $after
      ui_slope = [double]::NaN
      running = if ($split -and $split.running_min -gt 0) { $split.running_mb / $split.running_min } else { [double]::NaN }
      paused = if ($split -and $split.paused_min -gt 0) { $split.paused_mb / $split.paused_min } else { [double]::NaN }
      paused_min = if ($split) { $split.paused_min } else { 0 }
      citizens = $maxCitizens
      switches = $info.switches
   }
   $uiMem = $null
   if ($store.TryGetValue('proc.ui_private_mb', [ref]$uiMem)) {
      $summary.ui_slope = Get-Slope @($uiMem | Where-Object { $_[0] -ge $start })
   }
   if ($Quiet) { return $summary }

   # Windows
   $edges = New-Object 'System.Collections.Generic.List[datetime]'
   $t = $start
   while ($t -le $end) { $edges.Add($t); $t = $t.AddMinutes($WindowMinutes) }
   if ($edges.Count -lt 5) { throw "sesja za krotka: potrzeba co najmniej 4 okien po $WindowMinutes min po pominieciu $SkipMinutes min" }
   $w = $edges.Count - 1

   $memLevel = Get-WindowMeans $mem $edges
   $memRate = New-Object double[] $w
   for ($i = 0; $i -lt $w; $i++) {
      $pts = @($mem | Where-Object { $_[0] -ge $edges[$i] -and $_[0] -lt $edges[$i + 1] })
      $memRate[$i] = Get-Slope $pts
   }
   $memDiff = Get-Diffs $memLevel

   $results = New-Object 'System.Collections.Generic.List[object]'
   $table = [ordered]@{}
   foreach ($name in ($store.Keys | Sort-Object)) {
      $vals = Get-WindowMeans $store[$name] $edges
      $table[$name] = $vals
      # the process memory itself, measured another way: always on top, says nothing
      if ($name -in 'proc.private_mb', 'proc.working_set_mb', 'native.private_commit_mb', 'proc.ram_free_mb', 'proc.commit_free_mb') { continue }
      $valid = @($vals | Where-Object { -not [double]::IsNaN($_) })
      if ($valid.Count -lt 4) { continue }
      $min = ($valid | Measure-Object -Minimum).Minimum
      $max = ($valid | Measure-Object -Maximum).Maximum
      if ($max -eq $min) { continue }
      $first = $valid[0]; $last = $valid[$valid.Count - 1]
      $growth = $last - $first
      $mbPerUnit = if ($growth -ne 0) { ($summary.end_mb - $memLevel[0]) / $growth } else { [double]::NaN }
      $results.Add([pscustomobject]@{
         series = $name
         r_diff = Get-Corr (Get-Diffs $vals) $memDiff
         r_rate = Get-Corr $vals $memRate
         r_level = Get-Corr $vals $memLevel
         first = $first
         last = $last
         mb_per_unit = $mbPerUnit
      })
   }

   # windows.csv
   $csv = New-Object 'System.Collections.Generic.List[string]'
   $names = @($table.Keys)
   $csv.Add('window_start,mem_rate_mb_min,' + (($names | ForEach-Object { '"' + $_.Replace('"', "'") + '"' }) -join ','))
   for ($i = 0; $i -lt $w; $i++) {
      $cells = @($edges[$i].ToString('yyyy-MM-dd HH:mm'), (Fmt $memRate[$i]))
      foreach ($n in $names) { $v = $table[$n][$i]; $cells += if ([double]::IsNaN($v)) { '' } else { $v.ToString('G6', $inv) } }
      $csv.Add($cells -join ',')
   }
   [IO.File]::WriteAllLines((Join-Path $dir 'windows.csv'), $csv)

   # analysis.txt
   $r = New-Object 'System.Collections.Generic.List[string]'
   $r.Add("Analiza sesji $($summary.session)  (okna po $WindowMinutes min, pominiete pierwsze $SkipMinutes min)")
   $r.Add('')
   $r.Add(("Czas: {0} min, proces gry: {1:N0} MB -> {2:N0} MB, przyrost po zaladowaniu {3} MB/min" -f $summary.minutes, $summary.start_mb, $summary.end_mb, (Fmt $summary.slope 1)))
   if (-not [double]::IsNaN($summary.ui_slope)) { $r.Add("UI (procesy CEF): $(Fmt $summary.ui_slope 1) MB/min") }
   if ($split) {
      $r.Add(("Gra dziala: {0} MB/min przez {1:N0} min;  pauza: {2} MB/min przez {3:N0} min   [{4}]" -f (Fmt $summary.running 1), $split.running_min, (Fmt $summary.paused 1), $split.paused_min, $split.source))
      if ($split.paused_min -ge 10 -and -not [double]::IsNaN($summary.paused)) {
         if ($summary.paused -gt 0.5 * $summary.running) {
            $r.Add('  => pamiec rosnie tez w pauzie: przyczyna raczej po stronie renderowania/klienta/UI, nie symulacji')
         } else {
            $r.Add('  => w pauzie pamiec prawie nie rosnie: przyczyna w symulacji (serwer, AI, uslugi)')
         }
      }
   }
   $r.Add("Okien do korelacji: $w" + $(if ($w -lt 12) { "  (malo - korelacje sa orientacyjne; sesja 2-3 h daje wiarygodniejszy wynik)" } else { "" }))
   if ($info.switches) { $r.Add("Przelaczniki load_switch: $($info.switches)") }
   if ($maxCitizens) { $r.Add("Mieszkancy: $maxCitizens") }

   $native = $null
   if ($store.TryGetValue('native.private_commit_mb', [ref]$native) -and $native.Count -ge 2) {
      $r.Add('')
      $r.Add('Skad rosnie pamiec natywna (native.csv, zmiana od pierwszego do ostatniego pomiaru):')
      foreach ($col in 'private_commit_mb', 'mapped_mb', 'image_mb', 'private_exec_mb', 'lt64k_mb', '64k_1m_mb', '1m_16m_mb', '16m_256m_mb', 'ge256m_mb', 'allocations', 'gpu_dedicated_mb', 'gpu_shared_mb') {
         $s = $null
         if ($store.TryGetValue("native.$col", [ref]$s) -and $s.Count -ge 2) {
            $r.Add(("  {0,-18} {1,10:N0} -> {2,10:N0}  ({3,8:+#,0;-#,0;0})" -f $col, $s[0][1], $s[$s.Count - 1][1], ($s[$s.Count - 1][1] - $s[0][1])))
         }
      }
      $sizesPath = Join-Path $dir 'native_sizes.csv'
      if (Test-Path -LiteralPath $sizesPath) {
         $sz = Import-Csv -LiteralPath $sizesPath
         $times = @($sz | ForEach-Object time | Sort-Object -Unique)
         if ($times.Count -ge 2) {
            $a = @{}; $b = @{}
            foreach ($row in $sz) {
               if ($row.time -eq $times[0]) { $a[$row.size_kb] = [int]$row.count }
               if ($row.time -eq $times[-1]) { $b[$row.size_kb] = [int]$row.count }
            }
            $grow = foreach ($k in $b.Keys) {
               $d = $b[$k] - [int]$a[$k]
               if ($d -gt 0) { [pscustomobject]@{ kb = [double]$k; d = $d; mb = $d * [double]$k / 1024 } }
            }
            $grow = @($grow | Sort-Object mb -Descending | Select-Object -First 8)
            if ($grow.Count) {
               $r.Add('  rozmiary prywatnych blokow, ktorych przybylo najwiecej (rozmiar: +liczba = +MB):')
               foreach ($g in $grow) { $r.Add(("    {0,8:N0} KB: +{1} = +{2:N0} MB" -f $g.kb, $g.d, $g.mb)) }
            }
         }
      }
   }

   $sections = @(
      @{ title = 'Najmocniejsze dowody: zmiany w tych samych oknach co pamiec (r_diff)'; key = 'r_diff' },
      @{ title = 'Wartosc w oknie vs tempo wzrostu pamieci (r_rate; koszty, liczniki "made")'; key = 'r_rate' },
      @{ title = 'Rosnie razem z pamiecia (r_level; tylko do zawezenia listy)'; key = 'r_level' }
   )
   foreach ($sec in $sections) {
      $r.Add('')
      $r.Add($sec.title + ':')
      $r.Add(('  {0,-70} {1,7} {2,7} {3,7} {4,12} {5,12} {6,10}' -f 'seria', 'r_diff', 'r_rate', 'r_level', 'pierwsze', 'ostatnie', 'MB/jedn.'))
      $k = $sec.key
      $ranked = $results | Where-Object { -not [double]::IsNaN($_.$k) } | Sort-Object { - $_.$k } | Select-Object -First $Top
      foreach ($x in $ranked) {
         $nm = if ($x.series.Length -gt 70) { $x.series.Substring(0, 67) + '...' } else { $x.series }
         $r.Add(('  {0,-70} {1,7} {2,7} {3,7} {4,12} {5,12} {6,10}' -f $nm, (Fmt $x.r_diff), (Fmt $x.r_rate), (Fmt $x.r_level), (Fmt $x.first 1), (Fmt $x.last 1), (Fmt $x.mb_per_unit 3)))
      }
   }
   $r.Add('')
   $r.Add('Serie: proc.* = memory.csv, native.* = native.csv, sim.* = sim_probe, mem_probe.* = memory_probe, leak.* = leak_probe,')
   $r.Add('ui.* / perf_server.* / perf_client.* = leak_probe w UI (liczniki silnika), log.* = linie logu na minute wg kategorii.')
   [IO.File]::WriteAllLines((Join-Path $dir 'analysis.txt'), $r)

   # analysis.html: memory + the 6 best r_diff series, each scaled to its own range
   $pick = @('proc.private_mb', 'proc.ui_private_mb') + @($results | Where-Object { -not [double]::IsNaN($_.r_diff) } | Sort-Object { - $_.r_diff } | Select-Object -First 6 | ForEach-Object series)
   $colors = @('#d03b3b', '#8a5cc2', '#2a78c4', '#2e9d5b', '#d08a1e', '#1aa3a3', '#b0457d', '#6b7a1f')
   $chartW = 1000; $chartH = 360
   $t0 = $edges[0]; $span = [math]::Max(1, ($edges[$w] - $t0).TotalMinutes)
   $svg = New-Object Text.StringBuilder
   [void]$svg.Append("<svg viewBox='0 0 $chartW $($chartH + 20)' width='100%' role='img'>")
   [void]$svg.Append("<line x1='0' y1='$chartH' x2='$chartW' y2='$chartH' stroke='currentColor' stroke-opacity='.3'/>")
   $legend = New-Object Text.StringBuilder
   for ($ci = 0; $ci -lt $pick.Count; $ci++) {
      $name = $pick[$ci]; $vals = $table[$name]
      if (-not $vals) { continue }
      $valid = @($vals | Where-Object { -not [double]::IsNaN($_) })
      if ($valid.Count -lt 2) { continue }
      $lo = ($valid | Measure-Object -Minimum).Minimum; $hi = ($valid | Measure-Object -Maximum).Maximum
      if ($hi -eq $lo) { $hi = $lo + 1 }
      $pts = for ($i = 0; $i -lt $w; $i++) {
         if ([double]::IsNaN($vals[$i])) { continue }
         $x = (($edges[$i] - $t0).TotalMinutes + $WindowMinutes / 2) / $span * $chartW
         $y = $chartH - 10 - ($vals[$i] - $lo) / ($hi - $lo) * ($chartH - 20)
         '{0},{1}' -f $x.ToString('F1', $inv), $y.ToString('F1', $inv)
      }
      $width = if ($ci -lt 2) { 3 } else { 1.6 }
      [void]$svg.Append("<polyline fill='none' stroke='$($colors[$ci])' stroke-width='$width' points='$($pts -join ' ')'/>")
      $label = [Net.WebUtility]::HtmlEncode($name)
      [void]$legend.Append("<li><span style='background:$($colors[$ci])'></span>$label <small>($(Fmt $lo 1) - $(Fmt $hi 1))</small></li>")
   }
   [void]$svg.Append("<text x='0' y='$($chartH + 16)' fill='currentColor' font-size='12'>$($edges[0].ToString('HH:mm'))</text>")
   [void]$svg.Append("<text x='$chartW' y='$($chartH + 16)' fill='currentColor' font-size='12' text-anchor='end'>$($edges[$w].ToString('HH:mm'))</text></svg>")
   $report = [Net.WebUtility]::HtmlEncode(($r -join "`n"))
   $html = @"
<!doctype html><html lang="pl"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Analiza sesji $($summary.session)</title>
<style>
:root { --bg:#fbfaf8; --fg:#222; --muted:#666; --card:#fff; --line:#e3e0da; }
@media (prefers-color-scheme: dark) { :root { --bg:#1b1b1d; --fg:#e8e6e3; --muted:#a09d98; --card:#242427; --line:#3a3a3f; } }
body { background:var(--bg); color:var(--fg); font:15px/1.5 system-ui, sans-serif; margin:0; padding:24px 16px; }
main { max-width:1100px; margin:0 auto; }
.card { background:var(--card); border:1px solid var(--line); border-radius:10px; padding:16px; margin:16px 0; }
ul { list-style:none; padding:0; margin:8px 0 0; columns:2; }
li { font-size:13px; margin:2px 0; break-inside:avoid; }
li span { display:inline-block; width:12px; height:12px; border-radius:2px; margin-right:6px; vertical-align:-1px; }
small, .muted { color:var(--muted); }
pre { white-space:pre; overflow-x:auto; font-size:12.5px; }
@media (max-width:640px) { ul { columns:1; } }
</style></head><body><main>
<h1>Analiza sesji $($summary.session)</h1>
<p class="muted">Kazda linia jest przeskalowana do wlasnego zakresu (podany w nawiasie). Grube linie: pamiec procesu gry i UI. Cienkie: serie, ktore najlepiej podazaja za zmianami pamieci (r_diff).</p>
<div class="card">$svg<ul>$legend</ul></div>
<div class="card"><pre>$report</pre></div>
</main></body></html>
"@
   [IO.File]::WriteAllText((Join-Path $dir 'analysis.html'), $html, (New-Object Text.UTF8Encoding $false))
   return $summary
}

# Main -------------------------------------------------------------------------------------

if ($Compare) {
   $rows = foreach ($d in Get-ChildItem -LiteralPath $SessionsDir -Directory | Sort-Object Name) {
      try { Analyze $d.FullName -Quiet } catch { Write-Host "pomijam $($d.Name): $($_.Exception.Message)" }
   }
   $lines = @('{0,-19} {1,6} {2,8} {3,8} {4,9} {5,9} {6,9} {7,8} {8,6}  {9}' -f 'sesja', 'min', 'start', 'koniec', 'MB/min', 'gra MB/m', 'pauza', 'UI MB/m', 'osob', 'load_switch')
   foreach ($x in $rows) {
      $lines += '{0,-19} {1,6} {2,8:N0} {3,8:N0} {4,9} {5,9} {6,9} {7,8} {8,6}  {9}' -f $x.session, $x.minutes, $x.start_mb, $x.end_mb, (Fmt $x.slope 1), (Fmt $x.running 1), (Fmt $x.paused 1), (Fmt $x.ui_slope 1), $x.citizens, $x.switches
   }
   $out = Join-Path $SessionsDir 'compare.txt'
   [IO.File]::WriteAllLines($out, $lines)
   $lines | ForEach-Object { Write-Host $_ }
   Write-Host "`nzapisano $out"
   return
}

if (-not $Session) {
   $latest = Get-ChildItem -LiteralPath $SessionsDir -Directory | Sort-Object Name | Select-Object -Last 1
   if (-not $latest) { throw "brak sesji w $SessionsDir" }
   $Session = $latest.FullName
}
$sw = [Diagnostics.Stopwatch]::StartNew()
$summary = Analyze (Resolve-Path -LiteralPath $Session).Path
Get-Content -LiteralPath (Join-Path $Session 'analysis.txt') | Select-Object -First 45 | ForEach-Object { Write-Host $_ }
Write-Host ("`nraport: {0}\analysis.txt, wykres: analysis.html, dane: windows.csv  ({1:N1} s)" -f $Session, $sw.Elapsed.TotalSeconds)
