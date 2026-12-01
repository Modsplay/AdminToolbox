# Permissions & access: NTFS folder workspace (view / who-has-access / check user / grant / remove),
# share permissions on the target, broken-inheritance scan.

function Get-TbItemAcl([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($PSVersionTable.PSVersion.Major -ge 6) {
        return [System.IO.FileSystemAclExtensions]::GetAccessControl($item, [System.Security.AccessControl.AccessControlSections]::Access)
    }
    return $item.GetAccessControl([System.Security.AccessControl.AccessControlSections]::Access)
}

function Set-TbItemAcl([string]$Path, $Acl) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($PSVersionTable.PSVersion.Major -ge 6) {
        [System.IO.FileSystemAclExtensions]::SetAccessControl($item, $Acl)
    }
    else { $item.SetAccessControl($Acl) }
}

function Get-TbAppliesTo($Rule) {
    $i = [int]$Rule.InheritanceFlags
    $p = [int]$Rule.PropagationFlags
    $inheritOnly = ($p -band 2) -ne 0
    $text = switch ($i) {
        0 { 'This folder only' }
        1 { if ($inheritOnly) { 'Subfolders only' } else { 'This folder and subfolders' } }
        2 { if ($inheritOnly) { 'Files only' } else { 'This folder and files' } }
        3 { if ($inheritOnly) { 'Subfolders and files only' } else { 'This folder, subfolders and files' } }
        default { "$($Rule.InheritanceFlags)" }
    }
    if (($p -band 1) -ne 0) { $text += ' (one level)' }
    return $text
}

# Maps generic rights bits (common on CREATOR OWNER / system ACEs) to their file equivalents.
function ConvertTo-TbFileRights($Rights) {
    $v = [int64]([int]$Rights)
    if ($v -lt 0) { $v += 4294967296 }                                  # treat as unsigned 32-bit
    $out = $v -band 268435455                                           # 0x0FFFFFFF
    if ($v -band 268435456) { $out = $out -bor 2032127 }                # GENERIC_ALL     -> FullControl (0x1F01FF)
    if ($v -band 2147483648) { $out = $out -bor 1179785 }               # GENERIC_READ    -> 0x120089
    if ($v -band 1073741824) { $out = $out -bor 1179926 }               # GENERIC_WRITE   -> 0x120116
    if ($v -band 536870912) { $out = $out -bor 1179808 }                # GENERIC_EXECUTE -> 0x1200A0
    return [System.Security.AccessControl.FileSystemRights][int]$out
}

function Resolve-TbSidName([string]$Sid) {
    try { return (New-Object System.Security.Principal.SecurityIdentifier($Sid)).Translate([System.Security.Principal.NTAccount]).Value }
    catch { return "$Sid (unresolved)" }
}

function Get-TbAclRows([string]$Path) {
    $acl = Get-TbItemAcl $Path
    foreach ($r in $acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])) {
        [pscustomobject]@{
            Identity  = Resolve-TbSidName $r.IdentityReference.Value
            Access    = "$($r.AccessControlType)"
            Rights    = "$(ConvertTo-TbFileRights $r.FileSystemRights)"
            AppliesTo = Get-TbAppliesTo $r
            Inherited = $r.IsInherited
            Sid       = $r.IdentityReference.Value
        }
    }
}

