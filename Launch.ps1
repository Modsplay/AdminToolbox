<#
.SYNOPSIS
    Pulls AdminToolbox from the central repo into a temp folder, runs it, and removes every
    trace of it from this machine when you quit.

.DESCRIPTION
    One-liners (paste into any PowerShell window on the box you're remoted into):

      From GitHub / any web server:
        & ([scriptblock]::Create((irm 'https://raw.githubusercontent.com/Modsplay/AdminToolbox/main/Launch.ps1')))

      From a file share:
        & '\\fs01\it$\AdminToolbox\Launch.ps1'

      With options (works for either form):
        & ([scriptblock]::Create((irm '<url>/Launch.ps1'))) -Target PC042 -ADServer DC01

    What it does:
      1. Removes leftovers from earlier sessions that were closed with the X button.
      2. Downloads/copies the toolbox to %TEMP%\AdminToolbox-xxxxxxxx (process-scoped
         execution policy only - nothing persistent is changed).
      3. Runs it.
      4. On exit: offers to move any exports off the box, clears the clipboard if the toolbox
         used it, closes remote sessions, deletes the temp folder, and removes the launch
         command from your PSReadLine history file.

    Not removable by design (and you shouldn't want to): Windows security/PowerShell event
    logs (e.g. script block logging), WinRM logs, and the AD/DC audit trail of changes you make.

.PARAMETER Source
    Auto (default): if this script is running from a folder that contains the toolbox (a
    share or a clone), copy from there; otherwise download the zip from -ZipUrl.
#>
[CmdletBinding()]
param(
    [ValidateSet('Auto', 'Zip', 'Git', 'Share')][string]$Source = 'Auto',

    # ---- set these to your repo once, then commit ----
    [string]$ZipUrl = 'https://github.com/Modsplay/AdminToolbox/archive/refs/heads/main.zip',
    [string]$RepoUrl = 'https://github.com/Modsplay/AdminToolbox.git',
    [string]$Branch = 'main',
    [string]$SharePath = '',

    # GitHub personal access token for a private repo (zip download). Never stored.
    [string]$Token,

    # Passed through to Start-AdminToolbox
    [string]$Target,
    [string]$ADServer,
    [switch]$SimpleMenus,
    [switch]$SkipAD,

    # Refuse to run unless every script file has a valid Authenticode signature.
    [switch]$RequireSignature,
    # Leave PSReadLine history untouched.
    [switch]$KeepHistory,
    # Debug: don't delete the temp folder on exit.
    [switch]$Keep
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$scriptDir = $PSScriptRoot   # empty when launched from a downloaded scriptblock

function Write-L([string]$m, [string]$c = 'Gray') { Write-Host "  $m" -ForegroundColor $c }

# ---------------------------------------------------------------- 1. sweep stale sessions
$tempRoot = [IO.Path]::GetTempPath()
foreach ($old in @(Get-ChildItem -LiteralPath $tempRoot -Directory -Filter 'AdminToolbox-*' -ErrorAction SilentlyContinue)) {
    $lockFile = Join-Path $old.FullName 'session.lock'
    $inUse = $false
    if (Test-Path -LiteralPath $lockFile) {
        try { $fs = [IO.File]::Open($lockFile, 'Open', 'ReadWrite', 'None'); $fs.Close() }
        catch { $inUse = $true }   # another toolbox window is still running
    }
    if (-not $inUse) { Remove-Item -LiteralPath $old.FullName -Recurse -Force -ErrorAction SilentlyContinue }
}

# ---------------------------------------------------------------- 2. session folder + lock
$sessionDir = Join-Path $tempRoot ('AdminToolbox-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$appDir = Join-Path $sessionDir 'app'
$null = New-Item -ItemType Directory -Path $appDir -Force
$lock = [IO.File]::Open((Join-Path $sessionDir 'session.lock'), 'Create', 'ReadWrite', 'None')

$startLocation = Get-Location
$historyPattern = 'AdminToolbox|Launch\.ps1'
$exitCode = 0

try {
    # ------------------------------------------------------------ 3. fetch
    if ($Source -eq 'Auto') {
        if ($SharePath) { $Source = 'Share' }
        elseif ($scriptDir -and (Test-Path -LiteralPath (Join-Path $scriptDir 'AdminToolbox.psd1'))) { $Source = 'Share'; $SharePath = $scriptDir }
        else { $Source = 'Zip' }
    }
    if ($Source -eq 'Share' -and -not $SharePath) { $SharePath = $scriptDir }

    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }

    switch ($Source) {
        'Zip' {
            if ($ZipUrl -match 'YOURORG') { throw 'Set $ZipUrl in Launch.ps1 to your repo before using the web one-liner.' }
            Write-L "Downloading toolbox..."
            $zip = Join-Path $sessionDir 'tb.zip'
            $iwr = @{ Uri = $ZipUrl; OutFile = $zip; UseBasicParsing = $true }
            if ($Token) { $iwr.Headers = @{ Authorization = "token $Token" } }
            Invoke-WebRequest @iwr
            $extract = Join-Path $sessionDir 'extract'
            Expand-Archive -LiteralPath $zip -DestinationPath $extract -Force
            $manifest = Get-ChildItem -LiteralPath $extract -Recurse -Filter 'AdminToolbox.psd1' | Select-Object -First 1
            if (-not $manifest) { throw 'AdminToolbox.psd1 not found in the downloaded archive.' }
            Get-ChildItem -LiteralPath $manifest.DirectoryName -Force | Move-Item -Destination $appDir -Force
            Remove-Item -LiteralPath $zip, $extract -Recurse -Force -ErrorAction SilentlyContinue
        }
        'Git' {
            if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw 'git is not installed here - use -Source Zip or Share.' }
            Write-L "Cloning $RepoUrl ($Branch)..."
            & git clone --quiet --depth 1 --branch $Branch $RepoUrl $appDir 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "git clone failed ($LASTEXITCODE)." }
            Remove-Item -LiteralPath (Join-Path $appDir '.git') -Recurse -Force -ErrorAction SilentlyContinue
        }
        'Share' {
            if (-not (Test-Path -LiteralPath (Join-Path $SharePath 'AdminToolbox.psd1'))) { throw "No toolbox found at $SharePath" }
            Write-L "Copying toolbox from $SharePath..."
            Get-ChildItem -LiteralPath $SharePath -Force | Where-Object { $_.Name -ne '.git' } |
                Copy-Item -Destination $appDir -Recurse -Force
        }
    }

    # ------------------------------------------------------------ 4. trust checks
    Get-ChildItem -LiteralPath $appDir -Recurse -File | Unblock-File -ErrorAction SilentlyContinue
    if ($RequireSignature) {
        $bad = @(Get-ChildItem -LiteralPath $appDir -Recurse -Include '*.ps1', '*.psm1', '*.psd1' |
                Where-Object { (Get-AuthenticodeSignature -LiteralPath $_.FullName).Status -ne 'Valid' })
        if ($bad.Count) { throw "Unsigned or tampered files: $(($bad | ForEach-Object { $_.Name }) -join ', ')" }
    }
    else {
        # Process scope only - gone when this window closes.
        try { Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force -ErrorAction Stop } catch { }
    }

    # ------------------------------------------------------------ 5. run
    $env:ADMINTOOLBOX_SESSIONDIR = $sessionDir
    Import-Module (Join-Path $appDir 'AdminToolbox.psd1') -Force -DisableNameChecking
    $startArgs = @{}
    if ($Target) { $startArgs.Target = $Target }
    if ($ADServer) { $startArgs.ADServer = $ADServer }
    if ($SimpleMenus) { $startArgs.SimpleMenus = $true }
    if ($SkipAD) { $startArgs.SkipAD = $true }
    $ErrorActionPreference = 'Continue'
    Start-AdminToolbox @startArgs
}
catch {
    Write-L "AdminToolbox launcher: $($_.Exception.Message)" 'Red'
    # Where it happened - paste these lines when reporting a problem.
    if ($_.InvocationInfo -and $_.InvocationInfo.PositionMessage) {
        $_.InvocationInfo.PositionMessage -split "\r?\n" | ForEach-Object { Write-L $_ 'DarkGray' }
    }
    if ($_.ScriptStackTrace) {
        $_.ScriptStackTrace -split "\r?\n" | Select-Object -First 8 | ForEach-Object { Write-L "  at $_" 'DarkGray' }
    }
    $exitCode = 1
}
finally {
    # ------------------------------------------------------------ 6. clean up
    Set-Location $startLocation
    Remove-Module AdminToolbox -Force -ErrorAction SilentlyContinue
    Remove-Item Env:\ADMINTOOLBOX_SESSIONDIR -ErrorAction SilentlyContinue
    try { $lock.Close() } catch { }

    if ($Keep) {
        Write-L "Kept (debug): $sessionDir" 'Yellow'
    }
    else {
        for ($i = 0; $i -lt 5 -and (Test-Path -LiteralPath $sessionDir); $i++) {
            Remove-Item -LiteralPath $sessionDir -Recurse -Force -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $sessionDir) { Start-Sleep -Milliseconds 400 }
        }
        if (Test-Path -LiteralPath $sessionDir) {
            # Binary modules (e.g. ExchangeOnlineManagement) stay locked until this PowerShell process exits.
            # Start a hidden helper that waits for this process to end, then deletes the folder.
            try {
                $cmd = "Wait-Process -Id $PID -ErrorAction SilentlyContinue; Start-Sleep -Seconds 2; Remove-Item -LiteralPath '$($sessionDir -replace "'", "''")' -Recurse -Force -ErrorAction SilentlyContinue"
                $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
                $exe = Join-Path $PSHOME 'powershell.exe'
                if (-not (Test-Path -LiteralPath $exe)) { $exe = Join-Path $PSHOME 'pwsh.exe' }
                Start-Process -FilePath $exe -ArgumentList "-NoProfile -NonInteractive -WindowStyle Hidden -EncodedCommand $enc" -WindowStyle Hidden -ErrorAction Stop
                Write-L 'Some files are still in use - they are deleted automatically when you close this PowerShell window.' 'Yellow'
            }
            catch { Write-L "Could not fully remove $sessionDir (it will be swept next launch)." 'Yellow' }
        }
        else { Write-L 'AdminToolbox removed from this machine.' 'Green' }
    }

    if (-not $KeepHistory) {
        try {
            $hist = (Get-PSReadLineOption -ErrorAction Stop).HistorySavePath
            if ($hist -and (Test-Path -LiteralPath $hist)) {
                $lines = [IO.File]::ReadAllLines($hist)
                $kept = @($lines | Where-Object { $_ -notmatch $historyPattern })
                if ($kept.Count -ne $lines.Count) { [IO.File]::WriteAllLines($hist, [string[]]$kept) }
            }
        }
        catch { }
        try { Get-History | Where-Object { $_.CommandLine -match $historyPattern } | ForEach-Object { Clear-History -Id $_.Id } } catch { }
    }
}
if ($exitCode -ne 0) { Write-L 'Exited with errors.' 'Red' }
