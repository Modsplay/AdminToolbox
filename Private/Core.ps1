# Core state, config, logging, remoting and AD plumbing.

function Initialize-TbState {
    $version = '0.0.0'
    try { $version = (Import-PowerShellDataFile (Join-Path $script:TbRoot 'AdminToolbox.psd1')).ModuleVersion } catch { }

    # Session folder: Launch.ps1 sets this so everything lands in one temp folder that it deletes on exit.
    $sessionDir = $env:ADMINTOOLBOX_SESSIONDIR
    if (-not $sessionDir) { $sessionDir = Join-Path ([IO.Path]::GetTempPath()) ('AdminToolbox-' + [guid]::NewGuid().ToString('N').Substring(0, 8)) }

    $script:Tb = [pscustomobject]@{
        Version        = $version
        Root           = $script:TbRoot
        Config         = (Get-TbConfig)
        SessionDir     = $sessionDir
        ExportPath     = (Join-Path $sessionDir 'exports')
        Target         = 'localhost'
        TargetCred     = $null
        ADAvailable    = $false
        ADMode         = 'None'
        ADDomain       = ''
        ADDomainSID    = ''
        ADPDC          = ''
        ADServer       = ''
        ADCred         = $null
        ADSession      = $null
        ADProxyModule  = $null
        ExConnected    = $false
        ExMode         = ''
        ExServer       = ''
        ExSession      = $null
        ExModule       = $null
        Actions        = New-Object System.Collections.Generic.List[object]
        SimpleMenus    = $false
        ClipboardUsed  = $false
        IsElevated     = $null
    }
    $script:TbRebootOnExit = $false
}

function Get-TbConfig {
    $base = Import-PowerShellDataFile (Join-Path $script:TbRoot 'config\toolbox.config.psd1')
    if ($env:APPDATA) {
        $localFile = Join-Path $env:APPDATA 'AdminToolbox\config.local.psd1'
        if (Test-Path -LiteralPath $localFile) {
            try { $base = Merge-TbHashtable $base (Import-PowerShellDataFile $localFile) }
            catch { Write-Warning "Ignoring $localFile : $($_.Exception.Message)" }
        }
    }
    return $base
}

function Merge-TbHashtable {
    param([hashtable]$Base, [hashtable]$Override)
    $result = @{}
    foreach ($k in $Base.Keys) { $result[$k] = $Base[$k] }
    foreach ($k in $Override.Keys) {
        if ($result[$k] -is [hashtable] -and $Override[$k] -is [hashtable]) {
            $result[$k] = Merge-TbHashtable $result[$k] $Override[$k]
        }
        else { $result[$k] = $Override[$k] }
    }
    return $result
}

function Expand-TbPath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    return [Environment]::ExpandEnvironmentVariables($Path)
}

