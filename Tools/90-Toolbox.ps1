# Toolbox settings: target computer, credentials, AD connection, session info.

function Set-TbTarget {
    $cur = $script:Tb.Target
    $t = Read-TbInput -Prompt "Target computer ('localhost' for this machine)" -Default $cur -Mandatory
    if ($t -ne 'localhost' -and $t -ne '.' -and $t -ne $env:COMPUTERNAME) {
        Write-TbInfo "Checking WinRM on $t..."
        $p = @{ ComputerName = $t; ErrorAction = 'Stop' }
        if ($script:Tb.TargetCred) { $p.Credential = $script:Tb.TargetCred; $p.Authentication = 'Default' }
        try { $null = Test-WSMan @p; Write-TbOk 'WinRM reachable.' }
        catch {
            Write-TbWarn "WinRM test failed: $($_.Exception.Message)"
            if (-not (Read-TbConfirm 'Use this target anyway?')) { return }
        }
    }
    $script:Tb.Target = $t
    Write-TbOk "Target set to $t. Local Accounts / Network / System / Shares tools now run against it."
    Wait-TbKey
}

function Set-TbTargetCredential {
    if ($script:Tb.TargetCred -and (Read-TbConfirm "Clear the current target credential ($($script:Tb.TargetCred.UserName))?")) {
        $script:Tb.TargetCred = $null; Write-TbOk 'Cleared - using your own account.'; Wait-TbKey; return
    }
    $script:Tb.TargetCred = Get-Credential -Message 'Credential for remote computers (WinRM)'
    if ($script:Tb.TargetCred) { Write-TbOk "Using $($script:Tb.TargetCred.UserName) for remote computers (memory only)." }
    Wait-TbKey
}

function Set-TbADCredential {
    if ($script:Tb.ADCred -and (Read-TbConfirm "Clear the AD credential ($($script:Tb.ADCred.UserName))?")) {
        $script:Tb.ADCred = $null
    }
    else {
        $script:Tb.ADCred = Get-Credential -Message 'Credential for Active Directory changes (e.g. your admin account)'
    }
    Write-TbInfo 'Reconnecting AD...'
    Initialize-TbAD
    if ($script:Tb.ADAvailable) { Write-TbOk "Connected to $($script:Tb.ADDomain)." }
    Wait-TbKey
}

function Set-TbADServer {
    Assert-TbAD
    $ad = Get-TbADParams
    $ad.Remove('Server')
    $dcs = @(Get-ADDomainController @ad -Filter * | Sort-Object Site, HostName)
    $items = @([pscustomobject]@{ Label = '(automatic - nearest DC)'; Host = '' }) + @($dcs | ForEach-Object {
            $flags = @()
            if ($_.HostName -eq $script:Tb.ADPDC) { $flags += 'PDC' }
            if ($_.IsReadOnly) { $flags += 'RODC' }
            [pscustomobject]@{ Label = ('{0,-35} site: {1,-20} {2}' -f $_.HostName, $_.Site, ($flags -join ',')); Host = $_.HostName }
        })
    $pick = Show-TbMenu -Title 'Domain controller to use' -Items $items
    if (-not $pick) { return }
    $script:Tb.ADServer = $pick.Host
    Write-TbTitle 'Domain controller'
    Write-TbOk "Using $(if ($pick.Host) { $pick.Host } else { 'automatic DC selection' })."
    Wait-TbKey
}

function Show-TbSessionInfo {
    $t = $script:Tb
    $info = [pscustomobject]@{
        Version         = $t.Version
        ModuleFolder    = $t.Root
        SessionFolder   = $t.SessionDir
        ExportFolder    = $t.ExportPath
        CentralLog      = (Expand-TbPath $t.Config.Logging.CentralPath)
        CentralExports  = (Expand-TbPath $t.Config.CentralExportPath)
        PowerShell      = "$($PSVersionTable.PSVersion) ($($Host.Name))"
        ArrowKeyMenus   = (Test-TbRawKeys)
        Elevated        = (Test-TbElevated)
        Target          = $t.Target
        TargetCred      = $(if ($t.TargetCred) { $t.TargetCred.UserName } else { '(your account)' })
        ADMode          = $t.ADMode
        ADDomain        = $t.ADDomain
        ADServer        = $(if ($t.ADServer) { $t.ADServer } else { '(automatic)' })
        ADCred          = $(if ($t.ADCred) { $t.ADCred.UserName } else { '(your account)' })
        PDC             = $t.ADPDC
        ToolsLoaded     = $t.Actions.Count
    }
    Show-TbResult -Title 'Session info' -InputObject $info -List
}

function Show-TbLogView {
    $dir = Expand-TbPath $script:Tb.Config.Logging.CentralPath
    if (-not $dir) { $dir = Expand-TbPath $script:Tb.Config.Logging.LocalPath }
    if (-not $dir) { Write-TbWarn 'No log path configured (Logging.CentralPath in the config).'; Wait-TbKey; return }
    $file = Join-Path $dir ('Toolbox-{0:yyyy-MM}.csv' -f (Get-Date))
    if (-not (Test-Path -LiteralPath $file)) { Write-TbWarn "No log yet: $file"; Wait-TbKey; return }
    $mine = Read-TbConfirm 'Only show my entries?' -DefaultYes
    $rows = @(Import-Csv -LiteralPath $file)
    if ($mine) { $rows = @($rows | Where-Object { $_.Tech -eq "$env:USERDOMAIN\$env:USERNAME" }) }
    $rev = @()
    for ($i = $rows.Count - 1; $i -ge 0; $i--) { $rev += $rows[$i] }
    $rows = $rev
    Show-TbResult -Title "Toolbox log $(Split-Path $file -Leaf)" -InputObject $rows -ExportName 'toolbox-log'
}

function Switch-TbMenuMode {
    $script:Tb.SimpleMenus = -not $script:Tb.SimpleMenus
    $script:TbRawKeyCache = $null
    if ($script:Tb.SimpleMenus) { Write-TbOk 'Numbered menus on.' } else { Write-TbOk 'Arrow-key menus on (if the console supports them).' }
    Wait-TbKey
}

$c = 'Toolbox'
Register-TbAction -Category $c -Order 10 -Name 'Set target computer' -Description 'Run local/system tools against another PC' -Action { Set-TbTarget }
Register-TbAction -Category $c -Order 20 -Name 'Set / clear target credential' -Description 'Alternate account for WinRM' -Action { Set-TbTargetCredential }
Register-TbAction -Category $c -Order 30 -Name 'Set / clear AD credential' -Description 'e.g. your admin account for AD changes' -Action { Set-TbADCredential }
Register-TbAction -Category $c -Order 40 -Requires AD -Name 'Pick domain controller' -Description 'Pin all AD work to one DC' -Action { Set-TbADServer }
Register-TbAction -Category $c -Order 50 -Name 'Reconnect AD' -Description 'Re-detect RSAT / proxy' -Action { Initialize-TbAD; Show-TbSessionInfo }
Register-TbAction -Category $c -Order 60 -Name 'Session info' -Description 'Paths, versions, connection state' -Action { Show-TbSessionInfo }
Register-TbAction -Category $c -Order 70 -Name 'View change log' -Description 'This month (central log)' -Action { Show-TbLogView }
Register-TbAction -Category $c -Order 80 -Name 'Toggle numbered menus' -Description 'For consoles without arrow-key support' -Action { Switch-TbMenuMode }
