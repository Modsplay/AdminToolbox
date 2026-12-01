# AD group tools: find / group workspace, members, privileged group audit, empty groups.

function Find-TbADGroup {
    param(
        [string]$Prompt = 'Find group (name; * wildcards ok)',
        [string]$Search,
        [switch]$Multi
    )
    Assert-TbAD
    $ad = Get-TbADSearchParams
    if (-not $Search) { $Search = Read-TbInput -Prompt $Prompt -Mandatory }
    if ($Search -match '\*') {
        $v = (ConvertTo-TbLdapValue $Search) -replace '\\2a', '*'
        $filter = "(&(objectClass=group)(|(name=$v)(sAMAccountName=$v)(description=$v)))"
    }
    else { $filter = "(&(objectClass=group)(anr=$(ConvertTo-TbLdapValue $Search)))" }
    $groups = @(Get-ADGroup @ad -LDAPFilter $filter -Properties Description -ResultSetSize $script:Tb.Config.AD.ResultLimit | Sort-Object Name)
    if ($groups.Count -eq 0) { Write-TbWarn "No groups match '$Search'."; Wait-TbKey; return }
    if ($groups.Count -eq 1 -and -not $Multi) { return $groups[0] }
    $label = { param($g) '{0,-40} {1,-12} {2,-12} {3}' -f (Limit-TbText $g.Name 40), $g.GroupScope, $g.GroupCategory, (Limit-TbText $g.Description 60) }
    $title = "Groups matching '$Search' ($($groups.Count))"
    if ($Multi) { return @(Show-TbMenu -Title "$title - Space to check" -Items $groups -MultiSelect -LabelScript $label) }
    return (Show-TbMenu -Title $title -Items $groups -LabelScript $label)
}

function Get-TbADGroupMemberRows {
    param($Group, [switch]$Recursive)
    $ad = Get-TbADParams
    $p = @{ Identity = $Group.ObjectGUID; ErrorAction = 'Stop' }
    if ($Recursive) { $p.Recursive = $true }
    Get-ADGroupMember @ad @p | Sort-Object objectClass, Name |
        Select-Object Name, SamAccountName, objectClass, DistinguishedName
}

function Show-TbADGroupWorkspace {
    param($Group)
    Assert-TbAD
    $ad = Get-TbADParams
    if (-not $Group) { $Group = Find-TbADGroup; if (-not $Group) { return } }
    $guid = $Group.ObjectGUID
    while ($true) {
        $g = Get-ADGroup @ad -Identity $guid -Properties Description, ManagedBy, member, MemberOf, whenCreated, mail, info
        $hdr = @(
            "$($g.Name)   [$($g.GroupScope) / $($g.GroupCategory)]",
            "Description: $($g.Description)",
            "Managed by: $(ConvertFrom-TbDN $g.ManagedBy)   Direct members: $(@($g.member).Count)   Member of: $(@($g.MemberOf).Count)",
            "DN: $($g.DistinguishedName)",
            ''
        )
        if (Test-TbProtectedGroup $g.Name) { $hdr = @('*** PRIVILEGED GROUP ***') + $hdr }
        $items = @(
            New-TbItem 'Members (direct)' 'members'
            New-TbItem 'Members (recursive - all users)' 'recursive'
            New-TbItem 'Add members' 'add'
            New-TbItem 'Remove members' 'remove'
            New-TbItem 'Copy members from another group' 'copy'
            New-TbItem 'Groups this group is a member of' 'memberof'
            New-TbItem 'Open a member user' 'openuser'
            New-TbItem 'Edit description / managed by' 'edit'
        )
        $c = Show-TbMenu -Title "Group: $($g.Name)" -Header $hdr -Items $items
        if (-not $c) { return }
        Write-TbTitle "Group: $($g.Name) > $($c.Label)"
        $action = $c.Value
        Invoke-TbSafely -Name $c.Label -ScriptBlock {
            switch ($action) {
                'members' { Show-TbResult -Title "Members of $($g.Name)" -InputObject (Get-TbADGroupMemberRows $g) -ExportName "$($g.Name)-members" }
                'recursive' {
                    $rows = Get-TbADGroupMemberRows $g -Recursive | ForEach-Object {
                        $u = Get-ADUser @ad -Identity $_.DistinguishedName -Properties Enabled, LastLogonDate, Department, Title -ErrorAction SilentlyContinue
                        [pscustomobject]@{ Name = $_.Name; SamAccountName = $_.SamAccountName; Enabled = $u.Enabled; Department = $u.Department; Title = $u.Title; LastLogon = $u.LastLogonDate }
                    }
                    Show-TbResult -Title "All users in $($g.Name) (nested expanded)" -InputObject $rows -ExportName "$($g.Name)-members-recursive"
                }
                'add' { Add-TbADGroupMembersInteractive $g }
                'remove' { Remove-TbADGroupMembersInteractive $g }
                'copy' { Copy-TbADGroupMembers $g }
                'memberof' { Show-TbResult -Title "$($g.Name) is a member of" -InputObject (ConvertTo-TbGroupRef $g.MemberOf | Select-Object Name, DN) }
                'openuser' {
                    $users = @(Get-TbADGroupMemberRows $g | Where-Object { $_.objectClass -eq 'user' })
                    $pick = Show-TbMenu -Title "Members of $($g.Name)" -Items $users -LabelScript { param($m) '{0,-35} {1}' -f $m.Name, $m.SamAccountName }
                    if ($pick) { Show-TbADUserWorkspace (Get-ADUser @ad -Identity $pick.DistinguishedName) }
                }
                'edit' { Edit-TbADGroup $g }
            }
        }
    }
}