function Test-TbElevated {
    if ($null -eq $script:Tb.IsElevated) {
        try {
            $id = [Security.Principal.WindowsIdentity]::GetCurrent()
            $script:Tb.IsElevated = (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        }
        catch { $script:Tb.IsElevated = $false }
    }
    return $script:Tb.IsElevated
}

# ---------------------------------------------------------------- logging

function Write-TbLog {
    param(
        [string]$Action,
        [string]$Target = '',
        [string]$Detail = '',
        [ValidateSet('Info', 'Change', 'Error')][string]$Level = 'Change'
    )
    $entry = [pscustomobject]@{
        Time     = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        Tech     = "$env:USERDOMAIN\$env:USERNAME"
        RunOn    = $env:COMPUTERNAME
        TargetPC = $script:Tb.Target
        Level    = $Level
        Action   = $Action
        Object   = $Target
        Detail   = $Detail
    }
    $fileName = 'Toolbox-{0:yyyy-MM}.csv' -f (Get-Date)
    foreach ($dir in @((Expand-TbPath $script:Tb.Config.Logging.CentralPath), (Expand-TbPath $script:Tb.Config.Logging.LocalPath))) {
        if (-not $dir) { continue }
        try {
            if (-not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }
            $entry | Export-Csv -LiteralPath (Join-Path $dir $fileName) -Append -NoTypeInformation -Encoding UTF8
        }
        catch { }
    }
}

function Export-TbData {
    param([object[]]$Data, [string]$Name = 'export')
    if (-not (Test-Path -LiteralPath $script:Tb.ExportPath)) { $null = New-Item -ItemType Directory -Path $script:Tb.ExportPath -Force }
    $safe = ($Name -replace '[^\w\-\.]', '_')
    $file = Join-Path $script:Tb.ExportPath ('{0}-{1:yyyyMMdd-HHmmss}.csv' -f $safe, (Get-Date))
    $Data | Export-Csv -LiteralPath $file -NoTypeInformation -Encoding UTF8
    return $file
}

function Set-TbClipboard([string]$Text) {
    $script:Tb.ClipboardUsed = $true
    try { Set-Clipboard -Value $Text -ErrorAction Stop }
    catch { $Text | & "$env:SystemRoot\System32\clip.exe" }
}

# ---------------------------------------------------------------- password generator

function New-TbPassword {
    param([int]$Length = 16)
    if ($Length -lt 8) { $Length = 8 }
    $sets = @('ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnopqrstuvwxyz', '23456789', '!@#$%*-_=+?')
    $all = -join $sets
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $buf = New-Object byte[] 4
    $next = {
        param([int]$Max)
        $rng.GetBytes($buf)
        [int]([BitConverter]::ToUInt32($buf, 0) % [uint32]$Max)
    }
    $chars = New-Object System.Collections.Generic.List[char]
    foreach ($s in $sets) { $chars.Add($s[(& $next $s.Length)]) }
    while ($chars.Count -lt $Length) { $chars.Add($all[(& $next $all.Length)]) }
    for ($i = $chars.Count - 1; $i -gt 0; $i--) {
        $j = & $next ($i + 1)
        $tmp = $chars[$i]; $chars[$i] = $chars[$j]; $chars[$j] = $tmp
    }
    $rng.Dispose()
    return (-join $chars)
}

# ---------------------------------------------------------------- target computer (remoting)

function Test-TbTargetIsLocal {
    $t = "$($script:Tb.Target)".Trim()
    if (-not $t) { return $true }
    $names = @('localhost', '.', '127.0.0.1', '::1', $env:COMPUTERNAME)
    if ($names -contains $t) { return $true }
    if ($t -like "$env:COMPUTERNAME.*") { return $true }
    return $false
}

# Runs a self-contained scriptblock on the current target computer.
# The scriptblock must not call toolbox functions (they don't exist on the remote side).
function Invoke-TbTarget {
    param(
        [Parameter(Mandatory)][scriptblock]$ScriptBlock,
        [object[]]$ArgumentList = @()
    )
    if (Test-TbTargetIsLocal) {
        return (& $ScriptBlock @ArgumentList)
    }
    $p = @{ ComputerName = $script:Tb.Target; ScriptBlock = $ScriptBlock; ArgumentList = $ArgumentList; ErrorAction = 'Stop' }
    if ($script:Tb.TargetCred) { $p.Credential = $script:Tb.TargetCred }
    return (Invoke-Command @p | Select-Object -Property * -ExcludeProperty PSComputerName, RunspaceId, PSShowComputerName)
}

# Runs a self-contained scriptblock on a named computer (local if it's this machine).
function Invoke-TbOn {
    param([string]$Computer, [Parameter(Mandatory)][scriptblock]$ScriptBlock, [object[]]$ArgumentList = @())
    $isLocal = (-not $Computer) -or (@('localhost', '.', '127.0.0.1', $env:COMPUTERNAME) -contains $Computer) -or ($Computer -like "$env:COMPUTERNAME.*")
    if ($isLocal) { return (& $ScriptBlock @ArgumentList) }
    $p = @{ ComputerName = $Computer; ScriptBlock = $ScriptBlock; ArgumentList = $ArgumentList; ErrorAction = 'Stop' }
    if ($script:Tb.TargetCred) { $p.Credential = $script:Tb.TargetCred }
    return (Invoke-Command @p | Select-Object -Property * -ExcludeProperty PSComputerName, RunspaceId, PSShowComputerName)
}

function Get-TbTargetName {
    if (Test-TbTargetIsLocal) { return $env:COMPUTERNAME }
    return $script:Tb.Target
}

# ---------------------------------------------------------------- Active Directory

function Get-TbADParams {
    $p = @{}
    if ($script:Tb.ADServer) { $p.Server = $script:Tb.ADServer }
    if ($script:Tb.ADCred) { $p.Credential = $script:Tb.ADCred }
    return $p
}

function Get-TbADSearchParams {
    $p = Get-TbADParams
    if ($script:Tb.Config.AD.SearchBase) { $p.SearchBase = $script:Tb.Config.AD.SearchBase }
    return $p
}

function Initialize-TbAD {
    $t = $script:Tb
    $t.ADAvailable = $false
    $t.ADMode = 'None'
    try {
        if (Get-Module -ListAvailable -Name ActiveDirectory) {
            Import-Module ActiveDirectory -Global -ErrorAction Stop -WarningAction SilentlyContinue
            $t.ADMode = 'RSAT'
        }
        elseif ($t.Config.AD.ProxyServer) {
            Write-TbInfo "RSAT not installed here - importing AD cmdlets from $($t.Config.AD.ProxyServer)..."
            if ($t.ADSession) { Remove-PSSession $t.ADSession -ErrorAction SilentlyContinue }
            $p = @{ ComputerName = $t.Config.AD.ProxyServer; ErrorAction = 'Stop' }
            if ($t.ADCred) { $p.Credential = $t.ADCred }
            $t.ADSession = New-PSSession @p
            $t.ADProxyModule = Import-Module -PSSession $t.ADSession -Name ActiveDirectory -Global -DisableNameChecking -PassThru -ErrorAction Stop -WarningAction SilentlyContinue
            $t.ADMode = 'Proxy'
        }
        else {
            return
        }
        $adp = Get-TbADParams
        $d = Get-ADDomain @adp -ErrorAction Stop
        $t.ADDomain = $d.DNSRoot
        $t.ADDomainSID = "$($d.DomainSID.Value)"
        $t.ADPDC = $d.PDCEmulator
        $t.ADAvailable = $true
    }
    catch {
        Write-TbWarn "Active Directory not available: $($_.Exception.Message)"
        $t.ADMode = 'None'
        Start-Sleep -Seconds 2
    }
}

function Assert-TbAD {
    if (-not $script:Tb.ADAvailable) {
        throw 'Active Directory tools are not available. Install RSAT (Add-WindowsCapability -Online -Name Rsat.ActiveDirectory.DS-LDS.Tools~~~~0.0.1.0) or set AD.ProxyServer in the config.'
    }
}

function ConvertTo-TbLdapValue([string]$Value) {
    $sb = New-Object System.Text.StringBuilder
    foreach ($c in $Value.ToCharArray()) {
        switch ([int]$c) {
            92 { [void]$sb.Append('\5c') }   # \
            42 { [void]$sb.Append('\2a') }   # *
            40 { [void]$sb.Append('\28') }   # (
            41 { [void]$sb.Append('\29') }   # )
            0 { [void]$sb.Append('\00') }
            default { [void]$sb.Append($c) }
        }
    }
    return $sb.ToString()
}

function ConvertFrom-TbDN([string]$DistinguishedName) {
    if (-not $DistinguishedName) { return '' }
    $first = ($DistinguishedName -split '(?<!\\),')[0]
    return (($first -replace '^(CN|OU|DC)=', '') -replace '\\(.)', '$1')
}

function Get-TbParentDN([string]$DistinguishedName) {
    return ($DistinguishedName -replace '^.+?(?<!\\),', '')
}

function Format-TbDate($Date) {
    if ($null -eq $Date -or "$Date" -eq '') { return 'never' }
    try { return ([datetime]$Date).ToString('yyyy-MM-dd HH:mm') } catch { return "$Date" }
}

# ---------------------------------------------------------------- action registry

function Register-TbAction {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Category,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Action,
        [string]$Description = '',
        [ValidateSet('None', 'AD', 'Exchange')][string]$Requires = 'None',
        [int]$Order = 100
    )
    $existing = @($script:Tb.Actions | Where-Object { $_.Category -eq $Category -and $_.Name -eq $Name })
    foreach ($e in $existing) { [void]$script:Tb.Actions.Remove($e) }
    $script:Tb.Actions.Add([pscustomobject]@{
            Category    = $Category
            Name        = $Name
            Description = $Description
            Requires    = $Requires
            Order       = $Order
            Action      = $Action
        })
}

