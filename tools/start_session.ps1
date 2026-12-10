# Start Session: launch Stonehearth through Steam and load the most recent save
# with the currently installed mods ("Continue Anyway"), unattended.
#
#    start_session.ps1
#
# Steps:
#    1. steam://rungameid/253250, wait for the UI's DevTools port (127.0.0.1:1338)
#    2. wait for the title screen. If the UI is stuck on a black screen (seen
#       2026-12-10: App never got its first radiant.call replies, so no mod UI
#       file was loaded and Ember readiness stayed deferred), run App._loadModules()
#       again once calls answer.
#    3. click Continue, then "Continue Anyway" in the mods-mismatch dialog.
#       "Apply Mod Changes" would switch to the save's own mod list and drop
#       mods added since the save (leak_probe, load_switch).
#    4. wait for "Changed UI Screen after load" in stonehearth.log
# Run prepare_test first; this script never closes the game.

param(
   [string]$GameDir = 'C:\Program Files (x86)\Steam\steamapps\common\Stonehearth',
   [int]$TimeoutMinutes = 15
)

$ErrorActionPreference = 'Stop'
$eval = Join-Path $PSScriptRoot 'ui_eval.ps1'
$log = Join-Path $GameDir 'stonehearth.log'
$deadline = (Get-Date).AddMinutes($TimeoutMinutes)

function Say($m) { Write-Host ((Get-Date -Format 'HH:mm:ss') + ' ' + $m) }
function Ui($js) { try { & $eval $js 2>$null } catch { $null } }

if (-not (Get-Process Stonehearth -ErrorAction SilentlyContinue)) {
   Say 'starting the game through Steam'
   Start-Process explorer.exe 'steam://rungameid/253250'
}

# 1-2: title screen
$fixed = $false
$titleSeen = $null
while ($true) {
   if ((Get-Date) -gt $deadline) { throw 'timeout waiting for the title screen' }
   Start-Sleep 5
   $s = Ui "(function(){ if (typeof App === 'undefined') return 'noapp'; var b=document.getElementById('continueGameButton'); if (b && b.offsetParent) return 'title'; return 'wait:' + App._readinessDeferrals + ':' + (App._moduleData ? 1 : 0); })()"
   if (-not $s) { continue }
   if ($s -match 'title') { Say 'title screen'; break }
   if ($s -match '"wait:1:0"') {
      if (-not $titleSeen) { $titleSeen = Get-Date }
      # give the normal start 90 s, then load the UI modules ourselves
      if (-not $fixed -and ((Get-Date) - $titleSeen).TotalSeconds -gt 90) {
         $ok = Ui "new Promise(function(res){ radiant.call('radiant:get_modules').done(function(){res('ok')}); setTimeout(function(){res('no')}, 10000); })"
         if ($ok -match 'ok') {
            Say 'UI stuck before loading mod files; running App._loadModules()'
            Ui "App._loadModules(); 'ok'" | Out-Null
            $fixed = $true
         }
      }
   }
}

# 3: continue with the installed mods
Start-Sleep 3
Ui "`$('#continueGameButton').click(); 'ok'" | Out-Null
$clicked = $false
for ($i = 0; $i -lt 20; $i++) {
   Start-Sleep 2
   $r = Ui "(function(){ var b=document.getElementById('continueAnyway'); if (b && b.offsetParent) { `$(b).click(); return 'anyway'; } return document.getElementById('continueGameButton') ? 'title' : 'loading'; })()"
   if ($r -match 'anyway') { Say 'mods dialog: Continue Anyway'; $clicked = $true; break }
   if ($r -match 'loading') { Say 'loading (no mods dialog)'; $clicked = $true; break }
}
if (-not $clicked) { throw 'Continue did not start loading' }

# 4: wait for the game
$startLines = @(Get-Content $log -ErrorAction SilentlyContinue).Count
while ($true) {
   if ((Get-Date) -gt $deadline) { throw 'timeout waiting for the save to load' }
   Start-Sleep 10
   $lines = @(Get-Content $log -ErrorAction SilentlyContinue)
   $new = if ($lines.Count -gt $startLines) { $lines[$startLines..($lines.Count - 1)] } else { $lines }
   if ($new -match 'Changed UI Screen after load') { Say 'save loaded'; break }
}
