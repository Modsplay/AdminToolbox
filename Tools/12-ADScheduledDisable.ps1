# Schedule AD account disables for a future date/time (leavers, contractors, last day at 5pm...).
#
# Two ways:
#   1. Account expiration (recommended): sets accountExpires to the exact time. AD itself refuses logons
#      from that moment - nothing has to be running. The account shows as "expired" rather than "disabled".
#   2. Scheduled task on a domain controller: a one-time task running as SYSTEM on the DC calls
#      Disable-ADAccount at that time (optionally stamps the description and resets the password). If the DC
#      is down at that moment the task runs as soon as it is back. The task removes itself 30 days later,
#      so its result can still be checked under "Scheduled disables".
# "Scheduled disables" lists both kinds (future expirations + tasks on every DC) and can cancel them.

$script:TbDisableTaskPrefix = 'AdminToolbox - Disable '

# ---------------------------------------------------------------- remote scriptblocks (run on the DC)

$script:TbSbRegisterDisableTask = {
    param([string]$TaskName, [string]$WhenUtc, [string]$EncodedCommand, [string]$Description)
    $when = [datetime]::Parse($WhenUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime()
    $ps = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $action = New-ScheduledTaskAction -Execute $ps -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $EncodedCommand"
    $trigger = New-ScheduledTaskTrigger -Once -At $when
    $trigger.EndBoundary = $when.AddDays(7).ToString('s')
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -DeleteExpiredTaskAfter (New-TimeSpan -Days 30) -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description $Description -Force | Out-Null
    [pscustomobject]@{ Server = $env:COMPUTERNAME; Task = $TaskName; RunsAt = $when.ToString('yyyy-MM-dd HH:mm') }
}

$script:TbSbListDisableTasks = {
    param([string]$Prefix)
    foreach ($t in @(Get-ScheduledTask -TaskName "$Prefix*" -ErrorAction SilentlyContinue)) {
        $i = Get-ScheduledTaskInfo -InputObject $t -ErrorAction SilentlyContinue
        $code = [int64]$i.LastTaskResult
        $last = "code $code"
        if ($code -eq 267011) { $last = 'not run yet' }
        elseif ($code -eq 0) { $last = 'OK - disabled' }
        elseif ($code -eq 1) { $last = 'FAILED (check the account / DC permissions)' }
        elseif ($code -eq 267009) { $last = 'running' }
        [pscustomobject]@{
            Server = $env:COMPUTERNAME; Task = $t.TaskName; User = $t.TaskName.Substring($Prefix.Length)
            RunsAt = $i.NextRunTime; LastRun = $i.LastRunTime; Result = $last; Description = "$($t.Description)"
        }
    }
}

$script:TbSbRemoveDisableTasks = {
    param([string[]]$Names)
    foreach ($n in $Names) {
        try { Unregister-ScheduledTask -TaskName $n -Confirm:$false -ErrorAction Stop; [pscustomobject]@{ Server = $env:COMPUTERNAME; Task = $n; Result = 'Cancelled' } }
        catch { [pscustomobject]@{ Server = $env:COMPUTERNAME; Task = $n; Result = "FAILED: $($_.Exception.Message)" } }
    }
}

# ---------------------------------------------------------------- helpers

# Like Invoke-TbOn, but uses the AD credential (creating tasks on a DC needs admin rights there).
function Invoke-TbOnDC {
    param([string]$Server, [scriptblock]$ScriptBlock, [object[]]$ArgumentList = @())
    if ($Server -eq $env:COMPUTERNAME -or $Server -like "$env:COMPUTERNAME.*") { return (& $ScriptBlock @ArgumentList) }
    $p = @{ ComputerName = $Server; ScriptBlock = $ScriptBlock; ArgumentList = $ArgumentList; ErrorAction = 'Stop' }
    if ($script:Tb.ADCred) { $p.Credential = $script:Tb.ADCred } elseif ($script:Tb.TargetCred) { $p.Credential = $script:Tb.TargetCred }
    return (Invoke-Command @p | Select-Object -Property * -ExcludeProperty PSComputerName, RunspaceId, PSShowComputerName)
}

function ConvertTo-TbPsLiteral([string]$Text) { return "'" + ($Text -replace "'", "''") + "'" }

# Builds the script the DC task runs, returned as an -EncodedCommand string. Exit 0 = disabled, 1 = failed.
function New-TbDisableTaskCommand {
    param([string]$Guid, [bool]$Stamp, [bool]$ResetPassword, [string]$Reason)
    $tech = "$env:USERDOMAIN\$env:USERNAME"
    $note = " by scheduled task (set by $tech)"
    if ($Reason) { $note += ": $Reason" }
    $lines = @(
        '$ErrorActionPreference = ''Stop'''
        'try {'
        '    Import-Module ActiveDirectory'
        "    `$u = Get-ADUser -Identity $(ConvertTo-TbPsLiteral $Guid) -Properties Description"
        '    Disable-ADAccount -Identity $u'
    )
    if ($ResetPassword) {
        $lines += '    $b = New-Object byte[] 24; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)'
        $lines += '    Set-ADAccountPassword -Identity $u -Reset -NewPassword (ConvertTo-SecureString ([Convert]::ToBase64String($b) + ''aA1!'') -AsPlainText -Force)'
    }
    if ($Stamp) {
        $lines += "    `$d = 'Disabled ' + (Get-Date -Format 'yyyy-MM-dd HH:mm') + $(ConvertTo-TbPsLiteral $note)"
        $lines += '    if ($u.Description) { $d += '' | was: '' + $u.Description }'
        $lines += '    if ($d.Length -gt 1024) { $d = $d.Substring(0, 1024) }'
        $lines += '    Set-ADUser -Identity $u -Description $d'
    }
    $lines += '    exit 0'
    $lines += '} catch { exit 1 }'
    return [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes(($lines -join "`n")))
}

function Read-TbFutureDateTime([string]$Prompt, [string]$Default) {
    while ($true) {
        $v = Read-TbInput -Prompt $Prompt -Default $Default -Mandatory
        $d = [datetime]::MinValue
        $formats = [string[]]@('yyyy-MM-dd HH:mm', 'yyyy-MM-dd H:mm', 'yyyy-MM-ddTHH:mm')
        if (-not [datetime]::TryParseExact($v, $formats, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeLocal, [ref]$d)) {
            Write-TbWarn 'Use yyyy-MM-dd HH:mm (24-hour), e.g. 2026-12-31 17:00.'
            continue
        }
        if ($d -le (Get-Date)) { Write-TbWarn 'That time is already past.'; continue }
        return $d
    }
}

function Select-TbTaskDC {
    $ad = Get-TbADParams
    $ad.Remove('Server')
    $dcs = @(Get-ADDomainController @ad -Filter * | Where-Object { -not $_.IsReadOnly } | Sort-Object HostName)
    $default = $script:Tb.ADPDC
    if ($script:Tb.ADServer) { $default = $script:Tb.ADServer }
    if ($dcs.Count -le 1) { if ($dcs.Count -eq 1) { return "$($dcs[0].HostName)" } else { return $default } }
    if (Read-TbConfirm "Create the task on $default ?" -DefaultYes) { return $default }
    $p = Show-TbMenu -Title 'Domain controller to hold the task' -Items $dcs -LabelScript { param($x) '{0,-35} site: {1}' -f $x.HostName, $x.Site }
    if (-not $p) { Stop-TbCancelled }
    return "$($p.HostName)"
}

# ---------------------------------------------------------------- actions

function Set-TbScheduledDisable {
    param([object[]]$Users)
    Assert-TbAD
    $ad = Get-TbADParams
    if (-not $Users) { $Users = @(Find-TbADUser -Multi -Prompt 'Which user(s) to disable later? (search; * ok)' | Where-Object { $_ }) }
    $Users = @($Users | Where-Object { $_ })
    if ($Users.Count -eq 0) { return }
    Write-TbTitle 'Schedule account disable'
    $Users | ForEach-Object { Write-Host "   $(Format-TbUserLabel $_)" }
    $when = Read-TbFutureDateTime -Prompt 'Disable at (yyyy-MM-dd HH:mm, your local time)' -Default ((Get-Date).AddDays(1).ToString('yyyy-MM-dd') + ' 17:00')

    $method = Read-TbChoice -Title "How should the account(s) be disabled at $($when.ToString('yyyy-MM-dd HH:mm'))?" -Choices @(
        'Account expiration (recommended - built into AD, nothing has to run)',
        'Scheduled task on a domain controller (account shows as Disabled; can stamp description / reset password)')
    Write-TbTitle 'Schedule account disable'
    $rows = New-Object System.Collections.ArrayList

    if ($method -like 'Account expiration*') {
        Write-TbInfo 'From that moment AD refuses new logons for the account. Sessions already open carry on until they next'
        Write-TbInfo 'authenticate (lock/unlock, reconnect, Kerberos ticket renewal). Run the offboarding later to fully disable.'
        $existing = @($Users | ForEach-Object { Get-ADUser @ad -Identity $_.ObjectGUID -Properties AccountExpirationDate } | Where-Object { $_.AccountExpirationDate })
        foreach ($e in $existing) { Write-TbWarn "$($e.SamAccountName) already expires $(Format-TbDate $e.AccountExpirationDate) - it will be replaced." }
        if (-not (Read-TbConfirm "Set $($Users.Count) account(s) to expire at $($when.ToString('yyyy-MM-dd HH:mm'))?" -DefaultYes)) { return }
        foreach ($u in $Users) {
            try {
                Set-ADAccountExpiration @ad -Identity $u.ObjectGUID -DateTime $when -ErrorAction Stop
                Write-TbLog -Action 'Schedule disable (expiration)' -Target $u.SamAccountName -Detail $when.ToString('yyyy-MM-dd HH:mm')
                [void]$rows.Add([pscustomobject]@{ User = $u.SamAccountName; Method = 'Account expiration'; When = $when.ToString('yyyy-MM-dd HH:mm'); Result = 'Set' })
            }
            catch { [void]$rows.Add([pscustomobject]@{ User = $u.SamAccountName; Method = 'Account expiration'; When = ''; Result = "FAILED: $($_.Exception.Message)" }) }
        }
    }
    else {
        $dc = Select-TbTaskDC
        Write-TbTitle 'Schedule account disable'
        $reason = Read-TbInput -Prompt "Reason / ticket # for the description ('-' for none)"
        $stamp = Read-TbConfirm 'Stamp the description with date / reason when it runs?' -DefaultYes
        $reset = Read-TbConfirm 'Also reset the password to a random value when it runs?'
        Write-TbInfo "The task runs as SYSTEM on $dc. If the DC is down at that time it runs as soon as it is back."
        if (-not (Read-TbConfirm "Create $($Users.Count) disable task(s) on $dc for $($when.ToString('yyyy-MM-dd HH:mm'))?" -DefaultYes)) { return }
        $whenUtc = $when.ToUniversalTime().ToString('o')
        foreach ($u in $Users) {
            $task = $script:TbDisableTaskPrefix + $u.SamAccountName
            try {
                $cmd = New-TbDisableTaskCommand -Guid "$($u.ObjectGUID)" -Stamp $stamp -ResetPassword $reset -Reason $reason
                $desc = "Created by AdminToolbox ($env:USERDOMAIN\$env:USERNAME). Disable $($u.SamAccountName) at $($when.ToString('yyyy-MM-dd HH:mm')) (tech local time)."
                if ($reason) { $desc += " Reason: $reason" }
                $r = Invoke-TbOnDC -Server $dc -ScriptBlock $script:TbSbRegisterDisableTask -ArgumentList @($task, $whenUtc, $cmd, $desc)
                Write-TbLog -Action 'Schedule disable (DC task)' -Target $u.SamAccountName -Detail "$dc at $($r.RunsAt) (DC time) stamp=$stamp reset=$reset $reason"
                [void]$rows.Add([pscustomobject]@{ User = $u.SamAccountName; Method = "Task on $($r.Server)"; When = "$($r.RunsAt) (DC time)"; Result = 'Scheduled' })
            }
            catch { [void]$rows.Add([pscustomobject]@{ User = $u.SamAccountName; Method = "Task on $dc"; When = ''; Result = "FAILED: $($_.Exception.Message)" }) }
        }
    }
    Show-TbResult -Title 'Scheduled disables' -InputObject $rows.ToArray() -ExportName 'scheduled-disable'
}

function Show-TbScheduledDisables {
    Assert-TbAD
    $ad = Get-TbADSearchParams
    $rows = New-Object System.Collections.ArrayList

    Write-TbInfo 'Accounts with a future expiration...'
    $now = (Get-Date).ToFileTimeUtc()
    $filter = "(&(objectCategory=person)(objectClass=user)(accountExpires>=$now)(!(accountExpires=9223372036854775807)))"
    foreach ($u in @(Get-ADUser @ad -LDAPFilter $filter -Properties AccountExpirationDate, DisplayName, Enabled)) {
        $st = 'pending'
        if (-not $u.Enabled) { $st = 'pending (already disabled)' }
        [void]$rows.Add([pscustomobject]@{
                Kind = 'Expiration'; User = $u.SamAccountName; Name = $u.DisplayName; When = $u.AccountExpirationDate
                Where = 'AD'; Status = $st; Ref = "$($u.ObjectGUID)"
            })
    }

    $adp = Get-TbADParams
    $adp.Remove('Server')
    foreach ($dc in @(Get-ADDomainController @adp -Filter * | Where-Object { -not $_.IsReadOnly } | Sort-Object HostName)) {
        Write-TbInfo "Disable tasks on $($dc.HostName)..."
        try {
            foreach ($t in @(Invoke-TbOnDC -Server "$($dc.HostName)" -ScriptBlock $script:TbSbListDisableTasks -ArgumentList @($script:TbDisableTaskPrefix))) {
                $when = $t.RunsAt
                if (-not $when) { $when = $t.LastRun }
                [void]$rows.Add([pscustomobject]@{ Kind = 'DC task'; User = $t.User; Name = ''; When = $when; Where = "$($dc.HostName)"; Status = $t.Result; Ref = $t.Task })
            }
        }
        catch { Write-TbWarn "$($dc.HostName): $($_.Exception.Message)" }
    }

    $all = @($rows.ToArray() | Sort-Object When)
    Show-TbResult -Title 'Scheduled disables (expirations + DC tasks)' -InputObject ($all | Select-Object Kind, User, Name, When, Where, Status) -ExportName 'scheduled-disables'
    $cancellable = @($all | Where-Object { $_.Kind -eq 'Expiration' -or $_.Status -eq 'not run yet' })
    if ($cancellable.Count -eq 0) { return }
    Write-TbTitle 'Scheduled disables'
    if (-not (Read-TbConfirm 'Cancel any of these?')) { return }
    $pick = @(Show-TbMenu -Title 'Cancel which? (Space to check)' -Items $cancellable -MultiSelect -LabelScript {
            param($x) '{0,-11} {1,-22} {2,-17} {3}' -f $x.Kind, $x.User, (Format-TbDate $x.When), $x.Where
        } | Where-Object { $_ })
    if ($pick.Count -eq 0) { return }
    Write-TbTitle 'Cancel scheduled disables'
    if (@($pick | Where-Object { $_.Kind -eq 'Expiration' }).Count) {
        Write-TbWarn 'Cancelling an expiration clears the account expiration entirely (including a contract end date set some other way).'
    }
    if (-not (Read-TbConfirm "Cancel $($pick.Count) scheduled disable(s)?")) { return }
    $out = New-Object System.Collections.ArrayList
    foreach ($x in @($pick | Where-Object { $_.Kind -eq 'Expiration' })) {
        try {
            $adw = Get-TbADParams
            Clear-ADAccountExpiration @adw -Identity $x.Ref -ErrorAction Stop
            Write-TbLog -Action 'Cancel scheduled disable (expiration)' -Target $x.User
            [void]$out.Add([pscustomobject]@{ User = $x.User; Where = 'AD'; Result = 'Expiration cleared' })
        }
        catch { [void]$out.Add([pscustomobject]@{ User = $x.User; Where = 'AD'; Result = "FAILED: $($_.Exception.Message)" }) }
    }
    foreach ($grp in @($pick | Where-Object { $_.Kind -eq 'DC task' } | Group-Object Where)) {
        try {
            $res = @(Invoke-TbOnDC -Server $grp.Name -ScriptBlock $script:TbSbRemoveDisableTasks -ArgumentList @(, [string[]]@($grp.Group | ForEach-Object { $_.Ref })))
            foreach ($r in $res) {
                Write-TbLog -Action 'Cancel scheduled disable (DC task)' -Target $r.Task -Detail "$($grp.Name) $($r.Result)"
                [void]$out.Add([pscustomobject]@{ User = $r.Task.Substring($script:TbDisableTaskPrefix.Length); Where = $grp.Name; Result = $r.Result })
            }
        }
        catch { [void]$out.Add([pscustomobject]@{ User = '(tasks)'; Where = $grp.Name; Result = "FAILED: $($_.Exception.Message)" }) }
    }
    Show-TbResult -Title 'Cancelled' -InputObject $out.ToArray()
}

$c = 'AD Users'
Register-TbAction -Category $c -Order 35 -Requires AD -Name 'Schedule account disable' -Description 'Disable one or more users at a future date/time' -Action { Set-TbScheduledDisable }
Register-TbAction -Category $c -Order 36 -Requires AD -Name 'Scheduled disables' -Description 'View / cancel pending expirations and DC disable tasks' -Action { Show-TbScheduledDisables }
