# Local accounts and groups on the target computer (local machine or remote via WinRM).
# Scriptblocks here run on the target, so they must be self-contained.

$script:TbSbLocalMembers = {
    param([string]$GroupName)
    $groups = @()
    if ($GroupName) { $groups = @($GroupName) }
    else { $groups = @(Get-LocalGroup | Select-Object -ExpandProperty Name) }
    foreach ($grp in $groups) {
        $ok = $false
        try {
            foreach ($m in @(Get-LocalGroupMember -Group $grp -ErrorAction Stop)) {
                [pscustomobject]@{ Group = $grp; Member = $m.Name; Type = "$($m.ObjectClass)"; Source = "$($m.PrincipalSource)"; Sid = "$($m.SID)" }
            }
            $ok = $true
        }
        catch { }
        if (-not $ok) {
            # Get-LocalGroupMember breaks on orphaned SIDs / some Azure AD members - fall back to ADSI.
            $g = [ADSI]"WinNT://$env:COMPUTERNAME/$grp,group"
            foreach ($m in @($g.Invoke('Members'))) {
                $path = $m.GetType().InvokeMember('ADsPath', 'GetProperty', $null, $m, $null)
                $cls = $m.GetType().InvokeMember('Class', 'GetProperty', $null, $m, $null)
                [pscustomobject]@{ Group = $grp; Member = (($path -replace '^WinNT://', '') -replace '/', '\'); Type = $cls; Source = 'ADSI'; Sid = '' }
            }
        }
    }
}

function Get-TbLocalUsers {
    Invoke-TbTarget -ScriptBlock {
        Get-LocalUser | Select-Object Name, Enabled, FullName, Description, LastLogon, PasswordLastSet, PasswordExpires, PasswordRequired, UserMayChangePassword, SID
    }
}

function Show-TbLocalUsers {
    $users = @(Get-TbLocalUsers)
    $members = @(Invoke-TbTarget -ScriptBlock $script:TbSbLocalMembers)
    $rows = foreach ($u in $users) {
        $in = @($members | Where-Object { $_.Sid -eq "$($u.SID)" -or $_.Member -like "*\$($u.Name)" } | Select-Object -ExpandProperty Group -Unique)
        [pscustomobject]@{
            Name = $u.Name; Enabled = $u.Enabled; FullName = $u.FullName; LastLogon = $u.LastLogon
            PwdLastSet = $u.PasswordLastSet; PwdExpires = $u.PasswordExpires; Groups = ($in -join ', '); Description = $u.Description
        }
    }
    Show-TbResult -Title "Local users on $(Get-TbTargetName)" -InputObject $rows -ExportName "local-users-$(Get-TbTargetName)"
}

function Show-TbLocalUserWorkspace {
    while ($true) {
        $users = @(Get-TbLocalUsers)
        $u = Show-TbMenu -Title "Local users on $(Get-TbTargetName)" -Items $users -LabelScript {
            param($x)
            $st = 'enabled'; if (-not $x.Enabled) { $st = 'DISABLED' }
            '{0,-24} {1,-9} last logon: {2,-17} {3}' -f $x.Name, $st, (Format-TbDate $x.LastLogon), $x.Description
        }
        if (-not $u) { return }
        $name = $u.Name
        $items = @(New-TbItem 'Reset password' 'reset')
        if ($u.Enabled) { $items += New-TbItem 'Disable' 'disable' } else { $items += New-TbItem 'Enable' 'enable' }
        $items += New-TbItem 'Group memberships' 'groups'
        $items += New-TbItem 'Add to local group' 'addgroup'
        $items += New-TbItem 'Remove from local group' 'removegroup'
        $items += New-TbItem 'Set password never expires on/off' 'neverexp'
        $items += New-TbItem 'Delete account' 'delete'
        $hdr = @("$name   enabled: $($u.Enabled)   last logon: $(Format-TbDate $u.LastLogon)   pwd set: $(Format-TbDate $u.PasswordLastSet)", '')
        $c = Show-TbMenu -Title "Local user: $name" -Header $hdr -Items $items
        if (-not $c) { continue }
        Write-TbTitle "Local user: $name > $($c.Label)"
        $action = $c.Value
        Invoke-TbSafely -Name $c.Label -ScriptBlock {
            switch ($action) {
                'reset' {
                    $plain = New-TbPassword -Length $script:Tb.Config.NewUser.PasswordLength
                    if (-not (Read-TbConfirm 'Use a generated password?' -DefaultYes)) { $sec = Read-TbInput -Prompt 'New password' -AsSecure -Mandatory; $plain = $null }
                    else { $sec = ConvertTo-SecureString $plain -AsPlainText -Force }
                    Invoke-TbTarget -ArgumentList $name, $sec -ScriptBlock { param($n, $p) Set-LocalUser -Name $n -Password $p -ErrorAction Stop }
                    Write-TbLog -Action 'Reset local password' -Target "$(Get-TbTargetName)\$name"
                    Write-TbOk 'Password set.'
                    if ($plain) { Show-TbSecret 'New password' $plain }
                    Wait-TbKey
                }
                'disable' {
                    Invoke-TbTarget -ArgumentList $name -ScriptBlock { param($n) Disable-LocalUser -Name $n -ErrorAction Stop }
                    Write-TbLog -Action 'Disable local user' -Target "$(Get-TbTargetName)\$name"; Write-TbOk 'Disabled.'; Wait-TbKey
                }
                'enable' {
                    Invoke-TbTarget -ArgumentList $name -ScriptBlock { param($n) Enable-LocalUser -Name $n -ErrorAction Stop }
                    Write-TbLog -Action 'Enable local user' -Target "$(Get-TbTargetName)\$name"; Write-TbOk 'Enabled.'; Wait-TbKey
                }
                'groups' {
                    $rows = @(Invoke-TbTarget -ScriptBlock $script:TbSbLocalMembers | Where-Object { $_.Member -like "*\$name" })
                    Show-TbResult -Title "Local groups containing $name" -InputObject ($rows | Select-Object Group, Member)
                }
                'addgroup' { Add-TbLocalGroupMember -Member $name }
                'removegroup' {
                    $rows = @(Invoke-TbTarget -ScriptBlock $script:TbSbLocalMembers | Where-Object { $_.Member -like "*\$name" })
                    $g = Show-TbMenu -Title "Remove $name from" -Items $rows -LabelScript { param($x) $x.Group }
                    if ($g -and (Read-TbConfirm "Remove $name from $($g.Group)?")) {
                        Invoke-TbTarget -ArgumentList $g.Group, $name -ScriptBlock { param($grp, $m) Remove-LocalGroupMember -Group $grp -Member $m -ErrorAction Stop }
                        Write-TbLog -Action 'Remove from local group' -Target "$(Get-TbTargetName)\$name" -Detail $g.Group
                        Write-TbOk 'Removed.'; Wait-TbKey
                    }
                }
                'neverexp' {
                    $on = Read-TbConfirm 'Password never expires?'
                    Invoke-TbTarget -ArgumentList $name, $on -ScriptBlock { param($n, $v) Set-LocalUser -Name $n -PasswordNeverExpires $v -ErrorAction Stop }
                    Write-TbLog -Action 'Local PasswordNeverExpires' -Target "$(Get-TbTargetName)\$name" -Detail "$on"
                    Write-TbOk 'Saved.'; Wait-TbKey
                }
                'delete' {
                    if (Read-TbTypedConfirm -Expected $name -What "deleting local user $name on $(Get-TbTargetName)") {
                        Invoke-TbTarget -ArgumentList $name -ScriptBlock { param($n) Remove-LocalUser -Name $n -ErrorAction Stop }
                        Write-TbLog -Action 'Delete local user' -Target "$(Get-TbTargetName)\$name"
                        Write-TbOk 'Deleted.'
                    }
                    Wait-TbKey
                }
            }
        }
    }
}

function New-TbLocalUser {
    $name = Read-TbInput -Prompt 'Username' -Mandatory -Validate { param($v) $v.Length -le 20 -and $v -notmatch '[\"/\\\[\]:;\|=,\+\*\?<>@]' } -ValidateMessage 'Max 20 chars, no special characters.'
    $full = Read-TbInput -Prompt 'Full name'
    $desc = Read-TbInput -Prompt 'Description'
    $plain = New-TbPassword -Length $script:Tb.Config.NewUser.PasswordLength
    if (-not (Read-TbConfirm 'Use a generated password?' -DefaultYes)) { $sec = Read-TbInput -Prompt 'Password' -AsSecure -Mandatory; $plain = $null }
    else { $sec = ConvertTo-SecureString $plain -AsPlainText -Force }
    $never = Read-TbConfirm 'Password never expires?'
    $admin = Read-TbConfirm 'Add to local Administrators?'
    if (-not (Read-TbConfirm "Create $name on $(Get-TbTargetName)?" -DefaultYes)) { return }
    Invoke-TbTarget -ArgumentList $name, $full, $desc, $sec, $never, $admin -ScriptBlock {
        param($n, $f, $d, $p, $ne, $adm)
        $args2 = @{ Name = $n; Password = $p; ErrorAction = 'Stop' }
        if ($f) { $args2.FullName = $f }
        if ($d) { $args2.Description = $d }
        if ($ne) { $args2.PasswordNeverExpires = $true }
        $null = New-LocalUser @args2
        if ($adm) {
            $grp = (Get-LocalGroup -SID 'S-1-5-32-544').Name
            Add-LocalGroupMember -Group $grp -Member $n -ErrorAction Stop
        }
    }
    Write-TbLog -Action 'Create local user' -Target "$(Get-TbTargetName)\$name" -Detail "Admin=$admin"
    Write-TbOk "Created $name."
    if ($plain) { Show-TbSecret 'Password' $plain }
    Wait-TbKey
}

function Add-TbLocalGroupMember {
    param([string]$Member, [string]$Group)
    if (-not $Group) {
        $groups = @(Invoke-TbTarget -ScriptBlock { Get-LocalGroup | Select-Object Name, Description })
        $g = Show-TbMenu -Title "Local groups on $(Get-TbTargetName)" -Items $groups -LabelScript { param($x) '{0,-35} {1}' -f $x.Name, $x.Description }
        if (-not $g) { return }
        $Group = $g.Name
        Write-TbTitle "Add member to $Group"
    }
    if (-not $Member) {
        $how = Read-TbChoice -Title "Add to $Group" -Choices @('Domain user', 'Domain group', 'Type a name (local or DOMAIN\name)')
        Write-TbTitle "Add member to $Group"
        if ($how -eq 'Domain user') { $u = Find-TbADUser; if (-not $u) { return }; $Member = "$env:USERDOMAIN\$($u.SamAccountName)" }
        elseif ($how -eq 'Domain group') { $g2 = Find-TbADGroup; if (-not $g2) { return }; $Member = "$env:USERDOMAIN\$($g2.SamAccountName)" }
        else { $Member = Read-TbInput -Prompt 'Member' -Mandatory }
        Write-TbTitle "Add member to $Group"
    }
    if (-not (Read-TbConfirm "Add $Member to $Group on $(Get-TbTargetName)?" -DefaultYes)) { return }
    Invoke-TbTarget -ArgumentList $Group, $Member -ScriptBlock { param($g, $m) Add-LocalGroupMember -Group $g -Member $m -ErrorAction Stop }
    Write-TbLog -Action 'Add to local group' -Target "$(Get-TbTargetName)\$Group" -Detail $Member
    Write-TbOk 'Added.'
    Wait-TbKey
}

function Show-TbLocalGroupWorkspace {
    param([string]$GroupSid)
    while ($true) {
        if ($GroupSid) {
            $grp = Invoke-TbTarget -ArgumentList $GroupSid -ScriptBlock { param($s) (Get-LocalGroup -SID $s).Name }
        }
        else {
            $groups = @(Invoke-TbTarget -ScriptBlock { Get-LocalGroup | Select-Object Name, Description })
            $g = Show-TbMenu -Title "Local groups on $(Get-TbTargetName)" -Items $groups -LabelScript { param($x) '{0,-35} {1}' -f $x.Name, $x.Description }
            if (-not $g) { return }
            $grp = $g.Name
        }
        $members = @(Invoke-TbTarget -ArgumentList $grp -ScriptBlock $script:TbSbLocalMembers)
        $hdr = @("Members of $grp on $(Get-TbTargetName):") + @($members | ForEach-Object { '   {0,-45} {1,-8} {2}' -f $_.Member, $_.Type, $_.Source }) + @('')
        $c = Show-TbMenu -Title "Local group: $grp" -Header $hdr -Items @(
            New-TbItem 'Add member' 'add'
            New-TbItem 'Remove member(s)' 'remove'
            New-TbItem 'Export member list' 'export'
        )
        if (-not $c) { if ($GroupSid) { return } else { continue } }
        Write-TbTitle "Local group: $grp > $($c.Label)"
        $action = $c.Value
        Invoke-TbSafely -Name $c.Label -ScriptBlock {
            switch ($action) {
                'add' { Add-TbLocalGroupMember -Group $grp }
                'remove' {
                    $pick = @(Show-TbMenu -Title "Remove from $grp - Space to check" -Items $members -MultiSelect -LabelScript { param($x) '{0,-45} {1}' -f $x.Member, $x.Type })
                    $pick = @($pick | Where-Object { $_ })
                    if ($pick.Count -eq 0) { return }
                    Write-TbTitle "Remove from $grp"
                    $pick | ForEach-Object { Write-Host "   - $($_.Member)" }
                    if (-not (Read-TbConfirm "Remove $($pick.Count) member(s) from $grp on $(Get-TbTargetName)?")) { return }
                    foreach ($m in $pick) {
                        try {
                            $id = $m.Member
                            if ($m.Sid) { $id = $m.Sid }
                            Invoke-TbTarget -ArgumentList $grp, $id -ScriptBlock { param($g, $x) Remove-LocalGroupMember -Group $g -Member $x -ErrorAction Stop }
                            Write-TbLog -Action 'Remove from local group' -Target "$(Get-TbTargetName)\$grp" -Detail $m.Member
                            Write-TbOk $m.Member
                        }
                        catch { Write-TbErr "$($m.Member): $($_.Exception.Message)" }
                    }
                    Wait-TbKey
                }
                'export' { Show-TbResult -Title "Members of $grp" -InputObject $members -ExportName "localgroup-$grp" }
            }
        }
    }
}

function Show-TbAllLocalMemberships {
    $rows = Invoke-TbTarget -ScriptBlock $script:TbSbLocalMembers
    Show-TbResult -Title "All local group memberships on $(Get-TbTargetName)" -InputObject ($rows | Where-Object { $_ } | Select-Object Group, Member, Type, Source) -ExportName 'local-groups'
}

$c = 'Local Accounts'
Register-TbAction -Category $c -Order 10 -Name 'Local users (manage)' -Description 'Reset, enable/disable, groups, delete' -Action { Show-TbLocalUserWorkspace }
Register-TbAction -Category $c -Order 20 -Name 'Local users report' -Description 'All local users with their groups' -Action { Show-TbLocalUsers }
Register-TbAction -Category $c -Order 30 -Name 'Local Administrators' -Description 'View / add / remove local admins' -Action { Show-TbLocalGroupWorkspace -GroupSid 'S-1-5-32-544' }
Register-TbAction -Category $c -Order 35 -Name 'Remote Desktop Users' -Description 'View / add / remove RDP users' -Action { Show-TbLocalGroupWorkspace -GroupSid 'S-1-5-32-555' }
Register-TbAction -Category $c -Order 40 -Name 'Local groups' -Description 'Any local group' -Action { Show-TbLocalGroupWorkspace }
Register-TbAction -Category $c -Order 50 -Name 'All local group memberships' -Description 'Every group and member in one table' -Action { Show-TbAllLocalMemberships }
Register-TbAction -Category $c -Order 60 -Name 'New local user' -Description 'Create a local account' -Action { New-TbLocalUser }
