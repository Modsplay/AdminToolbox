# Network & sessions: mapped drives (net use) and printers for every user profile, logged-on sessions,
# IP config, port test, DNS, SMB sessions / open files.

$script:TbSbMappedDrives = {
    param([bool]$IncludeOffline)
    $results = New-Object System.Collections.Generic.List[object]
    $resolve = {
        param($sid)
        try { ([System.Security.Principal.SecurityIdentifier]$sid).Translate([System.Security.Principal.NTAccount]).Value } catch { $sid }
    }
    $readHive = {
        param($root, $user, $state)
        $net = "Registry::$root\Network"
        if (Test-Path $net) {
            foreach ($k in Get-ChildItem $net -ErrorAction SilentlyContinue) {
                $p = Get-ItemProperty $k.PSPath
                $results.Add([pscustomobject]@{ User = $user; Kind = 'Drive'; Name = "$($k.PSChildName):"; Path = $p.RemotePath; Profile = $state })
            }
        }
        $prn = "Registry::$root\Printers\Connections"
        if (Test-Path $prn) {
            foreach ($k in Get-ChildItem $prn -ErrorAction SilentlyContinue) {
                $results.Add([pscustomobject]@{ User = $user; Kind = 'Printer'; Name = ($k.PSChildName -replace ',', '\'); Path = ''; Profile = $state })
            }
        }
    }
    $loaded = @(Get-ChildItem 'Registry::HKEY_USERS' | Where-Object { $_.PSChildName -match '^S-1-5-21-[\d-]+$' } | Select-Object -ExpandProperty PSChildName)
    foreach ($sid in $loaded) { & $readHive "HKEY_USERS\$sid" (& $resolve $sid) 'logged on' }

    if ($IncludeOffline) {
        $profiles = Get-CimInstance Win32_UserProfile | Where-Object { -not $_.Special -and -not $_.Loaded -and $_.SID -match '^S-1-5-21-' }
        foreach ($pr in $profiles) {
            $dat = Join-Path $pr.LocalPath 'NTUSER.DAT'
            if (-not (Test-Path -LiteralPath $dat)) { continue }
            $key = 'TB_' + $pr.SID.Split('-')[-1]
            $null = & reg.exe load "HKU\$key" "$dat" 2>&1
            if ($LASTEXITCODE -ne 0) { continue }
            try { & $readHive "HKEY_USERS\$key" (& $resolve $pr.SID) "offline ($(Split-Path $pr.LocalPath -Leaf))" }
            finally {
                [gc]::Collect(); [gc]::WaitForPendingFinalizers()
                $null = & reg.exe unload "HKU\$key" 2>&1
            }
        }
    }
    $results
}

function Show-TbMappedDrives {
    $off = Read-TbConfirm 'Also read profiles of users NOT logged on (temporarily loads their NTUSER.DAT)?'
    Write-TbInfo "Reading mapped drives and printers on $(Get-TbTargetName)..."
    $rows = Invoke-TbTarget -ArgumentList $off -ScriptBlock $script:TbSbMappedDrives
    Show-TbResult -Title "Mapped drives & printers on $(Get-TbTargetName) (persistent mappings)" -InputObject ($rows | Sort-Object User, Kind, Name) -ExportName "mapped-drives-$(Get-TbTargetName)"
}

function Show-TbMyNetUse {
    Write-TbInfo 'net use for the account running the toolbox (this session only):'
    $text = (& net.exe use 2>&1 | Out-String)
    Show-TbPager -Title 'net use (current session)' -Lines ($text -split "\r?\n")
}

function Get-TbSessions {
    $server = Get-TbTargetName
    $raw = @(& quser.exe ('/server:' + $server) 2>&1)
    $rows = foreach ($line in ($raw | Select-Object -Skip 1)) {
        $l = ("$line" -replace '^\s*>?', '').TrimEnd()
        if (-not $l) { continue }
        $parts = @($l -split '\s{2,}')
        if ($parts.Count -ge 6) {
            [pscustomobject]@{ User = $parts[0]; Session = $parts[1]; Id = $parts[2]; State = $parts[3]; Idle = $parts[4]; LogonTime = $parts[5] }
        }
        elseif ($parts.Count -eq 5) {
            [pscustomobject]@{ User = $parts[0]; Session = ''; Id = $parts[1]; State = $parts[2]; Idle = $parts[3]; LogonTime = $parts[4] }
        }
    }
    return $rows
}

function Show-TbSessionWorkspace {
    while ($true) {
        $s = @(Get-TbSessions)
        if ($s.Count -eq 0) { Write-TbWarn "No user sessions on $(Get-TbTargetName) (or quser access denied)."; Wait-TbKey; return }
        $pick = Show-TbMenu -Title "Sessions on $(Get-TbTargetName) - Enter for options" -Items $s -LabelScript { param($x) '{0,-22} {1,-14} id:{2,-4} {3,-7} idle:{4,-8} {5}' -f $x.User, $x.Session, $x.Id, $x.State, $x.Idle, $x.LogonTime }
        if (-not $pick) { return }
        $a = Show-TbMenu -Title "Session $($pick.Id) - $($pick.User)" -Items @(
            New-TbItem 'Log off this session' 'logoff'
            New-TbItem 'Send a message' 'msg'
        )
        if (-not $a) { continue }
        Write-TbTitle "Session $($pick.Id) - $($pick.User)"
        $sel = $pick
        $act = $a.Value
        $srvArg = '/server:' + (Get-TbTargetName)
        Invoke-TbSafely -Name 'Session' -ScriptBlock {
            if ($act -eq 'logoff') {
                if (Read-TbConfirm "Log off $($sel.User) (session $($sel.Id)) on $(Get-TbTargetName)? Unsaved work is lost.") {
                    & logoff.exe $sel.Id $srvArg
                    Write-TbLog -Action 'Logoff session' -Target "$(Get-TbTargetName)" -Detail "$($sel.User) id $($sel.Id)"
                    Write-TbOk 'Logoff sent.'
                    Wait-TbKey
                }
            }
            else {
                $text = Read-TbInput -Prompt 'Message' -Mandatory
                & msg.exe $sel.Id $srvArg $text
                Write-TbOk 'Sent.'
                Wait-TbKey
            }
        }
    }
}

function Show-TbIpConfig {
    $rows = Invoke-TbTarget -ScriptBlock {
        Get-NetIPConfiguration | Where-Object { $_.NetAdapter.Status -eq 'Up' } | ForEach-Object {
            [pscustomobject]@{
                Interface = $_.InterfaceAlias
                IPv4      = (($_.IPv4Address | ForEach-Object { "$($_.IPAddress)/$($_.PrefixLength)" }) -join ', ')
                Gateway   = (($_.IPv4DefaultGateway | ForEach-Object { $_.NextHop }) -join ', ')
                DNS       = (($_.DNSServer | Where-Object { $_.AddressFamily -eq 2 } | ForEach-Object { $_.ServerAddresses }) -join ', ')
                DHCP      = "$($_.NetIPv4Interface.Dhcp)"
                MAC       = $_.NetAdapter.MacAddress
                Speed     = $_.NetAdapter.LinkSpeed
            }
        }
    }
    Show-TbResult -Title "IP configuration on $(Get-TbTargetName)" -InputObject $rows -List
}

function Test-TbPort {
    $h = Read-TbInput -Prompt 'Host' -Default (Get-TbTargetName) -Mandatory
    $ports = Read-TbInput -Prompt 'Port(s), comma separated' -Default '445,3389,5985,135,80,443' -Mandatory
    Write-TbInfo "Testing from $env:COMPUTERNAME..."
    $rows = foreach ($p in ($ports -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^\d+$' })) {
        $client = New-Object System.Net.Sockets.TcpClient
        $ok = $false
        try {
            $iar = $client.BeginConnect($h, [int]$p, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne(1500) -and $client.Connected) { $ok = $true }
        }
        catch { }
        finally { $client.Close() }
        [pscustomobject]@{ Host = $h; Port = [int]$p; Open = $ok }
    }
    Show-TbResult -Title "Port test: $h" -InputObject $rows
}

function Resolve-TbDns {
    $n = Read-TbInput -Prompt 'Name or IP' -Mandatory
    $rows = @()
    try { $rows = Resolve-DnsName -Name $n -ErrorAction Stop | Select-Object Name, Type, TTL, IPAddress, NameHost, Strings }
    catch { $rows = @([pscustomobject]@{ Name = $n; Type = 'ERROR'; IPAddress = $_.Exception.Message }) }
    Show-TbResult -Title "DNS: $n" -InputObject $rows
}

function Show-TbSmbSessions {
    $rows = Invoke-TbTarget -ScriptBlock { Get-SmbSession | Select-Object ClientUserName, ClientComputerName, NumOpens, SecondsIdle, Dialect, SessionId }
    Show-TbResult -Title "SMB sessions on $(Get-TbTargetName) (who is connected to shares)" -InputObject $rows -ExportName 'smb-sessions'
}

function Show-TbOpenFiles {
    $filter = Read-TbInput -Prompt "Filter by path or user ('-' for all)"
    $files = @(Invoke-TbTarget -ArgumentList $filter -ScriptBlock {
            param($f)
            Get-SmbOpenFile | Where-Object { -not $f -or $_.Path -like "*$f*" -or $_.ClientUserName -like "*$f*" } |
                Select-Object Path, ClientUserName, ClientComputerName, FileId, SessionId
        })
    Show-TbResult -Title "Open files on $(Get-TbTargetName)" -InputObject $files -ExportName 'open-files'
    if ($files.Count -eq 0) { return }
    Write-TbTitle 'Open files'
    if (-not (Read-TbConfirm 'Close some of these files?')) { return }
    $pick = @(Show-TbMenu -Title 'Close which files? (Space to check)' -Items $files -MultiSelect -LabelScript { param($x) '{0,-20} {1}' -f $x.ClientUserName, $x.Path })
    $pick = @($pick | Where-Object { $_ })
    if ($pick.Count -eq 0) { return }
    Write-TbTitle 'Open files'
    if (-not (Read-TbConfirm "Force-close $($pick.Count) file(s)? Users may lose unsaved changes.")) { return }
    $ids = @($pick | ForEach-Object { $_.FileId })
    Invoke-TbTarget -ArgumentList (, $ids) -ScriptBlock { param($i) foreach ($x in $i) { Close-SmbOpenFile -FileId $x -Force } }
    Write-TbLog -Action 'Close open files' -Target (Get-TbTargetName) -Detail (($pick | ForEach-Object { $_.Path }) -join '; ')
    Write-TbOk 'Closed.'
    Wait-TbKey
}

function Clear-TbDnsCache {
    Invoke-TbTarget -ScriptBlock { Clear-DnsClientCache }
    Write-TbLog -Action 'Flush DNS' -Target (Get-TbTargetName)
    Write-TbOk "DNS cache cleared on $(Get-TbTargetName)."
    Wait-TbKey
}

$c = 'Network & Sessions'
Register-TbAction -Category $c -Order 10 -Name 'Mapped drives & printers (all users)' -Description 'net use for every profile on the target' -Action { Show-TbMappedDrives }
Register-TbAction -Category $c -Order 15 -Name 'net use (my session)' -Description 'Drives mapped for the account running this' -Action { Show-TbMyNetUse }
Register-TbAction -Category $c -Order 20 -Name 'Logged-on users' -Description 'quser; log off / message a session' -Action { Show-TbSessionWorkspace }
Register-TbAction -Category $c -Order 30 -Name 'IP configuration' -Description 'Addresses, gateway, DNS, MAC' -Action { Show-TbIpConfig }
Register-TbAction -Category $c -Order 40 -Name 'Test ports' -Description 'TCP connect test from this machine' -Action { Test-TbPort }
Register-TbAction -Category $c -Order 50 -Name 'DNS lookup' -Description 'Resolve-DnsName' -Action { Resolve-TbDns }
Register-TbAction -Category $c -Order 55 -Name 'Flush DNS cache' -Description 'On the target' -Action { Clear-TbDnsCache }
Register-TbAction -Category $c -Order 60 -Name 'SMB sessions' -Description 'Who is connected to shares on the target' -Action { Show-TbSmbSessions }
Register-TbAction -Category $c -Order 70 -Name 'Open files' -Description 'Find and force-close locked files' -Action { Show-TbOpenFiles }