function Add-TbADGroupMembersInteractive($g) {
    $ad = Get-TbADParams
    $kind = Read-TbChoice -Title "Add to $($g.Name)" -Choices @('Users', 'Groups (nesting)', 'Computers')
    Write-TbTitle "Add members to $($g.Name)"
    $new = @()
    if ($kind -eq 'Users') { $new = @(Find-TbADUser -Multi -Prompt 'Search users to add') }
    elseif ($kind -like 'Groups*') { $new = @(Find-TbADGroup -Multi -Prompt 'Search groups to nest') }
    else {
        $s = Read-TbInput -Prompt 'Computer name (wildcards ok)' -Mandatory
        $comps = @(Get-ADComputer @ad -LDAPFilter "(name=$((ConvertTo-TbLdapValue $s) -replace '\\2a','*'))" | Sort-Object Name)
        $new = @(Show-TbMenu -Title 'Computers' -Items $comps -MultiSelect -LabelScript { param($x) $x.Name })
    }
    $new = @($new | Where-Object { $_ })
    if ($new.Count -eq 0) { return }
    Write-TbTitle "Add members to $($g.Name)"
    $new | ForEach-Object { Write-Host "   + $($_.Name)" }
    if (Test-TbProtectedGroup $g.Name) { Write-TbWarn "$($g.Name) is a PRIVILEGED group." }
    if (-not (Read-TbConfirm "Add $($new.Count) member(s) to $($g.Name)?" -DefaultYes)) { return }
    $rows = foreach ($m in $new) {
        try {
            Add-ADGroupMember @ad -Identity $g.ObjectGUID -Members $m.DistinguishedName -ErrorAction Stop
            Write-TbLog -Action 'Add to group' -Target $m.Name -Detail $g.Name
            [pscustomobject]@{ Member = $m.Name; Result = 'Added' }
        }
        catch { [pscustomobject]@{ Member = $m.Name; Result = "FAILED: $($_.Exception.Message)" } }
    }
    Show-TbResult -Title "Add to $($g.Name)" -InputObject $rows
}

function Remove-TbADGroupMembersInteractive($g) {
    $ad = Get-TbADParams
    $members = @(Get-TbADGroupMemberRows $g)
    $pick = @(Show-TbMenu -Title "Remove from $($g.Name) - Space to check" -Items $members -MultiSelect -LabelScript { param($m) '{0,-35} {1,-22} {2}' -f $m.Name, $m.SamAccountName, $m.objectClass })
    $pick = @($pick | Where-Object { $_ })
    if ($pick.Count -eq 0) { return }
    Write-TbTitle "Remove members from $($g.Name)"
    $pick | ForEach-Object { Write-Host "   - $($_.Name)" }
    if (-not (Read-TbConfirm "Remove $($pick.Count) member(s)?")) { return }
    $rows = foreach ($m in $pick) {
        try {
            Remove-ADGroupMember @ad -Identity $g.ObjectGUID -Members $m.DistinguishedName -Confirm:$false -ErrorAction Stop
            Write-TbLog -Action 'Remove from group' -Target $m.Name -Detail $g.Name
            [pscustomobject]@{ Member = $m.Name; Result = 'Removed' }
        }
        catch { [pscustomobject]@{ Member = $m.Name; Result = "FAILED: $($_.Exception.Message)" } }
    }
    Show-TbResult -Title "Remove from $($g.Name)" -InputObject $rows
}

