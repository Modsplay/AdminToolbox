# Schedule (or cancel) a shutdown / restart on one or more computers, with a warning countdown for users.
# Based on the "Datto - Scheduled Shutdown" RMM component:
#   - If the shutdown is close enough to start the warning now, shutdown.exe is called directly with a countdown.
#   - Otherwise a one-time SYSTEM scheduled task starts the countdown at the right time. If the device is off
#     at that time the task does NOT run later (no surprise shutdowns), and the task deletes itself a day after.
#   - Scheduling again replaces any earlier schedule. Cancel removes the task and aborts any countdown.
# Times are the DEVICE's local time, worked out on the device.

$script:TbShutdownTaskName = 'AdminToolbox - Scheduled Shutdown'
# Cancel / status also look at the task the Datto RMM component creates, so either can be managed here.
$script:TbShutdownTaskNames = @('AdminToolbox - Scheduled Shutdown', 'Datto - Scheduled Shutdown')

# ---------------------------------------------------------------- remote scriptblocks (self-contained)

$script:TbSbScheduleShutdown = {
    param([string]$Action, [string]$ShutdownTime, [int]$DelayMinutes, [int]$WarningMinutes, [string]$Message, [bool]$Force,
        [string]$TaskName, [string[]]$AllTaskNames)
    $now = Get-Date
    $result = [pscustomobject]@{ Computer = $env:COMPUTERNAME; Result = ''; When = ''; Detail = '' }
    try {
        foreach ($n in $AllTaskNames) {
            if (Get-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $n -Confirm:$false }
        }
        & shutdown.exe /a 2>$null | Out-Null    # clear any earlier countdown so the new one is the only one

        if ($Action -eq 'Restart') { $modeSwitch = '/r'; $verb = 'Restart' } else { $modeSwitch = '/s'; $verb = 'Shutdown' }

        if ($ShutdownTime) {
            $formats = [string[]]@('HH:mm', 'H:mm', 'HH:mm:ss', 'yyyy-MM-dd HH:mm', 'yyyy-MM-dd H:mm', 'yyyy-MM-dd HH:mm:ss', 'yyyy-MM-ddTHH:mm', 'yyyy-MM-ddTHH:mm:ss')
            $parsed = [datetime]::MinValue
            if (-not [datetime]::TryParseExact($ShutdownTime, $formats, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeLocal, [ref]$parsed)) {
                throw "Could not read the time '$ShutdownTime' (use HH:mm or yyyy-MM-dd HH:mm, 24-hour)."
            }
            if ($ShutdownTime -notmatch '\d{4}-\d{2}-\d{2}') {
                $target = $now.Date.Add($parsed.TimeOfDay)
                if ($target -le $now) { $target = $target.AddDays(1) }
            }
            else {
                $target = $parsed
                if ($target -le $now) { throw "$($target.ToString('yyyy-MM-dd HH:mm')) is in the past (device time is $($now.ToString('yyyy-MM-dd HH:mm')))." }
            }
        }
        else { $target = $now.AddMinutes($DelayMinutes) }

        # shutdown.exe comment limit is 512 characters; keep the quoted argument intact
        $Message = ($Message -replace '"', "'")
        if ($Message.Length -gt 500) { $Message = $Message.Substring(0, 500) }
        $warnSeconds = $WarningMinutes * 60
        $forceSwitch = ''
        if ($Force) { $forceSwitch = ' /f' }
        $secondsUntil = [int][math]::Ceiling(($target - $now).TotalSeconds)
        if ($secondsUntil -lt 0) { $secondsUntil = 0 }
        $result.When = $target.ToString('yyyy-MM-dd HH:mm:ss')

        if ($secondsUntil -le ($warnSeconds + 60)) {
            # Close enough: start the countdown now
            $shutdownArgs = "$modeSwitch /t $secondsUntil /d p:0:0$forceSwitch /c `"$Message`""
            $p = Start-Process -FilePath "$env:SystemRoot\System32\shutdown.exe" -ArgumentList $shutdownArgs -NoNewWindow -Wait -PassThru
            if ($p.ExitCode -ne 0) { throw "shutdown.exe returned exit code $($p.ExitCode)" }
            $result.Result = "$verb countdown started"
            $result.Detail = "in $secondsUntil seconds"
        }
        else {
            # Later: one-time SYSTEM task that starts the countdown
            $startAt = $target.AddSeconds(-$warnSeconds)
            $shutdownArgs = "$modeSwitch /t $warnSeconds /d p:0:0$forceSwitch /c `"$Message`""
            $taskAction = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\shutdown.exe" -Argument $shutdownArgs
            $trigger = New-ScheduledTaskTrigger -Once -At $startAt
            $trigger.EndBoundary = $startAt.AddMinutes(30).ToString('s')
            $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
            $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                -DeleteExpiredTaskAfter (New-TimeSpan -Days 1) -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
            Register-ScheduledTask -TaskName $TaskName -Action $taskAction -Trigger $trigger -Principal $principal -Settings $settings `
                -Description "Created by AdminToolbox ($env:USERNAME). $verb at $($target.ToString('yyyy-MM-dd HH:mm'))." -Force | Out-Null
            $result.Result = "$verb scheduled"
            if ($warnSeconds -gt 0) { $result.Detail = "$WarningMinutes-minute warning from $($startAt.ToString('HH:mm'))" } else { $result.Detail = 'no warning' }
        }
    }
    catch {
        $result.Result = 'FAILED'
        $result.Detail = $_.Exception.Message
    }
    $result
}

$script:TbSbCancelShutdown = {
    param([string[]]$AllTaskNames)
    $removed = @()
    foreach ($n in $AllTaskNames) {
        if (Get-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $n -Confirm:$false
            $removed += $n
        }
    }
    & shutdown.exe /a 2>$null | Out-Null
    $aborted = ($LASTEXITCODE -eq 0)
    $detail = @()
    if ($removed.Count) { $detail += "removed task: $($removed -join ', ')" }
    if ($aborted) { $detail += 'aborted a running countdown' }
    if (-not $detail) { $detail += 'nothing was scheduled' }
    [pscustomobject]@{ Computer = $env:COMPUTERNAME; Result = 'Cancelled'; When = ''; Detail = ($detail -join '; ') }
}

$script:TbSbShutdownStatus = {
    param([string[]]$AllTaskNames)
    $found = $false
    foreach ($n in $AllTaskNames) {
        $t = Get-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue
        if (-not $t) { continue }
        $found = $true
        $i = Get-ScheduledTaskInfo -TaskName $n -ErrorAction SilentlyContinue
        $act = @($t.Actions)[0]
        $kind = 'Shutdown'
        if ("$($act.Arguments)" -match '(^|\s)/r(\s|$)') { $kind = 'Restart' }
        [pscustomobject]@{
            Computer = $env:COMPUTERNAME; Task = $n; Type = $kind; State = "$($t.State)"
            WarningStarts = $i.NextRunTime; Description = "$($t.Description)"
        }
    }
    if (-not $found) {
        [pscustomobject]@{ Computer = $env:COMPUTERNAME; Task = '(none)'; Type = ''; State = ''; WarningStarts = $null; Description = 'No scheduled shutdown task. (A countdown already running cannot be listed - use Cancel to abort it.)' }
    }
}

# ---------------------------------------------------------------- helpers

function Read-TbComputerList {
    $default = Get-TbTargetName
    $raw = Read-TbInput -Prompt 'Computer(s) - comma separated' -Default $default -Mandatory
    $list = @($raw -split '[,;\s]+' | Where-Object { $_ } | ForEach-Object { $_.Trim() } | Select-Object -Unique)
    if ($script:Tb.ADAvailable -and (Read-TbConfirm 'Add computers from an AD OU / name search as well?')) {
        $ad = Get-TbADParams
        $how = Read-TbChoice -Title 'Add computers' -Choices @('Every computer in an OU', 'Search by name (wildcards ok)')
        Write-TbTitle 'Scheduled shutdown / restart'
        $found = @()
        if ($how -like 'Every*') {
            $ou = Select-TbADOU -Title 'Computers in which OU?'
            if ($ou) { $found = @(Get-ADComputer @ad -SearchBase $ou -Filter 'Enabled -eq $true' | Sort-Object Name) }
        }
        else {
            $s = Read-TbInput -Prompt 'Computer name' -Mandatory
            $found = @(Get-ADComputer @ad -LDAPFilter "(name=$((ConvertTo-TbLdapValue $s) -replace '\\2a','*'))" | Sort-Object Name)
        }
        if ($found.Count) {
            $pick = @(Show-TbMenu -Title "Computers ($($found.Count)) - uncheck any to skip" -Items $found -MultiSelect -PreSelectAll -LabelScript { param($x) "$($x.Name)   $($x.DistinguishedName)" } | Where-Object { $_ })
            $list = @($list + @($pick | ForEach-Object { "$($_.Name)" }) | Select-Object -Unique)
        }
        Write-TbTitle 'Scheduled shutdown / restart'
    }
    return $list
}

function Invoke-TbOnEach {
    param([string[]]$Computers, [scriptblock]$ScriptBlock, [object[]]$ArgumentList)
    foreach ($pc in $Computers) {
        Write-TbInfo "$pc ..."
        try { Invoke-TbOn -Computer $pc -ScriptBlock $ScriptBlock -ArgumentList $ArgumentList }
        catch { [pscustomobject]@{ Computer = $pc; Result = 'FAILED'; When = ''; Detail = "Could not reach it: $($_.Exception.Message)" } }
    }
}

# ---------------------------------------------------------------- actions

function Set-TbScheduledShutdown {
    $action = Read-TbChoice -Title 'Scheduled shutdown / restart' -Choices @('Restart', 'Shutdown')
    Write-TbTitle "Scheduled $($action.ToLower())"
    $when = Read-TbChoice -Title "When should the $($action.ToLower()) happen? (device local time)" -Choices @(
        'In a number of minutes', 'Today at a time (tomorrow if already past)', 'On a specific date and time')
    Write-TbTitle "Scheduled $($action.ToLower())"
    $time = ''
    $delay = 0
    switch -Wildcard ($when) {
        'In a number*' { $delay = [int](Read-TbInput -Prompt 'Minutes from now' -Default '0' -Validate { param($v) $v -match '^\d+$' } -ValidateMessage 'Whole number of minutes.') }
        'Today*' { $time = Read-TbInput -Prompt 'Time (24-hour HH:mm, e.g. 22:00)' -Mandatory -Validate { param($v) $v -match '^\d{1,2}:\d{2}(:\d{2})?$' } -ValidateMessage 'Use HH:mm, e.g. 22:00.' }
        default { $time = Read-TbInput -Prompt 'Date and time (yyyy-MM-dd HH:mm)' -Default ((Get-Date).AddDays(1).ToString('yyyy-MM-dd') + ' 22:00') -Mandatory -Validate { param($v) $v -match '^\d{4}-\d{2}-\d{2}[ T]\d{1,2}:\d{2}(:\d{2})?$' } -ValidateMessage 'Use yyyy-MM-dd HH:mm.' }
    }
    $warn = [int](Read-TbInput -Prompt 'Warning countdown for logged-on users, in minutes (0 = none)' -Default '5' -Validate { param($v) $v -match '^\d+$' -and [int]$v -le 600 } -ValidateMessage '0 to 600.')
    $defMsg = "This computer will $($action.ToLower()) for scheduled maintenance. Please save your work."
    $msg = $defMsg
    if ($warn -gt 0) { $msg = Read-TbInput -Prompt 'Message users see' -Default $defMsg -Mandatory }
    $force = Read-TbConfirm 'Force-close apps that block it (unsaved work is lost)?' -DefaultYes
    $computers = @(Read-TbComputerList)
    if ($computers.Count -eq 0) { return }

    Write-TbTitle "Scheduled $($action.ToLower()) - review"
    $whenText = "in $delay minute(s)"
    if ($time) { $whenText = "at $time (each device's local time)" }
    Write-Host "   Action:    $action"
    Write-Host "   When:      $whenText"
    $warnText = "$warn minute(s)"
    if ($warn -gt 0) { $warnText += " - '$msg'" }
    Write-Host "   Warning:   $warnText"
    Write-Host "   Force:     $force"
    Write-Host "   Computers: $($computers -join ', ')"
    if ($computers | Where-Object { $_ -eq $env:COMPUTERNAME -or $_ -eq 'localhost' -or $_ -eq '.' }) {
        Write-TbWarn "That includes THIS machine ($env:COMPUTERNAME) - your session ends when it fires."
    }
    Write-TbInfo 'Any earlier schedule on these computers is replaced. If a device is off at that time, it does not run later.'
    if (-not (Read-TbConfirm "Schedule the $($action.ToLower()) on $($computers.Count) computer(s)?")) { return }

    $res = @(Invoke-TbOnEach -Computers $computers -ScriptBlock $script:TbSbScheduleShutdown -ArgumentList @(
            $action, $time, $delay, $warn, $msg, [bool]$force, $script:TbShutdownTaskName, [string[]]$script:TbShutdownTaskNames))
    foreach ($r in $res) { Write-TbLog -Action "Schedule $action" -Target $r.Computer -Detail "$($r.Result) $($r.When) $($r.Detail)" }
    Show-TbResult -Title "Scheduled $($action.ToLower())" -InputObject ($res | Select-Object Computer, Result, When, Detail) -ExportName 'scheduled-shutdown'
}

function Stop-TbScheduledShutdown {
    $computers = @(Read-TbComputerList)
    if ($computers.Count -eq 0) { return }
    if (-not (Read-TbConfirm "Cancel scheduled shutdown/restart (and any running countdown) on $($computers.Count) computer(s)?" -DefaultYes)) { return }
    $res = @(Invoke-TbOnEach -Computers $computers -ScriptBlock $script:TbSbCancelShutdown -ArgumentList @(, [string[]]$script:TbShutdownTaskNames))
    foreach ($r in $res) { Write-TbLog -Action 'Cancel scheduled shutdown' -Target $r.Computer -Detail $r.Detail }
    Show-TbResult -Title 'Cancel scheduled shutdown / restart' -InputObject ($res | Select-Object Computer, Result, Detail) -ExportName 'cancel-shutdown'
}

function Show-TbScheduledShutdown {
    $computers = @(Read-TbComputerList)
    if ($computers.Count -eq 0) { return }
    $rows = @(foreach ($pc in $computers) {
            Write-TbInfo "$pc ..."
            try { Invoke-TbOn -Computer $pc -ScriptBlock $script:TbSbShutdownStatus -ArgumentList @(, [string[]]$script:TbShutdownTaskNames) }
            catch { [pscustomobject]@{ Computer = $pc; Task = 'ERROR'; Description = $_.Exception.Message } }
        })
    Show-TbResult -Title 'Scheduled shutdowns / restarts' -InputObject ($rows | Select-Object Computer, Task, Type, State, WarningStarts, Description) -ExportName 'shutdown-schedule'
}

$c = 'System'
Register-TbAction -Category $c -Order 80 -Name 'Schedule shutdown / restart' -Description 'With user warning; one or many PCs' -Action { Set-TbScheduledShutdown }
Register-TbAction -Category $c -Order 82 -Name 'Show scheduled shutdowns' -Description 'Pending shutdown/restart tasks' -Action { Show-TbScheduledShutdown }
Register-TbAction -Category $c -Order 84 -Name 'Cancel scheduled shutdown / restart' -Description 'Remove the task and abort a countdown' -Action { Stop-TbScheduledShutdown }