function Show-TbFolderWorkspace {
    param([string]$Path)
    if (-not $Path) {
        $Path = Read-TbInput -Prompt 'Folder or file path (local or \\server\share\...)' -Mandatory `
            -Validate { param($v) Test-Path -LiteralPath $v } -ValidateMessage 'Path not found or no access.'
    }
    while ($true) {
        $full = Get-Acl -LiteralPath $Path
        $rows = @(Get-TbAclRows $Path)
        $explicit = @($rows | Where-Object { -not $_.Inherited }).Count
        $inh = 'enabled'
        if ($full.AreAccessRulesProtected) { $inh = 'DISABLED (this folder does not inherit)' }
        $hdr = @("Path: $Path", "Owner: $($full.Owner)   Inheritance: $inh   Entries: $($rows.Count) ($explicit explicit)", '')
        $items = @(
            New-TbItem 'View permission entries' 'view'
            New-TbItem 'Who has access (expand groups to users)' 'who'
            New-TbItem "Check a user's effective access" 'check'
            New-TbItem 'Grant access' 'grant'
            New-TbItem 'Remove an explicit entry' 'remove'
            New-TbItem 'Browse into a subfolder' 'sub'
            New-TbItem 'Go to parent folder' 'parent'
            New-TbItem 'Scan subfolders for broken inheritance / explicit entries' 'scan'
        )
        $c = Show-TbMenu -Title 'Folder permissions' -Header $hdr -Items $items
        if (-not $c) { return }
        Write-TbTitle "Folder permissions > $($c.Label)"
        if ($c.Value -eq 'sub') {
            $dirs = @(Get-ChildItem -LiteralPath $Path -Directory -Force -ErrorAction SilentlyContinue | Sort-Object Name)
            $d = Show-TbMenu -Title "Subfolders of $Path" -Items $dirs -LabelScript { param($x) $x.Name }
            if ($d) { $Path = $d.FullName }
            continue
        }
        if ($c.Value -eq 'parent') {
            $parent = Split-Path -Path $Path -Parent
            if ($parent) { $Path = $parent }
            continue
        }
        $action = $c.Value
        Invoke-TbSafely -Name $c.Label -ScriptBlock {
            switch ($action) {
                'view' { Show-TbResult -Title "Permissions: $Path" -InputObject ($rows | Select-Object Identity, Access, Rights, AppliesTo, Inherited) -ExportName 'acl' }
                'who' { Show-TbFolderWhoHasAccess -Path $Path -Rows $rows }
                'check' { Test-TbUserFolderAccess -Path $Path }
                'grant' { Grant-TbFolderAccess -Path $Path }
                'remove' { Remove-TbFolderAccess -Path $Path }
                'scan' { Find-TbBrokenInheritance -Path $Path }
            }
        }
    }
}

function Show-TbFolderWhoHasAccess {
    param([string]$Path, [object[]]$Rows)
    $ad = Get-TbADParams
    $dsid = $script:Tb.ADDomainSID
    $out = foreach ($r in $Rows) {
        $expanded = $false
        if ($script:Tb.ADAvailable -and $dsid -and $r.Sid -like "$dsid-*") {
            try {
                $obj = Get-ADObject @ad -Filter "objectSid -eq '$($r.Sid)'" -ErrorAction Stop
                if ($obj.ObjectClass -eq 'group') {
                    $expanded = $true
                    foreach ($m in @(Get-ADGroupMember @ad -Identity $obj.ObjectGUID -Recursive -ErrorAction Stop)) {
                        [pscustomobject]@{ User = $m.Name; SamAccountName = $m.SamAccountName; Via = $r.Identity; Access = $r.Access; Rights = $r.Rights; AppliesTo = $r.AppliesTo }
                    }
                }
            }
            catch { }
        }
        if (-not $expanded) {
            $via = '(direct)'
            if ($r.Sid -notlike "$dsid-*") { $via = '(local / well-known - not expanded)' }
            [pscustomobject]@{ User = $r.Identity; SamAccountName = ''; Via = $via; Access = $r.Access; Rights = $r.Rights; AppliesTo = $r.AppliesTo }
        }
    }
    Show-TbResult -Title "Who has access: $Path" -InputObject ($out | Sort-Object User, Via) -ExportName 'who-has-access'
}

function Test-TbUserFolderAccess {
    param([string]$Path)
    Assert-TbAD
    $ad = Get-TbADParams
    $u = Find-TbADUser -Prompt 'Check access for which user?'
    if (-not $u) { return }
    $full = Get-ADUser @ad -Identity $u.ObjectGUID -Properties tokenGroups
    $sids = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    [void]$sids.Add("$($full.SID.Value)")
    foreach ($s in $full.tokenGroups) { [void]$sids.Add("$($s.Value)") }
    foreach ($w in 'S-1-1-0', 'S-1-5-11', 'S-1-5-2') { [void]$sids.Add($w) }   # Everyone, Authenticated Users, Network

    $acl = Get-TbItemAcl $Path
    [int64]$allow = 0; [int64]$deny = 0
    $matched = foreach ($r in $acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])) {
        if (-not $sids.Contains($r.IdentityReference.Value)) { continue }
        $inhOnly = ([int]$r.PropagationFlags -band 2) -ne 0
        $rights = [int64]([int](ConvertTo-TbFileRights $r.FileSystemRights))
        if (-not $inhOnly) {
            if ("$($r.AccessControlType)" -eq 'Deny') { $deny = $deny -bor $rights } else { $allow = $allow -bor $rights }
        }
        [pscustomobject]@{
            Via = Resolve-TbSidName $r.IdentityReference.Value; Access = "$($r.AccessControlType)"
            Rights = "$(ConvertTo-TbFileRights $r.FileSystemRights)"; AppliesTo = Get-TbAppliesTo $r; Inherited = $r.IsInherited
        }
    }
    $effective = [System.Security.AccessControl.FileSystemRights][int](($allow -band (-bnot $deny)) -band 2032127)
    $e = [int]$effective -band 0x0F01FF    # ignore the Synchronize bit
    $summary = 'No access'
    if (($e -band 0x0F01FF) -eq 0x0F01FF) { $summary = 'Full control' }
    elseif (($e -band 0x0301BF) -eq 0x0301BF) { $summary = 'Modify' }
    elseif (($e -band 0x0200A9) -eq 0x0200A9) { $summary = 'Read & execute' }
    elseif (($e -band 0x020089) -eq 0x020089) { $summary = 'Read' }
    elseif ($e -ne 0) { $summary = 'Partial / special' }

    $lines = @(
        "User:      $($full.SamAccountName)",
        "Path:      $Path",
        "NTFS:      $summary   ($effective)",
        '',
        'Notes: based on domain group membership (tokenGroups). Share permissions and local groups on the',
        '       file server also apply - check Share permissions for the effective result over the network.',
        '',
        'Matching entries:'
    )
    if ($matched) { $lines += @(($matched | Format-Table -AutoSize | Out-String -Width 4096) -split "\r?\n") }
    else { $lines += '  (none)' }
    Show-TbPager -Title "Effective access: $($full.SamAccountName)" -Lines $lines -Data @($matched) -ExportName "access-$($full.SamAccountName)"
}

function Read-TbPrincipal {
    param([string]$Title = 'Who?')
    $kind = Read-TbChoice -Title $Title -Choices @('Domain user', 'Domain group', 'Type an account name (DOMAIN\name, BUILTIN\..., or local)')
    Write-TbTitle $Title
    if ($kind -eq 'Domain user') {
        $u = Find-TbADUser
        if (-not $u) { Stop-TbCancelled }
        return [pscustomobject]@{ Name = $u.SamAccountName; Sid = (New-Object System.Security.Principal.SecurityIdentifier("$($u.SID.Value)")) }
    }
    if ($kind -eq 'Domain group') {
        $g = Find-TbADGroup
        if (-not $g) { Stop-TbCancelled }
        return [pscustomobject]@{ Name = $g.Name; Sid = (New-Object System.Security.Principal.SecurityIdentifier("$($g.SID.Value)")) }
    }
    $n = Read-TbInput -Prompt 'Account name' -Mandatory
    $acct = New-Object System.Security.Principal.NTAccount($n)
    $sid = $acct.Translate([System.Security.Principal.SecurityIdentifier])
    return [pscustomobject]@{ Name = $n; Sid = $sid }
}

function Grant-TbFolderAccess {
    param([string]$Path)
    $who = Read-TbPrincipal -Title "Grant access to $Path"
    $level = Read-TbChoice -Title "Access level for $($who.Name)" -Choices @('Read', 'Read & execute', 'List folder contents', 'Modify', 'Full control', 'Write')
    $rights = switch ($level) {
        'Read' { 'Read' }
        'Read & execute' { 'ReadAndExecute' }
        'List folder contents' { 'ReadAndExecute' }
        'Modify' { 'Modify' }
        'Full control' { 'FullControl' }
        'Write' { 'Write' }
    }
    $applies = 'This folder, subfolders and files'
    $isDir = (Get-Item -LiteralPath $Path -Force) -is [System.IO.DirectoryInfo]
    if ($level -eq 'List folder contents') { $applies = 'This folder and subfolders' }
    elseif ($isDir) {
        $applies = Read-TbChoice -Title 'Applies to' -Choices @('This folder, subfolders and files', 'This folder only', 'This folder and subfolders', 'Subfolders and files only')
    }
    $inh = 'None'; $prop = 'None'
    if ($isDir) {
        switch ($applies) {
            'This folder, subfolders and files' { $inh = 'ContainerInherit,ObjectInherit' }
            'This folder and subfolders' { $inh = 'ContainerInherit' }
            'Subfolders and files only' { $inh = 'ContainerInherit,ObjectInherit'; $prop = 'InheritOnly' }
        }
    }
    Write-TbTitle 'Grant access'
    Write-Host "   Path:       $Path"
    Write-Host "   Who:        $($who.Name)"
    Write-Host "   Rights:     $level"
    Write-Host "   Applies to: $applies"
    if (-not (Read-TbConfirm 'Apply?' -DefaultYes)) { return }
    $acl = Get-TbItemAcl $Path
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($who.Sid, $rights, $inh, $prop, 'Allow')
    $acl.AddAccessRule($rule)
    Set-TbItemAcl $Path $acl
    Write-TbLog -Action 'Grant NTFS' -Target $Path -Detail "$($who.Name): $level ($applies)"
    Write-TbOk 'Permission added.'
    Wait-TbKey
}

function Remove-TbFolderAccess {
    param([string]$Path)
    $acl = Get-TbItemAcl $Path
    $rules = @($acl.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]))
    if ($rules.Count -eq 0) { Write-TbWarn 'No explicit entries on this item (everything is inherited).'; Wait-TbKey; return }
    $pick = @(Show-TbMenu -Title 'Explicit entries - Space to check the ones to remove' -Items $rules -MultiSelect -LabelScript {
            param($r) '{0,-40} {1,-6} {2,-28} {3}' -f (Resolve-TbSidName $r.IdentityReference.Value), $r.AccessControlType, (ConvertTo-TbFileRights $r.FileSystemRights), (Get-TbAppliesTo $r)
        })
    $pick = @($pick | Where-Object { $_ })
    if ($pick.Count -eq 0) { return }
    Write-TbTitle 'Remove permission entries'
    $pick | ForEach-Object { Write-Host "   - $(Resolve-TbSidName $_.IdentityReference.Value)  $($_.AccessControlType)  $(ConvertTo-TbFileRights $_.FileSystemRights)" }
    if (-not (Read-TbConfirm "Remove $($pick.Count) entr(ies)?")) { return }
    foreach ($r in $pick) { [void]$acl.RemoveAccessRuleSpecific($r) }
    Set-TbItemAcl $Path $acl
    Write-TbLog -Action 'Remove NTFS' -Target $Path -Detail (($pick | ForEach-Object { Resolve-TbSidName $_.IdentityReference.Value }) -join '; ')
    Write-TbOk 'Removed.'
    Wait-TbKey
}

function Find-TbBrokenInheritance {
    param([string]$Path)
    $depth = [int](Read-TbInput -Prompt 'How many levels deep' -Default '3' -Validate { param($v) $v -match '^\d+$' })
    Write-TbInfo 'Scanning... (Ctrl+C is not safe here - large trees can take a while)'
    $rows = foreach ($d in @(Get-ChildItem -LiteralPath $Path -Directory -Recurse -Depth $depth -Force -ErrorAction SilentlyContinue)) {
        try {
            $a = Get-Acl -LiteralPath $d.FullName
            $exp = @($a.Access | Where-Object { -not $_.IsInherited })
            if ($a.AreAccessRulesProtected -or $exp.Count -gt 0) {
                [pscustomobject]@{
                    Folder           = $d.FullName
                    InheritanceOff   = $a.AreAccessRulesProtected
                    ExplicitEntries  = $exp.Count
                    Explicit         = (($exp | ForEach-Object { "$($_.IdentityReference):$($_.FileSystemRights)" }) -join '; ')
                }
            }
        }
        catch { [pscustomobject]@{ Folder = $d.FullName; InheritanceOff = '?'; ExplicitEntries = '?'; Explicit = "ERROR: $($_.Exception.Message)" } }
    }
    Show-TbResult -Title "Folders under $Path with their own permissions" -InputObject $rows -ExportName 'acl-scan'
}

# ---------------------------------------------------------------- shares on the target

function Show-TbShareWorkspace {
    $all = Read-TbConfirm 'Include admin shares (C$, ADMIN$...)?'
    $shares = @(Invoke-TbTarget -ArgumentList $all -ScriptBlock {
            param($IncludeAdmin)
            Get-SmbShare -ErrorAction Stop | Where-Object { $IncludeAdmin -or -not $_.Special } |
                Select-Object Name, Path, Description, CurrentUsers
        })
    while ($true) {
        $s = Show-TbMenu -Title "Shares on $(Get-TbTargetName)" -Items $shares -LabelScript { param($x) '{0,-24} {1,-40} users:{2,-4} {3}' -f $x.Name, $x.Path, $x.CurrentUsers, $x.Description }
        if (-not $s) { return }
        $name = $s.Name
        Invoke-TbSafely -Name 'Share' -ScriptBlock {
            while ($true) {
                $acc = @(Invoke-TbTarget -ArgumentList $name -ScriptBlock { param($n) Get-SmbShareAccess -Name $n | Select-Object AccountName, AccessControlType, AccessRight })
                $hdr = @("Share: \\$(Get-TbTargetName)\$name  ->  $($s.Path)", '') + @($acc | ForEach-Object { '   {0,-40} {1,-6} {2}' -f $_.AccountName, $_.AccessControlType, $_.AccessRight }) + @('')
                $c = Show-TbMenu -Title "Share: $name" -Header $hdr -Items @(
                    New-TbItem 'Open NTFS permissions of the shared folder' 'ntfs'
                    New-TbItem 'Grant share access' 'grant'
                    New-TbItem 'Revoke share access' 'revoke'
                    New-TbItem 'Export share permissions' 'export'
                )
                if (-not $c) { return }
                Write-TbTitle "Share: $name > $($c.Label)"
                if ($c.Value -eq 'ntfs') {
                    $p = $s.Path
                    if (-not (Test-TbTargetIsLocal)) { $p = "\\$(Get-TbTargetName)\$name" }
                    Show-TbFolderWorkspace -Path $p
                }
                elseif ($c.Value -eq 'grant') {
                    $acct = Read-TbInput -Prompt 'Account (DOMAIN\name or Everyone)' -Mandatory
                    $right = Read-TbChoice -Title 'Share access' -Choices @('Read', 'Change', 'Full')
                    Write-TbTitle "Share: $name"
                    if (Read-TbConfirm "Grant $acct $right on $name?" -DefaultYes) {
                        Invoke-TbTarget -ArgumentList $name, $acct, $right -ScriptBlock { param($n, $a, $r) Grant-SmbShareAccess -Name $n -AccountName $a -AccessRight $r -Force | Out-Null }
                        Write-TbLog -Action 'Grant share' -Target "\\$(Get-TbTargetName)\$name" -Detail "$acct $right"
                    }
                }
                elseif ($c.Value -eq 'revoke') {
                    $pick = Show-TbMenu -Title 'Revoke which account?' -Items $acc -LabelScript { param($x) '{0,-40} {1}' -f $x.AccountName, $x.AccessRight }
                    if ($pick -and (Read-TbConfirm "Revoke $($pick.AccountName) on $name?")) {
                        Invoke-TbTarget -ArgumentList $name, $pick.AccountName -ScriptBlock { param($n, $a) Revoke-SmbShareAccess -Name $n -AccountName $a -Force | Out-Null }
                        Write-TbLog -Action 'Revoke share' -Target "\\$(Get-TbTargetName)\$name" -Detail $pick.AccountName
                    }
                }
                elseif ($c.Value -eq 'export') {
                    Show-TbResult -Title "Share permissions: $name" -InputObject $acc -ExportName "share-$name"
                }
            }
        }
    }
}

function Show-TbAllSharePermissions {
    $rows = Invoke-TbTarget -ScriptBlock {
        foreach ($s in Get-SmbShare | Where-Object { -not $_.Special }) {
            foreach ($a in Get-SmbShareAccess -Name $s.Name) {
                [pscustomobject]@{ Share = $s.Name; Path = $s.Path; Account = $a.AccountName; Type = "$($a.AccessControlType)"; Right = "$($a.AccessRight)" }
            }
        }
    }
    Show-TbResult -Title "Share permissions on $(Get-TbTargetName)" -InputObject $rows -ExportName 'share-permissions'
}

$c = 'Permissions & Access'
Register-TbAction -Category $c -Order 10 -Name 'Folder permissions (NTFS)' -Description 'View, who-has-access, grant, remove, browse' -Action { Show-TbFolderWorkspace }
Register-TbAction -Category $c -Order 20 -Requires AD -Name "Check a user's access to a folder" -Description 'Effective NTFS rights via group membership' -Action {
    $p = Read-TbInput -Prompt 'Folder path' -Mandatory -Validate { param($v) Test-Path -LiteralPath $v } -ValidateMessage 'Path not found.'
    Test-TbUserFolderAccess -Path $p
}
Register-TbAction -Category $c -Order 30 -Name 'Shares on target' -Description 'List shares, share + NTFS permissions, grant/revoke' -Action { Show-TbShareWorkspace }
Register-TbAction -Category $c -Order 40 -Name 'All share permissions on target' -Description 'One table of every share ACL' -Action { Show-TbAllSharePermissions }
Register-TbAction -Category $c -Order 50 -Name 'Scan for broken inheritance' -Description 'Folders with their own explicit permissions' -Action {
    $p = Read-TbInput -Prompt 'Root folder' -Mandatory -Validate { param($v) Test-Path -LiteralPath $v } -ValidateMessage 'Path not found.'
    Find-TbBrokenInheritance -Path $p
}
Register-TbAction -Category $c -Order 60 -Requires AD -Name 'Privileged group audit' -Description 'Same as AD Groups > Privileged group audit' -Action { Show-TbPrivilegedGroups }