function Copy-TbADGroupMembers($g) {
    $ad = Get-TbADParams
    $src = Find-TbADGroup -Prompt "Copy members INTO $($g.Name) FROM which group?"
    if (-not $src) { return }
    $have = @(Get-TbADGroupMemberRows $g | ForEach-Object { $_.DistinguishedName })
    $missing = @(Get-TbADGroupMemberRows $src | Where-Object { $have -notcontains $_.DistinguishedName })
    if ($missing.Count -eq 0) { Write-TbOk 'Nothing to copy - all members already present.'; Wait-TbKey; return }
    $pick = @(Show-TbMenu -Title "Members of $($src.Name) not in $($g.Name)" -Items $missing -MultiSelect -PreSelectAll -LabelScript { param($m) '{0,-35} {1}' -f $m.Name, $m.objectClass })
    $pick = @($pick | Where-Object { $_ })
    if ($pick.Count -eq 0) { return }
    Write-TbTitle 'Copy group members'
    if (-not (Read-TbConfirm "Add $($pick.Count) member(s) to $($g.Name)?" -DefaultYes)) { return }
    Add-ADGroupMember @ad -Identity $g.ObjectGUID -Members ($pick | ForEach-Object { $_.DistinguishedName }) -ErrorAction Stop
    Write-TbLog -Action 'Copy group members' -Target $g.Name -Detail "from $($src.Name): $($pick.Count) members"
    Write-TbOk 'Done.'
    Wait-TbKey
}

function Edit-TbADGroup($g) {
    $ad = Get-TbADParams
    $desc = Read-TbInput -Prompt "Description (Enter = keep, '-' = clear)" -Default $g.Description
    if ($desc -ne $g.Description) {
        if ($desc) { Set-ADGroup @ad -Identity $g.ObjectGUID -Description $desc } else { Set-ADGroup @ad -Identity $g.ObjectGUID -Clear description }
        Write-TbLog -Action 'Set group description' -Target $g.Name -Detail $desc
    }
    if (Read-TbConfirm 'Change "managed by"?') {
        $m = Find-TbADUser -Prompt 'Manager (user)'
        if ($m) {
            Set-ADGroup @ad -Identity $g.ObjectGUID -ManagedBy $m.DistinguishedName
            Write-TbLog -Action 'Set group managedBy' -Target $g.Name -Detail $m.SamAccountName
        }
    }
    Write-TbOk 'Saved.'
    Wait-TbKey
}

function Show-TbPrivilegedGroups {
    $ad = Get-TbADParams
    $dsid = $script:Tb.ADDomainSID
    $sids = @("$dsid-512", "$dsid-519", "$dsid-518", "$dsid-520", 'S-1-5-32-544', 'S-1-5-32-548', 'S-1-5-32-549', 'S-1-5-32-550', 'S-1-5-32-551')
    $groups = @()
    foreach ($s in $sids) { try { $groups += Get-ADGroup @ad -Identity $s -ErrorAction Stop } catch { } }
    try { $groups += Get-ADGroup @ad -Identity 'DnsAdmins' -ErrorAction Stop } catch { }
    Write-TbInfo 'Expanding nested membership...'
    $rows = foreach ($g in $groups) {
        foreach ($m in @(Get-ADGroupMember @ad -Identity $g.ObjectGUID -Recursive -ErrorAction SilentlyContinue)) {
            $u = $null
            if ($m.objectClass -eq 'user') { $u = Get-ADUser @ad -Identity $m.DistinguishedName -Properties Enabled, LastLogonDate, PasswordLastSet, PasswordNeverExpires -ErrorAction SilentlyContinue }
            [pscustomobject]@{
                Group = $g.Name; Member = $m.Name; SamAccountName = $m.SamAccountName; Type = $m.objectClass
                Enabled = $u.Enabled; LastLogon = $u.LastLogonDate; PwdLastSet = $u.PasswordLastSet; PwdNeverExpires = $u.PasswordNeverExpires
            }
        }
    }
    Show-TbResult -Title 'Privileged group membership (recursive)' -InputObject $rows -ExportName 'privileged-groups'
}

function Show-TbEmptyGroups {
    $ad = Get-TbADSearchParams
    $rows = Get-ADGroup @ad -LDAPFilter '(&(objectClass=group)(!(member=*)))' -Properties Description, whenCreated -ResultSetSize $null |
        Where-Object { $_.SID.Value -notlike 'S-1-5-32-*' -and $_.SID.Value -notmatch '-5\d\d$' } |
        Sort-Object Name | Select-Object Name, GroupScope, GroupCategory, whenCreated, Description
    Show-TbResult -Title 'Groups with no members' -InputObject $rows -ExportName 'empty-groups'
}

$c = 'AD Groups'
Register-TbAction -Category $c -Order 10 -Requires AD -Name 'Find group' -Description 'Open a group: members, add/remove, nesting' -Action { Show-TbADGroupWorkspace }
Register-TbAction -Category $c -Order 20 -Requires AD -Name 'Privileged group audit' -Description 'Who is in Domain Admins & co. (recursive)' -Action { Show-TbPrivilegedGroups }
Register-TbAction -Category $c -Order 30 -Requires AD -Name 'Empty groups' -Description 'Groups with no members' -Action { Show-TbEmptyGroups }
