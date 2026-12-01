# System tools for the target computer: summary, software, services, events, reboot, GPO.

function Show-TbSystemSummary {
    $info = Invoke-TbTarget -ScriptBlock {
        $os = Get-CimInstance Win32_OperatingSystem
        $cs = Get-CimInstance Win32_ComputerSystem
        $bios = Get-CimInstance Win32_BIOS
        $cpu = @(Get-CimInstance Win32_Processor)[0]
        $disks = Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object {
            '{0} {1:N0}/{2:N0} GB free' -f $_.DeviceID, ($_.FreeSpace / 1GB), ($_.Size / 1GB)
        }
        $pending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
                   (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') -or
                   [bool](Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue)
        [pscustomobject]@{
            Computer      = $env:COMPUTERNAME
            Domain        = $cs.Domain
            OS            = $os.Caption
            Version       = "$($os.Version) (build $($os.BuildNumber))"
            LastBoot      = $os.LastBootUpTime
            Uptime        = ((Get-Date) - $os.LastBootUpTime).ToString('d\.hh\:mm')
            RebootPending = $pending
            Manufacturer  = $cs.Manufacturer
            Model         = $cs.Model
            Serial        = $bios.SerialNumber
            BIOS          = $bios.SMBIOSBIOSVersion
            CPU           = $cpu.Name
            RAM_GB        = [Math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
            FreeRAM_GB    = [Math]::Round($os.FreePhysicalMemory / 1MB, 1)
            Disks         = ($disks -join ' | ')
            LoggedOnUser  = $cs.UserName
        }
    }
    Show-TbResult -Title "System summary: $(Get-TbTargetName)" -InputObject $info -List -ExportName "sysinfo-$(Get-TbTargetName)"
}

function Show-TbInstalledSoftware {
    $f = Read-TbInput -Prompt "Filter by name ('-' for all)"
    $rows = Invoke-TbTarget -ArgumentList $f -ScriptBlock {
        param($filter)
        $keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
        Get-ItemProperty $keys -ErrorAction SilentlyContinue |
            Where-Object { $_.DisplayName -and (-not $filter -or $_.DisplayName -like "*$filter*") -and -not $_.SystemComponent } |
            Select-Object DisplayName, DisplayVersion, Publisher, InstallDate, UninstallString |
            Sort-Object DisplayName -Unique
    }
    Show-TbResult -Title "Installed software on $(Get-TbTargetName)" -InputObject $rows -ExportName "software-$(Get-TbTargetName)"
}

function Show-TbServiceWorkspace {
    while ($true) {
        $mode = Read-TbChoice -Title "Services on $(Get-TbTargetName)" -Choices @('Automatic services that are NOT running', 'All services', 'Search by name')
        Write-TbTitle 'Services'
        $f = ''
        if ($mode -eq 'Search by name') { $f = Read-TbInput -Prompt 'Name contains' -Mandatory }
        $svcs = @(Invoke-TbTarget -ArgumentList $mode, $f -ScriptBlock {
                param($m, $flt)
                $all = Get-CimInstance Win32_Service | Select-Object Name, DisplayName, State, StartMode, StartName
                if ($m -like 'Automatic*') { $all | Where-Object { $_.StartMode -eq 'Auto' -and $_.State -ne 'Running' } }
                elseif ($flt) { $all | Where-Object { $_.Name -like "*$flt*" -or $_.DisplayName -like "*$flt*" } }
                else { $all }
            } | Sort-Object DisplayName)
        $s = Show-TbMenu -Title "Services on $(Get-TbTargetName) - Enter to act on one" -Items $svcs -LabelScript { param($x) '{0,-45} {1,-9} {2,-8} {3}' -f (Limit-TbText $x.DisplayName 45), $x.State, $x.StartMode, $x.StartName }
        if (-not $s) { return }
        $a = Show-TbMenu -Title "$($s.DisplayName) ($($s.State))" -Items @('Start', 'Stop', 'Restart', 'Set startup: Automatic', 'Set startup: Manual', 'Set startup: Disabled')
        if (-not $a) { continue }
        Write-TbTitle "Service: $($s.DisplayName)"
        $svcName = $s.Name
        Invoke-TbSafely -Name 'Service' -ScriptBlock {
            if (-not (Read-TbConfirm "$a '$svcName' on $(Get-TbTargetName)?" -DefaultYes)) { return }
            $state = Invoke-TbTarget -ArgumentList $svcName, $a -ScriptBlock {
                param($n, $act)
                switch -Wildcard ($act) {
                    'Start' { Start-Service -Name $n -ErrorAction Stop }
                    'Stop' { Stop-Service -Name $n -Force -ErrorAction Stop }
                    'Restart' { Restart-Service -Name $n -Force -ErrorAction Stop }
                    '*Automatic' { Set-Service -Name $n -StartupType Automatic -ErrorAction Stop }
                    '*Manual' { Set-Service -Name $n -StartupType Manual -ErrorAction Stop }
                    '*Disabled' { Set-Service -Name $n -StartupType Disabled -ErrorAction Stop }
                }
                (Get-Service -Name $n).Status.ToString()
            }
            Write-TbLog -Action "Service $a" -Target "$(Get-TbTargetName)\$svcName"
            Write-TbOk "Done. Status now: $state"
            Wait-TbKey
        }
    }
}

function Show-TbRecentErrors {
    $hours = [int](Read-TbInput -Prompt 'Look back how many hours' -Default '24' -Validate { param($v) $v -match '^\d+$' })
    $log = Read-TbChoice -Title 'Which log?' -Choices @('System', 'Application')
    Write-TbTitle 'Recent errors'
    Write-TbInfo "Reading $log log on $(Get-TbTargetName)..."
    $rows = Invoke-TbTarget -ArgumentList $log, $hours -ScriptBlock {
        param($l, $h)
        Get-WinEvent -FilterHashtable @{ LogName = $l; Level = 1, 2; StartTime = (Get-Date).AddHours(-$h) } -MaxEvents 300 -ErrorAction SilentlyContinue |
            Select-Object TimeCreated, Id, ProviderName, LevelDisplayName, @{ n = 'Message'; e = { ($_.Message -split "`r?`n")[0] } }
    }
    Show-TbResult -Title "$log errors, last $hours h, $(Get-TbTargetName)" -InputObject $rows -ExportName "errors-$log"
}

function Show-TbRebootHistory {
    $rows = Invoke-TbTarget -ScriptBlock {
        Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 1074, 6005, 6006, 6008, 41 } -MaxEvents 60 -ErrorAction SilentlyContinue |
            Select-Object TimeCreated, Id, @{ n = 'Event'; e = {
                    switch ($_.Id) { 1074 { 'Shutdown/restart requested' } 6005 { 'Event log started (boot)' } 6006 { 'Clean shutdown' } 6008 { 'UNEXPECTED shutdown' } 41 { 'Kernel-Power (lost power / hard reset)' } }
                }
            }, @{ n = 'Detail'; e = { ($_.Message -split "`r?`n")[0] } }
    }
    Show-TbResult -Title "Reboot history: $(Get-TbTargetName)" -InputObject $rows -ExportName 'reboots'
}

function Invoke-TbGpUpdate {
    Write-TbInfo "Running gpupdate /force on $(Get-TbTargetName)..."
    $out = Invoke-TbTarget -ScriptBlock { & gpupdate.exe /force /wait:120 2>&1 | Out-String }
    Write-TbLog -Action 'gpupdate' -Target (Get-TbTargetName)
    Show-TbPager -Title "gpupdate: $(Get-TbTargetName)" -Lines ("$out" -split "\r?\n")
}

function Show-TbGpResult {
    $scope = Read-TbChoice -Title 'gpresult scope' -Choices @('computer', 'user')
    Write-TbTitle 'gpresult'
    $out = Invoke-TbTarget -ArgumentList $scope -ScriptBlock { param($s) & gpresult.exe /r /scope $s 2>&1 | Out-String }
    Show-TbPager -Title "gpresult /r /scope $scope : $(Get-TbTargetName)" -Lines ("$out" -split "\r?\n")
}

function Restart-TbTarget {
    $name = Get-TbTargetName
    $sessions = @(Get-TbSessions)
    if ($sessions.Count) { Write-TbWarn "$($sessions.Count) user session(s) on ${name}: $(($sessions | ForEach-Object { $_.User }) -join ', ')" }
    if (Test-TbTargetIsLocal) { Write-TbWarn 'This is the machine you are on - your session ends too.' }
    if (-not (Read-TbTypedConfirm -Expected $name -What "restarting $name")) { Wait-TbKey; return }
    Write-TbLog -Action 'Restart computer' -Target $name
    if (Test-TbTargetIsLocal) { Restart-Computer -Force }
    else {
        $p = @{ ComputerName = $name; Force = $true; ErrorAction = 'Stop' }
        if ($script:Tb.TargetCred) { $p.Credential = $script:Tb.TargetCred }
        Restart-Computer @p
        Write-TbOk 'Restart sent.'
        Wait-TbKey
    }
}

$c = 'System'
Register-TbAction -Category $c -Order 10 -Name 'System summary' -Description 'OS, uptime, hardware, disks, pending reboot' -Action { Show-TbSystemSummary }
Register-TbAction -Category $c -Order 20 -Name 'Installed software' -Description 'Search the uninstall registry' -Action { Show-TbInstalledSoftware }
Register-TbAction -Category $c -Order 30 -Name 'Services' -Description 'Stopped auto services; start/stop/restart' -Action { Show-TbServiceWorkspace }
Register-TbAction -Category $c -Order 40 -Name 'Recent errors' -Description 'System / Application errors' -Action { Show-TbRecentErrors }
Register-TbAction -Category $c -Order 50 -Name 'Reboot history' -Description 'Restarts, crashes, unexpected shutdowns' -Action { Show-TbRebootHistory }
Register-TbAction -Category $c -Order 60 -Name 'gpupdate /force' -Description 'On the target' -Action { Invoke-TbGpUpdate }
Register-TbAction -Category $c -Order 65 -Name 'gpresult' -Description 'Applied GPOs (computer or user)' -Action { Show-TbGpResult }
Register-TbAction -Category $c -Order 90 -Name 'Restart target computer' -Description 'Typed confirmation required' -Action { Restart-TbTarget }
