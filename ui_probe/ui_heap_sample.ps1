# UI Heap Sample: which JavaScript code in the game's UI keeps memory alive.
#
# Connects to the UI's DevTools port (Chrome 54 inside Stonehearth), runs V8's
# sampling heap profiler for a while, forces a garbage collection and takes the
# profile. Sampled objects that were collected drop out of the profile, so what
# remains is memory allocated during the sample that is still held - for a leak,
# that is the leak, with the function and file:line that allocated it.
#
#    ui_heap_sample.cmd                 10 minutes, report into the newest session folder
#    ui_heap_sample.cmd -Minutes 30
#
# Writes ui_heap_<time>.txt. The game keeps running normally; sampling costs a
# little UI performance. Only one DevTools client can be attached at a time:
# close any DevTools window on 127.0.0.1:1338 first.

param(
   [int]$Minutes = 10,
   [string]$DevToolsUrl = 'http://127.0.0.1:1338',
   [string]$OutDir,
   [int]$SamplingInterval = 16384,
   [int]$Top = 40,
   # preferred page when several are listed (the game's UI is served from localhost)
   [string]$PageMatch = 'stonehearth|radiant|127\.0\.0\.1|localhost'
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Web.Extensions
$json = New-Object System.Web.Script.Serialization.JavaScriptSerializer
$json.MaxJsonLength = [int]::MaxValue
$json.RecursionLimit = 100000

if (-not $OutDir) {
   $sessions = Join-Path $PSScriptRoot '..\logs\sessions'
   $latest = Get-ChildItem -LiteralPath $sessions -Directory -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -Last 1
   $OutDir = if ($latest) { $latest.FullName } else { $PSScriptRoot }
}

# Page list -> websocket of the game's main UI page
try {
   $pages = Invoke-RestMethod -Uri "$DevToolsUrl/json" -TimeoutSec 10
} catch {
   throw "DevTools nie odpowiada na $DevToolsUrl ($($_.Exception.Message)). Czy gra jest uruchomiona?"
}
$candidates = @($pages | Where-Object { $_.type -eq 'page' -and $_.webSocketDebuggerUrl -and $_.url -notmatch '^(chrome|edge|devtools|about):' })
$page = @($candidates | Where-Object { $_.url -match $PageMatch }) + $candidates | Select-Object -First 1
if (-not $page) {
   throw "Brak strony z webSocketDebuggerUrl - prawdopodobnie inne DevTools sa juz podlaczone (dozwolony jest jeden klient)."
}
Write-Host "strona: $($page.title) $($page.url)"

$ws = New-Object System.Net.WebSockets.ClientWebSocket
$ws.ConnectAsync([Uri]$page.webSocketDebuggerUrl, [Threading.CancellationToken]::None).Wait()
$script:nextId = 0

function Receive-Message {
   $buffer = New-Object byte[] 1048576
   $ms = New-Object IO.MemoryStream
   do {
      $seg = New-Object ArraySegment[byte] -ArgumentList @(, $buffer)
      $task = $ws.ReceiveAsync($seg, [Threading.CancellationToken]::None)
      if (-not $task.Wait(600000)) { throw 'brak odpowiedzi DevTools przez 10 min' }
      $res = $task.Result
      if ($res.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) { throw 'DevTools zamknal polaczenie' }
      $ms.Write($buffer, 0, $res.Count)
   } while (-not $res.EndOfMessage)
   return [Text.Encoding]::UTF8.GetString($ms.ToArray())
}

# Sends one command and waits for its reply; events in between are ignored.
function Invoke-Cdp([string]$method, $params = @{}) {
   $script:nextId++
   $id = $script:nextId
   $msg = $json.Serialize(@{ id = $id; method = $method; params = $params })
   $bytes = [Text.Encoding]::UTF8.GetBytes($msg)
   $seg = New-Object ArraySegment[byte] -ArgumentList @(, $bytes)
   $ws.SendAsync($seg, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, [Threading.CancellationToken]::None).Wait()
   while ($true) {
      $text = Receive-Message
      if (-not $text.StartsWith('{"id":') -and -not $text.Contains('"id":' + $id)) { continue }
      $reply = $json.DeserializeObject($text)
      if ($reply['id'] -ne $id) { continue }
      if ($reply.ContainsKey('error')) { throw "$method : $($json.Serialize($reply['error']))" }
      return $reply['result']
   }
}

function Get-JsHeapMB {
   $r = Invoke-Cdp 'Runtime.evaluate' @{ expression = 'performance.memory ? performance.memory.usedJSHeapSize : -1'; returnByValue = $true }
   $v = [double]$r['result']['value']
   if ($v -lt 0) { return '?' }
   return [math]::Round($v / 1MB, 1)
}

try {
   [void](Invoke-Cdp 'HeapProfiler.enable')
   [void](Invoke-Cdp 'HeapProfiler.collectGarbage')
   $heapStart = Get-JsHeapMB
   [void](Invoke-Cdp 'HeapProfiler.startSampling' @{ samplingInterval = $SamplingInterval })
   $started = Get-Date
   Write-Host ("probkowanie {0} min od {1:HH:mm}, sterta JS {2} MB; gra dziala normalnie" -f $Minutes, $started, $heapStart)
   for ($m = 1; $m -le $Minutes; $m++) {
      Start-Sleep -Seconds 60
      Write-Host ("  {0} min, sterta JS {1} MB" -f $m, (Get-JsHeapMB))
   }
   [void](Invoke-Cdp 'HeapProfiler.collectGarbage')
   $heapEnd = Get-JsHeapMB
   $profile = (Invoke-Cdp 'HeapProfiler.stopSampling')['profile']
   [void](Invoke-Cdp 'HeapProfiler.disable')
} finally {
   try { $ws.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, 'done', [Threading.CancellationToken]::None).Wait(5000) | Out-Null } catch { }
}

