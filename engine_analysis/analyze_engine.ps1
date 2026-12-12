<#
.SYNOPSIS
  Full Ghidra analysis of the Stonehearth engine (stonehearthd.dll), unattended.

.DESCRIPTION
  1. Downloads portable JDK 25 (Temurin) and Ghidra 12.2 into <WorkDir>\tools and
     verifies their SHA-256 (skipped when already there).
  2. Imports and auto-analyzes x64\stonehearthd.dll into a Ghidra project
     <WorkDir>\projects\sh (the long step: about 1 h or more).
  3. Runs the first queries on the analyzed program into <WorkDir>\out:
     code referencing topology / map_colors / config keys (decompiled),
     all RTTI classes, topology classes, and their virtual methods (decompiled).
  4. Packs the project and the results into
     <WorkDir>\transfer\stonehearth_ghidra.zip, ready to move to another PC
     that has the same Ghidra version (12.2).

  The results contain decompiled game code: keep them local, never commit them.
  Needs about 16 GB of free RAM for the analysis (8 GB machines run out).

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File engine_analysis\analyze_engine.ps1
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File engine_analysis\analyze_engine.ps1 -GameDir "D:\SteamLibrary\steamapps\common\Stonehearth"
#>
[CmdletBinding()]
param(
    # Stonehearth install folder (the one with x64\stonehearthd.dll). Auto-detected when empty.
    [string]$GameDir = '',
    # Analyze this file instead of <GameDir>\x64\stonehearthd.dll (for testing).
    [string]$DllPath = '',
    # Everything goes here: tools, project, results, logs, transfer zip.
    [string]$WorkDir = (Join-Path $env:USERPROFILE 're'),
    # Java heap for Ghidra. Default: 16G, or 60% of RAM on smaller machines.
    [string]$MaxMem = '',
    [int]$Cpus = 0,
    # Turn on "Decompiler Parameter ID" (off by default for this PE in Ghidra
    # 12.2): decompiles every function up front for better parameter counts and
    # types. Hours longer and much more memory. Off by default.
    [switch]$FullAnalysis,
    [switch]$SkipPack
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # Invoke-WebRequest is very slow with the progress bar
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$GhidraUrl    = 'https://github.com/NationalSecurityAgency/ghidra/releases/download/Ghidra_12.2_build/ghidra_12.2_PUBLIC_20261016.zip'
$GhidraSha256 = '2c2cd776db3c1f6a097ba418922378ac3649cadd5e844a6f5f088ae628a7be67'
$GhidraDir    = 'ghidra_12.2_PUBLIC'
$JdkApi       = 'https://api.adoptium.net/v3/assets/latest/25/hotspot?architecture=x64&image_type=jdk&os=windows&vendor=eclipse'
# stonehearthd.dll of release-949 x64 analyzed before; another hash only means another build.
$KnownDllSha256 = '60ffd62e9e151ed4256c229ff50bc808ce61cb68396bca591e9452527ad039ea'
$ProjectName  = 'sh'

$ScriptsSrc = Join-Path $PSScriptRoot 'ghidra_scripts'
$Tools    = Join-Path $WorkDir 'tools'
$Projects = Join-Path $WorkDir 'projects'
$Out      = Join-Path $WorkDir 'out'
$Logs     = Join-Path $WorkDir 'logs'
$Transfer = Join-Path $WorkDir 'transfer'
$Scripts  = Join-Path $WorkDir 'scripts'

function Step($msg) { Write-Host ''; Write-Host ("[{0:HH:mm:ss}] {1}" -f (Get-Date), $msg) -ForegroundColor Cyan }
function Fail($msg) { Write-Host "ERROR: $msg" -ForegroundColor Red; exit 1 }

function Get-Verified($url, $file, $sha256) {
    if (Test-Path $file) {
        if ((Get-FileHash $file -Algorithm SHA256).Hash -eq $sha256.ToUpper()) { return }
        Remove-Item $file -Force
    }
    Write-Host "  downloading $url"
    Invoke-WebRequest -Uri $url -OutFile $file -UseBasicParsing
    $got = (Get-FileHash $file -Algorithm SHA256).Hash
    if ($got -ne $sha256.ToUpper()) { Remove-Item $file -Force; Fail "checksum mismatch for $file ($got)" }
    Write-Host "  SHA-256 OK"
}

# ---------------------------------------------------------------- inputs
Step 'Checking inputs'
if (-not $DllPath) {
    if (-not $GameDir) {
        $candidates = @(
            "${env:ProgramFiles(x86)}\Steam\steamapps\common\Stonehearth",
            "$env:ProgramFiles\Steam\steamapps\common\Stonehearth"
        )
        $lib = "${env:ProgramFiles(x86)}\Steam\steamapps\libraryfolders.vdf"
        if (Test-Path $lib) {
            foreach ($m in [regex]::Matches((Get-Content $lib -Raw), '"path"\s+"([^"]+)"')) {
                $candidates += (Join-Path ($m.Groups[1].Value -replace '\\\\', '\') 'steamapps\common\Stonehearth')
            }
        }
        $GameDir = $candidates | Where-Object { Test-Path (Join-Path $_ 'x64\stonehearthd.dll') } | Select-Object -First 1
        if (-not $GameDir) { Fail 'Stonehearth not found. Pass -GameDir "<folder with x64\stonehearthd.dll>".' }
    }
    $DllPath = Join-Path $GameDir 'x64\stonehearthd.dll'
}
if (-not (Test-Path $DllPath)) { Fail "not found: $DllPath" }
$DllName = Split-Path $DllPath -Leaf
$dllHash = (Get-FileHash $DllPath -Algorithm SHA256).Hash.ToLower()
Write-Host "  target: $DllPath"
if ($DllName -eq 'stonehearthd.dll') {
    if ($dllHash -eq $KnownDllSha256) { Write-Host '  same build as analyzed before (release-949 x64)' }
    else { Write-Host "  NOTE: different build than expected (sha256 $dllHash); fine, addresses will differ" -ForegroundColor Yellow }
}

$ramGB = [math]::Floor((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB)
if (-not $MaxMem) { $MaxMem = if ($ramGB -ge 24) { '16G' } else { '{0}G' -f [math]::Max(2, [math]::Floor($ramGB * 0.6)) } }
if (-not $Cpus) { $Cpus = [math]::Min(8, [Environment]::ProcessorCount) }
Write-Host "  RAM: $ramGB GB, Ghidra heap: $MaxMem, threads: $Cpus"
if ($ramGB -lt 16) { Write-Host '  WARNING: under 16 GB RAM; the analysis ran out of memory on an 8 GB machine.' -ForegroundColor Yellow }

$InputDir = Join-Path $WorkDir 'input'
New-Item -ItemType Directory -Force $Tools, $Projects, $Out, $Logs, $Transfer, $Scripts, $InputDir | Out-Null
Copy-Item (Join-Path $ScriptsSrc '*.java') $Scripts -Force
# Work on a copy: keeps the game file untouched and avoids "Program Files (x86)"
# (spaces, parentheses) in the arguments of Ghidra's .bat launcher.
$target = Join-Path $InputDir $DllName
Copy-Item $DllPath $target -Force

# ---------------------------------------------------------------- tools
Step 'Installing JDK 25 and Ghidra 12.2 (portable, skipped if present)'
$jdk = Get-ChildItem $Tools -Directory -Filter 'jdk-25*' -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $jdk) {
    $asset = (Invoke-RestMethod $JdkApi -UseBasicParsing)[0].binary.package
    $zip = Join-Path $Tools $asset.name
    Get-Verified $asset.link $zip $asset.checksum
    tar -xf $zip -C $Tools; if ($LASTEXITCODE) { Fail 'could not extract JDK' }
    Remove-Item $zip -Force
    $jdk = Get-ChildItem $Tools -Directory -Filter 'jdk-25*' | Select-Object -First 1
}
Write-Host "  JDK: $($jdk.FullName)"
$ghidra = Join-Path $Tools $GhidraDir
if (-not (Test-Path (Join-Path $ghidra 'support\analyzeHeadless.bat'))) {
    $zip = Join-Path $Tools 'ghidra.zip'
    Get-Verified $GhidraUrl $zip $GhidraSha256
    tar -xf $zip -C $Tools; if ($LASTEXITCODE) { Fail 'could not extract Ghidra' }
    Remove-Item $zip -Force
}
Write-Host "  Ghidra: $ghidra"

$env:JAVA_HOME = $jdk.FullName
$env:PATH = (Join-Path $jdk.FullName 'bin') + ';' + $env:PATH
$env:GHIDRA_HEADLESS_MAXMEM = $MaxMem
$headless = Join-Path $ghidra 'support\analyzeHeadless.bat'

function Invoke-Headless([string[]]$HeadlessArgs, [string]$LogName) {
    $console = Join-Path $Logs "$LogName-console.log"
    # Ghidra writes to stderr; with 'Stop' Windows PowerShell 5.1 would abort on the first such line.
    $ErrorActionPreference = 'Continue'
    # UTF-8 without BOM (Tee-Object in PowerShell 5.1 writes UTF-16, which grep and friends can't read).
    $writer = New-Object System.IO.StreamWriter($console, $false, (New-Object System.Text.UTF8Encoding($false)))
    try {
        & $headless @HeadlessArgs 2>&1 | ForEach-Object {
            $line = "$_"
            $writer.WriteLine($line)
            if ($line -match 'REPORT|OutOfMemory|\.java> ') { Write-Host "  $line" }
        }
    } finally {
        $writer.Close()
    }
    $ErrorActionPreference = 'Stop'
    $text = Get-Content $console -Raw
    if ($text -match 'OutOfMemoryError') { Fail "Ghidra ran out of memory (heap $MaxMem). See $console" }
    return $text
}

# ---------------------------------------------------------------- analysis
Step "Importing and analyzing $DllName (the long step, often 1 h or more)"
$started = Get-Date
$importArgs = @($Projects, $ProjectName, '-import', $target, '-overwrite',
    '-scriptPath', $Scripts, '-max-cpu', "$Cpus",
    '-log', (Join-Path $Logs "$ProjectName-import.log"),
    '-scriptlog', (Join-Path $Logs "$ProjectName-scripts.log"))
$importArgs += @('-preScript', $(if ($FullAnalysis) { 'FullAnalysis.java' } else { 'LightAnalysis.java' }))
$text = Invoke-Headless $importArgs "$ProjectName-import"
if ($text -notmatch 'Save succeeded') { Fail "analysis did not save the project. See $Logs" }
Write-Host ("  analysis took {0:N0} min" -f ((Get-Date) - $started).TotalMinutes)

# ---------------------------------------------------------------- first queries
function Run-Script([string]$Name, [string[]]$ScriptArgs, [string]$Tag = '') {
    $a = @($Projects, $ProjectName, '-process', $DllName, '-noanalysis', '-readOnly',
        '-scriptPath', $Scripts, '-postScript', $Name) + $ScriptArgs +
        @('-log', (Join-Path $Logs "$ProjectName-run.log"), '-scriptlog', (Join-Path $Logs "$ProjectName-scripts.log"))
    $logName = "$ProjectName-$($Name -replace '\.java$','')"
    if ($Tag) { $logName += "-$Tag" }
    $t = Invoke-Headless $a $logName
    if ($t -match 'SCRIPT ERROR') { Write-Host "  WARNING: $Name reported an error, see logs" -ForegroundColor Yellow }
}

Step 'Code referencing topology, map_colors and engine config keys'
Run-Script 'FindStringRefs.java' @((Join-Path $Out 'topology_refs'),
    'map_colors', '_colorCounts', 'topology', 'use_topology_service', 'use_reachability_service', 'get_perf_counters')

Step 'C++ classes from RTTI'
Run-Script 'ExportRtti.java' @((Join-Path $Out 'classes_all.tsv')) 'all'
Run-Script 'ExportRtti.java' @((Join-Path $Out 'classes_topology.tsv'), 'topology') 'topology'

Step 'Virtual methods of the topology classes'
# Only polymorphic classes have vftables; TopologySet and ColoringTask have none of their own.
Run-Script 'Decompile.java' @((Join-Path $Out 'topology_classes'), '0', 'TopologyService', 'TopologySet', 'ColoringTask')

# ---------------------------------------------------------------- pack
if (-not $SkipPack) {
    Step 'Packing project and results for transfer'
    $zip = Join-Path $Transfer 'stonehearth_ghidra.zip'
    if (Test-Path $zip) { Remove-Item $zip -Force }
    tar -a -c -f $zip -C $WorkDir projects out logs
    if ($LASTEXITCODE) { Fail 'packing failed' }
    Write-Host ("  {0} ({1:N0} MB)" -f $zip, ((Get-Item $zip).Length / 1MB))
}

Step 'Done'
Write-Host "  project:  $Projects\$ProjectName.gpr (Ghidra 12.2)"
Write-Host "  results:  $Out"
if (-not $SkipPack) { Write-Host "  transfer: $Transfer\stonehearth_ghidra.zip" }
Write-Host '  Results contain decompiled game code: keep them local, do not commit them.'
Write-Host "  Moving the project to a PC with another Windows user name (case matters: Franek != franek)?"
Write-Host "  Set OWNER in projects\$ProjectName.rep\project.prp to that name, or Ghidra refuses to open it."
