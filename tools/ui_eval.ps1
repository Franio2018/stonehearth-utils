# UI Eval: run one JavaScript expression in the game's UI page through DevTools
# (127.0.0.1:1338) and print the result as JSON. Used to drive unattended tests:
#
#    ui_eval.ps1 "document.title"
#    ui_eval.ps1 "radiant.call('stonehearth:set_player_game_speed', 0); 'ok'"     # pause
#    ui_eval.ps1 "radiant.call('stonehearth:set_player_game_speed', 1); 'ok'"     # play
#
# Promises are awaited (awaitPromise is not in Chrome 54, so thenables are polled
# through a global). Only one DevTools client can be attached at a time.

param(
   [Parameter(Mandatory = $true, Position = 0)][string]$Expression,
   [string]$DevToolsUrl = 'http://127.0.0.1:1338',
   [int]$TimeoutSec = 30
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Web.Extensions
$json = New-Object System.Web.Script.Serialization.JavaScriptSerializer
$json.MaxJsonLength = [int]::MaxValue

$pages = Invoke-RestMethod -Uri "$DevToolsUrl/json" -TimeoutSec 10
$page = @($pages | Where-Object { $_.type -eq 'page' -and $_.webSocketDebuggerUrl }) | Select-Object -First 1
if (-not $page) { throw 'no page with webSocketDebuggerUrl (another DevTools client attached?)' }

$ws = New-Object System.Net.WebSockets.ClientWebSocket
$ws.ConnectAsync([Uri]$page.webSocketDebuggerUrl, [Threading.CancellationToken]::None).Wait()
$script:nextId = 0

function Receive-Text {
   $buffer = New-Object byte[] 262144
   $ms = New-Object IO.MemoryStream
   do {
      $seg = New-Object ArraySegment[byte] -ArgumentList @(, $buffer)
      $task = $ws.ReceiveAsync($seg, [Threading.CancellationToken]::None)
      if (-not $task.Wait($TimeoutSec * 1000)) { throw 'DevTools timeout' }
      $ms.Write($buffer, 0, $task.Result.Count)
   } while (-not $task.Result.EndOfMessage)
   [Text.Encoding]::UTF8.GetString($ms.ToArray())
}

function Invoke-Cdp([string]$method, $params) {
   $script:nextId++
   $id = $script:nextId
   $bytes = [Text.Encoding]::UTF8.GetBytes($json.Serialize(@{ id = $id; method = $method; params = $params }))
   $seg = New-Object ArraySegment[byte] -ArgumentList @(, $bytes)
   $ws.SendAsync($seg, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, [Threading.CancellationToken]::None).Wait()
   while ($true) {
      $reply = $json.DeserializeObject((Receive-Text))
      if ($reply.ContainsKey('id') -and $reply.id -eq $id) { return $reply }
   }
}

function Get-Value($reply) {
   if ($reply.ContainsKey('error')) { throw ('CDP error: ' + $json.Serialize($reply.error)) }
   $r = $reply.result
   if ($r.ContainsKey('exceptionDetails')) { throw ('JS exception: ' + $json.Serialize($r.exceptionDetails)) }
   return $r.result.value
}

try {
   # Wrap: store the value (or the settled promise value) in a global, then poll it.
   $wrapped = @"
(function(){
  window.__ui_eval = { done: false };
  var finish = function(ok, v){ try { window.__ui_eval = { done: true, ok: ok, v: JSON.stringify(v === undefined ? null : v) }; } catch(e) { window.__ui_eval = { done: true, ok: ok, v: JSON.stringify(String(v)) }; } };
  try {
    var v = eval($($json.Serialize($Expression)));
    if (v && typeof v.then === 'function') { v.then(function(x){ finish(true, x); }, function(e){ finish(false, e); }); }
    else { finish(true, v); }
  } catch (e) { finish(false, String(e && e.stack || e)); }
  return 'started';
})()
"@
   Get-Value (Invoke-Cdp 'Runtime.evaluate' @{ expression = $wrapped; returnByValue = $true }) | Out-Null
   $deadline = (Get-Date).AddSeconds($TimeoutSec)
   while ($true) {
      $state = Get-Value (Invoke-Cdp 'Runtime.evaluate' @{ expression = 'JSON.stringify(window.__ui_eval)'; returnByValue = $true })
      $s = $json.DeserializeObject($state)
      if ($s.done) {
         if (-not $s.ok) { Write-Output ('ERROR ' + $s.v); exit 1 }
         Write-Output $s.v
         break
      }
      if ((Get-Date) -gt $deadline) { Write-Output 'ERROR timeout waiting for promise'; exit 1 }
      Start-Sleep -Milliseconds 200
   }
} finally {
   try { $ws.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, '', [Threading.CancellationToken]::None).Wait(5000) | Out-Null } catch {}
}