function Invoke-TbAction($Action) {
    Write-TbTitle "$($Action.Category) > $($Action.Name)"
    if ($Action.Requires -eq 'AD' -and -not $script:Tb.ADAvailable) {
        Write-TbWarn 'This tool needs Active Directory, which is not available in this session.'
        Write-TbInfo 'Install RSAT, set AD.ProxyServer in the config, or use Toolbox > Reconnect AD.'
        Wait-TbKey
        return
    }
    if ($Action.Requires -eq 'Exchange' -and -not $script:Tb.ExConnected) {
        Invoke-TbSafely -Name 'Connect to Exchange' -ScriptBlock { Connect-TbExchange }
        if (-not $script:Tb.ExConnected) { return }
        Write-TbTitle "$($Action.Category) > $($Action.Name)"
    }
    Invoke-TbSafely -Name $Action.Name -ScriptBlock $Action.Action
}

# Implicit-remoting modules (AD proxy, Exchange) are written to a tmp_* folder under %TEMP%.
# Remove the module and that folder so nothing is left on the machine.
function Remove-TbImplicitModule($Module) {
    if (-not $Module) { return }
    $base = $Module.ModuleBase
    Remove-Module -Name $Module.Name -Force -ErrorAction SilentlyContinue
    if ($base -and (Split-Path -Path $base -Leaf) -like 'tmp_*' -and (Test-Path -LiteralPath $base)) {
        Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Show-TbCategory([string]$Category) {
    while ($true) {
        if ($script:TbRebootOnExit) { return }
        $acts = @($script:Tb.Actions | Where-Object { $_.Category -eq $Category } | Sort-Object Order, Name)
        $sel = Show-TbMenu -Title $Category -Items $acts -LabelScript {
            param($a)
            $s = '{0,-40} {1}' -f $a.Name, $a.Description
            if ($a.Requires -eq 'AD' -and -not $script:Tb.ADAvailable) { $s += '  [AD n/a]' }
            $s
        }
        if (-not $sel) { return }
        Invoke-TbAction $sel
    }
}

# ---------------------------------------------------------------- entry point

function Start-AdminToolbox {
    [CmdletBinding()]
    param(
        [string]$Target,
        [string]$ADServer,
        [switch]$SimpleMenus,
        [switch]$SkipAD
    )
    $t = $script:Tb
    $t.SimpleMenus = [bool]($SimpleMenus -or $t.Config.UI.SimpleMenus)
    $script:TbRawKeyCache = $null
    if ($Target) { $t.Target = $Target }
    if ($ADServer) { $t.ADServer = $ADServer } elseif ($t.Config.AD.Server) { $t.ADServer = $t.Config.AD.Server }

    try {
        if (-not $SkipAD) {
            Write-TbInfo 'Loading Active Directory module...'
            Initialize-TbAD
        }
        if ($t.Config.Exchange -and $t.Config.Exchange.AutoConnect) {
            Invoke-TbSafely -Name 'Connect to Exchange' -ScriptBlock { Connect-TbExchange }
        }
        Write-TbLog -Level Info -Action 'Session start' -Detail "v$($t.Version) AD=$($t.ADMode)"

        # Category position from config. Plain hashtable lookup - [array]::IndexOf on an object[]
        # with a string argument trips PowerShell's generic method binder ("Argument types do not match").
        $rank = @{}
        $n = 0
        foreach ($name in @($t.Config.UI.CategoryOrder)) { $rank["$name"] = $n; $n++ }
        while ($true) {
            if ($script:TbRebootOnExit) { break }   # set by Domain Join > Apply
            $cats = @($t.Actions | Select-Object -ExpandProperty Category -Unique |
                    Sort-Object -Property @(@{ Expression = { if ($rank.ContainsKey($_)) { $rank[$_] } else { 999 } } }, @{ Expression = { "$_" } }))
            $items = @()
            if ($t.ADAvailable) {
                $items += New-TbItem 'Find AD user...' 'quickuser'
                $items += New-TbItem 'Find AD group...' 'quickgroup'
                $items += New-TbItem 'Browse AD (OU tree)...' 'browse'
            }
            foreach ($c in $cats) {
                $n = @($t.Actions | Where-Object { $_.Category -eq $c }).Count
                $items += New-TbItem ('{0}  ({1})' -f $c, $n) "cat:$c"
            }
            $items += New-TbItem 'Search all actions' 'search'
            $items += New-TbItem 'Quit (cleans up)' 'quit'

            $sel = Show-TbMenu -Title 'Main menu' -Items $items
            if (-not $sel -or $sel.Value -eq 'quit') {
                $quit = $false
                try { $quit = Read-TbConfirm 'Exit AdminToolbox?' -DefaultYes } catch { $quit = $false }
                if ($quit) { break } else { continue }
            }
            if ($sel.Value -eq 'quickuser') {
                Write-TbTitle 'Find AD user'
                Invoke-TbSafely -Name 'Find user' -ScriptBlock { Show-TbADUserWorkspace }
            }
            elseif ($sel.Value -eq 'browse') {
                Write-TbTitle 'Browse AD'
                Invoke-TbSafely -Name 'Browse AD' -ScriptBlock { Show-TbADBrowser }
            }
            elseif ($sel.Value -eq 'quickgroup') {
                Write-TbTitle 'Find AD group'
                Invoke-TbSafely -Name 'Find group' -ScriptBlock { Show-TbADGroupWorkspace }
            }
            elseif ($sel.Value -eq 'search') {
                $all = @($t.Actions | Sort-Object Category, Order, Name)
                $a = Show-TbMenu -Title 'All actions (type to filter)' -Items $all -LabelScript { param($x) '{0} > {1}   {2}' -f $x.Category, $x.Name, $x.Description }
                if ($a) { Invoke-TbAction $a }
            }
            elseif ($sel.Value -like 'cat:*') {
                Show-TbCategory ($sel.Value.Substring(4))
            }
        }
    }
    finally {
        Complete-TbSession
    }
}

# Runs on exit: deal with exports, clear clipboard, drop remote sessions.
function Complete-TbSession {
    $t = $script:Tb
    try {
        $exports = @()
        if (Test-Path -LiteralPath $t.ExportPath) { $exports = @(Get-ChildItem -LiteralPath $t.ExportPath -File) }
        if ($exports.Count -gt 0) {
            Write-Host ''
            Write-TbWarn "$($exports.Count) export file(s) in this session's temp folder will be deleted:"
            $exports | ForEach-Object { Write-Host "   $($_.Name)" }
            $dest = Expand-TbPath $t.Config.CentralExportPath
            if ($dest) {
                $ans = Read-Host "Move them to $dest first? (Y/n)"
                if ($ans -notmatch '^(n|no)$') {
                    if (-not (Test-Path -LiteralPath $dest)) { $null = New-Item -ItemType Directory -Path $dest -Force }
                    $exports | ForEach-Object { Move-Item -LiteralPath $_.FullName -Destination $dest -Force }
                    Write-TbOk "Moved to $dest"
                }
            }
            else {
                $ans = Read-Host 'Enter a folder/UNC path to keep them, or press Enter to delete'
                if ($ans) {
                    if (-not (Test-Path -LiteralPath $ans)) { $null = New-Item -ItemType Directory -Path $ans -Force }
                    $exports | ForEach-Object { Move-Item -LiteralPath $_.FullName -Destination $ans -Force }
                    Write-TbOk "Moved to $ans"
                }
            }
        }
    }
    catch { Write-TbWarn "Export handling failed: $($_.Exception.Message)" }

    if ($t.ClipboardUsed) {
        try { Set-Clipboard -Value ' ' -ErrorAction Stop } catch { try { ' ' | & "$env:SystemRoot\System32\clip.exe" } catch { } }
    }
    if (Get-Command Disconnect-TbExchange -ErrorAction SilentlyContinue) { Disconnect-TbExchange }
    if ($t.ADProxyModule) { Remove-TbImplicitModule $t.ADProxyModule; $t.ADProxyModule = $null }
    if ($t.ADSession) { Remove-PSSession $t.ADSession -ErrorAction SilentlyContinue; $t.ADSession = $null }
    Write-TbLog -Level Info -Action 'Session end'
    if ($script:TbRebootOnExit) {
        # Delayed so Launch.ps1 can delete the temp folder before Windows goes down.
        & shutdown.exe /r /t 15 /c 'AdminToolbox: restarting to finish the domain join' | Out-Null
        Write-TbWarn 'Restarting in 15 seconds (shutdown /a to cancel).'
    }
    # Imported without Launch.ps1: nobody else will remove the session folder, so do it here.
    if (-not $env:ADMINTOOLBOX_SESSIONDIR -and (Test-Path -LiteralPath $t.SessionDir)) {
        Remove-Item -LiteralPath $t.SessionDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