# Walk the call tree: self size per function, and the call path of the biggest ones.
$byFunction = @{}
$byFile = @{}
$paths = New-Object 'System.Collections.Generic.List[object]'
$total = 0.0
$stack = New-Object 'System.Collections.Generic.Stack[object]'
$stack.Push(@($profile['head'], @()))
while ($stack.Count -gt 0) {
   $item = $stack.Pop()
   $node = $item[0]; $path = $item[1]
   $cf = $node['callFrame']
   $file = ([string]$cf['url']) -replace '^.*?/(stonehearth|radiant|stonehearth_ace|[\w-]+)/', '$1/'
   if (-not $file) { $file = '(native)' }
   $fn = if ($cf['functionName']) { $cf['functionName'] } else { '(anonymous)' }
   $label = '{0} {1}:{2}' -f $fn, $file, ([int]$cf['lineNumber'] + 1)
   $self = [double]$node['selfSize']
   $here = $path + $label
   if ($self -gt 0) {
      $total += $self
      $byFunction[$label] = $self + [double]$byFunction[$label]
      $byFile[$file] = $self + [double]$byFile[$file]
      $paths.Add([pscustomobject]@{ size = $self; path = $here })
   }
   foreach ($child in $node['children']) { $stack.Push(@($child, $here)) }
}

$out = New-Object 'System.Collections.Generic.List[string]'
$out.Add(("Probka sterty UI: {0:yyyy-MM-dd HH:mm} - {1:HH:mm} ({2} min), sterta JS po GC: {3} MB -> {4} MB" -f $started, (Get-Date), $Minutes, $heapStart, $heapEnd))
$out.Add(("Nadal zajete po GC (z probek): {0:N1} MB. Rozmiary sa szacunkiem z probkowania co {1} B." -f ($total / 1MB), $SamplingInterval))
$out.Add('')
$out.Add('Funkcje, ktorych zaalokowana pamiec nadal zyje:')
foreach ($kv in $byFunction.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First $Top) {
   $out.Add(("  {0,10:N1} KB  {1}" -f ($kv.Value / 1KB), $kv.Key))
}
$out.Add('')
$out.Add('Wg pliku:')
foreach ($kv in $byFile.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 20) {
   $out.Add(("  {0,10:N1} KB  {1}" -f ($kv.Value / 1KB), $kv.Key))
}
$out.Add('')
$out.Add('Sciezki wywolan najwiekszych pozycji (od gory stosu):')
foreach ($p in $paths | Sort-Object size -Descending | Select-Object -First 10) {
   $out.Add(("  {0:N1} KB" -f ($p.size / 1KB)))
   $chain = @($p.path | Where-Object { $_ -notmatch '^\(root\)' })
   [array]::Reverse($chain)
   foreach ($frame in $chain | Select-Object -First 12) { $out.Add("      $frame") }
}

$file = Join-Path $OutDir ('ui_heap_{0:yyyy-MM-dd_HHmm}.txt' -f $started)
[IO.File]::WriteAllLines($file, $out)
$out | Select-Object -First 30 | ForEach-Object { Write-Host $_ }
Write-Host "`nzapisano $file"
