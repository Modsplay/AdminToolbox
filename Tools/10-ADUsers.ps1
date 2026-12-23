# AD user tools: find / user workspace, new, clone, offboard, bulk create, reports.

$script:TbUserProps = @(
    'DisplayName', 'GivenName', 'Surname', 'mail', 'UserPrincipalName', 'Department', 'Title', 'Company',
    'Office', 'Manager', 'Description', 'telephoneNumber', 'mobile', 'EmployeeID', 'Enabled', 'LockedOut',
    'LastLogonDate', 'PasswordLastSet', 'PasswordExpired', 'PasswordNeverExpires', 'CannotChangePassword',
    'AccountExpirationDate', 'badPwdCount', 'LastBadPasswordAttempt', 'whenCreated', 'whenChanged', 'MemberOf',
    'HomeDirectory', 'HomeDrive', 'ScriptPath', 'CanonicalName', 'msDS-UserPasswordExpiryTimeComputed', 'PrimaryGroup'
)

# ---------------------------------------------------------------- lookup helpers

function Find-TbADUser {
    param(
        [string]$Prompt = 'Find user (name, username or email; * wildcards ok)',
        [string]$Search,
        [switch]$Multi
    )
    Assert-TbAD
    $ad = Get-TbADSearchParams
    if (-not $Search) { $Search = Read-TbInput -Prompt $Prompt -Mandatory }
    if ($Search -match '\*') {
        $v = (ConvertTo-TbLdapValue $Search) -replace '\\2a', '*'
        $filter = "(&(objectCategory=person)(objectClass=user)(|(sAMAccountName=$v)(displayName=$v)(mail=$v)(userPrincipalName=$v)(sn=$v)(givenName=$v)))"
    }
    else {
        $filter = "(&(objectCategory=person)(objectClass=user)(anr=$(ConvertTo-TbLdapValue $Search)))"
    }
    $users = @(Get-ADUser @ad -LDAPFilter $filter -Properties DisplayName, Department, Title, Enabled, LockedOut, mail -ResultSetSize $script:Tb.Config.AD.ResultLimit | Sort-Object DisplayName, SamAccountName)
    if ($users.Count -eq 0) { Write-TbWarn "No users match '$Search'."; Wait-TbKey; return }
    if ($users.Count -eq 1 -and -not $Multi) { return $users[0] }
    $title = "Users matching '$Search' ($($users.Count))"
    if ($Multi) { return @(Show-TbMenu -Title $title -Items $users -MultiSelect -LabelScript { param($u) Format-TbUserLabel $u }) }
    return (Show-TbMenu -Title $title -Items $users -LabelScript { param($u) Format-TbUserLabel $u })
}

function Format-TbUserLabel($u) {
    $state = ''
    if ($u.Enabled -eq $false) { $state = 'DISABLED' } elseif ($u.LockedOut) { $state = 'LOCKED' }
    $name = $u.DisplayName
    if (-not $name) { $name = $u.Name }
    return ('{0,-30} {1,-22} {2,-24} {3,-24} {4}' -f (Limit-TbText $name 30), (Limit-TbText $u.SamAccountName 22),
        (Limit-TbText $u.Department 24), (Limit-TbText $u.Title 24), $state)
}

function Get-TbADUserFull($Identity) {
    $ad = Get-TbADParams
    return (Get-ADUser @ad -Identity $Identity -Properties $script:TbUserProps -ErrorAction Stop)
}

function Get-TbUserState($u) {
    $s = @()
    if ($u.Enabled -eq $false) { $s += 'DISABLED' } else { $s += 'Enabled' }
    if ($u.LockedOut) { $s += 'LOCKED OUT' }
    if ($u.PasswordExpired) { $s += 'PWD EXPIRED' }
    if ($u.AccountExpirationDate -and $u.AccountExpirationDate -lt (Get-Date)) { $s += 'ACCOUNT EXPIRED' }
    return ($s -join ', ')
}

function Get-TbPasswordExpiry($u) {
    if ($u.PasswordNeverExpires) { return 'never (policy)' }
    $raw = $u.'msDS-UserPasswordExpiryTimeComputed'
    if (-not $raw -or $raw -eq 0 -or $raw -ge 9223372036854775807) { return 'n/a' }
    try { return Format-TbDate ([datetime]::FromFileTime([int64]$raw)) } catch { return 'n/a' }
}

function Select-TbADOU {
    param([string]$Title = 'Pick an OU', [string]$Default)
    Assert-TbAD
    $ad = Get-TbADParams
    $ous = @(Get-ADOrganizationalUnit @ad -Filter * -Properties CanonicalName | Sort-Object CanonicalName |
            ForEach-Object { [pscustomobject]@{ Label = $_.CanonicalName; DN = $_.DistinguishedName } })
    try {
        $d = Get-ADDomain @ad
        $ous = @([pscustomobject]@{ Label = "$($d.DNSRoot)/Users (default container)"; DN = $d.UsersContainer }) + $ous
    }
    catch { }
    $hdr = @()
    if ($Default) { $hdr = @("Current/default: $Default") }
    $pick = Show-TbMenu -Title $Title -Items $ous -Header $hdr
    if (-not $pick) { return }
    return $pick.DN
}

function Test-TbSamExists([string]$Sam) {
    $ad = Get-TbADParams
    return [bool](Get-ADObject @ad -LDAPFilter "(sAMAccountName=$(ConvertTo-TbLdapValue $Sam))")
}

function Test-TbUpnExists([string]$Upn) {
    $ad = Get-TbADParams
    return [bool](Get-ADObject @ad -LDAPFilter "(userPrincipalName=$(ConvertTo-TbLdapValue $Upn))")
}

function ConvertTo-TbSam([string]$Text) {
    $norm = $Text.Normalize([Text.NormalizationForm]::FormD)
    $sb = New-Object System.Text.StringBuilder
    foreach ($c in $norm.ToCharArray()) {
        if ([Globalization.CharUnicodeInfo]::GetUnicodeCategory($c) -ne [Globalization.UnicodeCategory]::NonSpacingMark) { [void]$sb.Append($c) }
    }
    $s = ($sb.ToString() -replace '[^a-zA-Z0-9\.\-_]', '').ToLower().Trim('.')
    if ($s.Length -gt 20) { $s = $s.Substring(0, 20).TrimEnd('.') }
    return $s
}

function Get-TbUniqueSam([string]$Base) {
    if (-not $Base) { return '' }
    if (-not (Test-TbSamExists $Base)) { return $Base }
    for ($i = 2; $i -lt 100; $i++) {
        $suffix = "$i"
        $stem = $Base
        if (($stem.Length + $suffix.Length) -gt 20) { $stem = $stem.Substring(0, 20 - $suffix.Length) }
        if (-not (Test-TbSamExists ($stem + $suffix))) { return ($stem + $suffix) }
    }
    return $Base
}

function Expand-TbFormat([string]$Format, [hashtable]$Tokens) {
    $r = $Format
    foreach ($k in $Tokens.Keys) { $r = $r.Replace("{$k}", [string]$Tokens[$k]) }
    return $r
}

# Prompts for the name / username / UPN / mail of a new account.
function Read-TbNewIdentity {
    param([string]$First, [string]$Last)
    $cfg = $script:Tb.Config.NewUser
    if (-not $First) { $First = Read-TbInput -Prompt 'First name' -Mandatory }
    if (-not $Last) { $Last = Read-TbInput -Prompt 'Last name' -Mandatory }
    $tok = @{ first = $First; last = $Last; f = $First.Substring(0, 1); l = $Last.Substring(0, 1) }
    $samDefault = Get-TbUniqueSam (ConvertTo-TbSam (Expand-TbFormat $cfg.SamFormat $tok))
    $sam = Read-TbInput -Prompt 'Username (sAMAccountName)' -Default $samDefault -Mandatory `
        -Validate { param($v) $v.Length -le 20 -and $v -notmatch '[\"/\\\[\]:;\|=,\+\*\?<>@ ]' -and -not (Test-TbSamExists $v) } `
        -ValidateMessage 'Must be 20 chars or fewer, no spaces/special characters, and not already in use.'
    $tok.sam = $sam
    $display = Read-TbInput -Prompt 'Display name' -Default (Expand-TbFormat $cfg.DisplayNameFormat $tok) -Mandatory
    $suffix = $cfg.UpnSuffix
    if (-not $suffix) { $suffix = $script:Tb.ADDomain }
    $upn = Read-TbInput -Prompt 'UPN' -Default "$sam@$suffix" -Mandatory `
        -Validate { param($v) $v -match '^[^@\s]+@[^@\s]+$' -and -not (Test-TbUpnExists $v) } -ValidateMessage 'Invalid or already in use.'
    $mailDefault = ''
    if ($cfg.EmailFormat) { $mailDefault = Expand-TbFormat $cfg.EmailFormat $tok }
    $mail = Read-TbInput -Prompt "Email ('-' for none)" -Default $mailDefault
    return @{ First = $First; Last = $Last; Sam = $sam; Display = $display; Upn = $upn; Mail = $mail }
}

# Creates the account, home folder and group memberships. Shared by New / Clone / Bulk.
function New-TbADUserCore {
    param(
        [Parameter(Mandatory)][hashtable]$Identity,
        [Parameter(Mandatory)][string]$OU,
        [hashtable]$Attributes = @{},
        [string]$HomeDirectory,
        [string]$HomeDrive,
        [object[]]$Groups = @(),
        [string]$Password,
        [switch]$Quiet
    )
    $ad = Get-TbADParams
    $cfg = $script:Tb.Config.NewUser
    if (-not $Password) { $Password = New-TbPassword -Length $cfg.PasswordLength }
    $sec = ConvertTo-SecureString $Password -AsPlainText -Force

    $cn = $Identity.Display
    if (Get-ADObject @ad -LDAPFilter "(cn=$(ConvertTo-TbLdapValue $cn))" -SearchBase $OU -SearchScope OneLevel) {
        $cn = "$($Identity.Display) ($($Identity.Sam))"
    }

    $p = @{
        Name                  = $cn
        SamAccountName        = $Identity.Sam
        UserPrincipalName     = $Identity.Upn
        GivenName             = $Identity.First
        Surname               = $Identity.Last
        DisplayName           = $Identity.Display
        Path                  = $OU
        AccountPassword       = $sec
        Enabled               = $true
        ChangePasswordAtLogon = [bool]$cfg.ChangePasswordAtLogon
        PassThru              = $true
        ErrorAction           = 'Stop'
    }
    if ($Identity.Mail) { $p.EmailAddress = $Identity.Mail }
    if ($HomeDirectory) { $p.HomeDirectory = $HomeDirectory; if ($HomeDrive) { $p.HomeDrive = $HomeDrive } }
    foreach ($k in $Attributes.Keys) { if ($null -ne $Attributes[$k] -and "$($Attributes[$k])" -ne '') { $p[$k] = $Attributes[$k] } }

    $new = New-ADUser @ad @p
    Write-TbLog -Action 'Create user' -Target $Identity.Sam -Detail "OU=$OU"
    if (-not $Quiet) { Write-TbOk "Created $($Identity.Sam) in $OU" }

    $results = @()
    if ($HomeDirectory -and $cfg.CreateHomeFolder) {
        try {
            New-TbHomeFolder -Path $HomeDirectory -Sid "$($new.SID.Value)"
            $results += [pscustomobject]@{ Item = "Home folder $HomeDirectory"; Result = 'Created / Modify granted' }
        }
        catch { $results += [pscustomobject]@{ Item = "Home folder $HomeDirectory"; Result = "FAILED: $($_.Exception.Message)" } }
    }
    $results += @(Add-TbUserToGroupList -MemberDN $new.DistinguishedName -MemberName $Identity.Sam -Groups $Groups)

    return [pscustomobject]@{ User = $new; Password = $Password; Results = $results }
}

function New-TbHomeFolder {
    param([string]$Path, [string]$Sid)
    if (-not (Test-Path -LiteralPath $Path)) { $null = New-Item -ItemType Directory -Path $Path -Force -ErrorAction Stop }
    $acl = Get-TbItemAcl $Path
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
        (New-Object System.Security.Principal.SecurityIdentifier($Sid)), 'Modify', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
    $acl.AddAccessRule($rule)
    Set-TbItemAcl $Path $acl
}

function Add-TbUserToGroupList {
    param([string]$MemberDN, [string]$MemberName, [object[]]$Groups = @())
    $ad = Get-TbADParams
    foreach ($g in $Groups) {
        if ($null -eq $g) { continue }
        if ($g -is [string]) { $gid = $g; $gname = $g }
        elseif ($g.DN) { $gid = $g.DN; $gname = $g.Name }
        else { $gid = $g.DistinguishedName; $gname = $g.Name }
        try {
            Add-ADGroupMember @ad -Identity $gid -Members $MemberDN -ErrorAction Stop
            Write-TbLog -Action 'Add to group' -Target $MemberName -Detail $gname
            [pscustomobject]@{ Item = $gname; Result = 'Added' }
        }
        catch {
            [pscustomobject]@{ Item = $gname; Result = "FAILED: $($_.Exception.Message)" }
        }
    }
}

function Remove-TbUserFromGroupList {
    param([string]$MemberDN, [string]$MemberName, [object[]]$Groups = @())
    $ad = Get-TbADParams
    foreach ($g in $Groups) {
        try {
            Remove-ADGroupMember @ad -Identity $g.DN -Members $MemberDN -Confirm:$false -ErrorAction Stop
            Write-TbLog -Action 'Remove from group' -Target $MemberName -Detail $g.Name
            [pscustomobject]@{ Item = $g.Name; Result = 'Removed' }
        }
        catch { [pscustomobject]@{ Item = $g.Name; Result = "FAILED: $($_.Exception.Message)" } }
    }
}

function ConvertTo-TbGroupRef([string[]]$DNs) {
    return @($DNs | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ Name = (ConvertFrom-TbDN $_); DN = $_ } } | Sort-Object Name)
}

function Test-TbProtectedGroup([string]$Name) {
    return (@($script:Tb.Config.AD.ProtectedGroups) -contains $Name)
}

# ---------------------------------------------------------------- user workspace

function Show-TbADUserWorkspace {
    param($User)
    Assert-TbAD
    if (-not $User) { $User = Find-TbADUser; if (-not $User) { return } }
    $guid = $User.ObjectGUID
    while ($true) {
        $u = Get-TbADUserFull $guid
        $hdr = @(
            "$($u.DisplayName)  <$($u.SamAccountName)>  $($u.UserPrincipalName)",
            "Title: $($u.Title)   Dept: $($u.Department)   Office: $($u.Office)   Mgr: $(ConvertFrom-TbDN $u.Manager)",
            "Status: $(Get-TbUserState $u)   Bad pwd count: $($u.badPwdCount)",
            "Last logon: $(Format-TbDate $u.LastLogonDate)   Pwd set: $(Format-TbDate $u.PasswordLastSet)   Pwd expires: $(Get-TbPasswordExpiry $u)",
            "Location: $($u.CanonicalName)   Direct groups: $(@($u.MemberOf).Count)",
            ''
        )
        $items = @()
        if ($u.LockedOut) { $items += New-TbItem 'Unlock account' 'unlock' }
        $items += New-TbItem 'Reset password' 'reset'
        $items += New-TbItem 'Group memberships (direct)' 'groups'
        $items += New-TbItem 'Group memberships (effective / nested)' 'effective'
        $items += New-TbItem 'Add to group(s)' 'addgroup'
        $items += New-TbItem 'Remove from group(s)' 'removegroup'
        $items += New-TbItem 'Copy groups from another user' 'copygroups'
        $items += New-TbItem 'Compare groups with another user' 'compare'
        $items += New-TbItem 'Edit attributes (title, dept, manager, phone...)' 'edit'
        $items += New-TbItem 'All details' 'details'
        if ($u.Enabled) { $items += New-TbItem 'Disable / offboard' 'disable' }
        else { $items += New-TbItem 'Enable account' 'enable' }
        $items += New-TbItem 'Set account expiration' 'expire'
        $items += New-TbItem 'Schedule disable (date / time)' 'scheddisable'
        $items += New-TbItem 'Move to another OU' 'move'
        $items += New-TbItem 'Find lockout source (PDC events)' 'locksource'
        $items += New-TbItem 'Clone this user to a new account' 'clone'
        $items += New-TbItem 'Exchange mailbox (on-prem or Exchange Online)' 'mailbox'

        $c = Show-TbMenu -Title "User: $($u.SamAccountName)" -Header $hdr -Items $items
        if (-not $c) { return }
        Write-TbTitle "User: $($u.SamAccountName) > $($c.Label)"
        $action = $c.Value
        Invoke-TbSafely -Name $c.Label -ScriptBlock {
            switch ($action) {
                'unlock' { Unlock-TbADUser $u }
                'reset' { Reset-TbADUserPassword $u }
                'groups' { Show-TbResult -Title "Direct groups of $($u.SamAccountName)" -ExportName "$($u.SamAccountName)-groups" -InputObject (Get-TbADUserGroupRows $u) }
                'effective' { Show-TbResult -Title "Effective groups of $($u.SamAccountName)" -ExportName "$($u.SamAccountName)-effective-groups" -InputObject (Get-TbADEffectiveGroups $u) }
                'addgroup' { Add-TbADUserGroupsInteractive $u }
                'removegroup' { Remove-TbADUserGroupsInteractive $u }
                'copygroups' { Copy-TbADUserGroups -Target $u }
                'compare' { Compare-TbADUserGroups -A $u }
                'edit' { Edit-TbADUserAttributes $u }
                'details' { Show-TbResult -Title "Details: $($u.SamAccountName)" -List -InputObject ($u | Select-Object -Property * -ExcludeProperty MemberOf, PropertyNames, AddedProperties, RemovedProperties, ModifiedProperties, PropertyCount, nTSecurityDescriptor) }
                'disable' { Disable-TbADUser $u }
                'enable' { Enable-TbADUser $u }
                'expire' { Set-TbADUserExpiration $u }
                'scheddisable' { Set-TbScheduledDisable -Users @($u) }
                'move' { Move-TbADUserOU $u }
                'locksource' { Find-TbLockoutSource $u }
                'clone' { New-TbADUserClone -Source $u }
                'mailbox' { Show-TbMailboxForADUser $u }
            }
        }
    }
}

function Get-TbADUserGroupRows($u) {
    $ad = Get-TbADParams
    foreach ($dn in @($u.MemberOf)) {
        try {
            $g = Get-ADGroup @ad -Identity $dn -Properties Description
            [pscustomobject]@{ Group = $g.Name; Scope = $g.GroupScope; Category = $g.GroupCategory; Description = $g.Description }
        }
        catch { [pscustomobject]@{ Group = (ConvertFrom-TbDN $dn); Scope = ''; Category = ''; Description = '(could not read)' } }
    }
    if ($u.PrimaryGroup) { [pscustomobject]@{ Group = (ConvertFrom-TbDN $u.PrimaryGroup); Scope = 'Global'; Category = 'Security'; Description = '(primary group)' } }
}

function Get-TbADEffectiveGroups($u) {
    $ad = Get-TbADParams
    $direct = @($u.MemberOf)
    $dn = ConvertTo-TbLdapValue $u.DistinguishedName
    Get-ADGroup @ad -LDAPFilter "(member:1.2.840.113556.1.4.1941:=$dn)" -Properties Description |
        Sort-Object Name |
        ForEach-Object {
            $via = 'nested'
            if ($direct -contains $_.DistinguishedName) { $via = 'direct' }
            [pscustomobject]@{ Group = $_.Name; Membership = $via; Scope = $_.GroupScope; Category = $_.GroupCategory; Description = $_.Description }
        }
}

function Unlock-TbADUser($u) {
    $ad = Get-TbADParams
    Unlock-ADAccount @ad -Identity $u.ObjectGUID -ErrorAction Stop
    Write-TbLog -Action 'Unlock' -Target $u.SamAccountName
    Write-TbOk "Unlocked $($u.SamAccountName)."
    Wait-TbKey
}

function Reset-TbADUserPassword($u) {
    $ad = Get-TbADParams
    $mode = Read-TbChoice -Title "Reset password: $($u.SamAccountName)" -Choices @('Generate a random password', 'Type a password')
    Write-TbTitle "Reset password: $($u.SamAccountName)"
    $plain = $null
    if ($mode -like 'Generate*') {
        $plain = New-TbPassword -Length $script:Tb.Config.NewUser.PasswordLength
        $sec = ConvertTo-SecureString $plain -AsPlainText -Force
    }
    else { $sec = Read-TbInput -Prompt 'New password' -AsSecure -Mandatory }
    $must = Read-TbConfirm 'Require change at next logon?' -DefaultYes
    Set-ADAccountPassword @ad -Identity $u.ObjectGUID -Reset -NewPassword $sec -ErrorAction Stop
    if ($must -and $u.PasswordNeverExpires) { Write-TbWarn 'PasswordNeverExpires is set, so "change at next logon" was skipped.' }
    else { Set-ADUser @ad -Identity $u.ObjectGUID -ChangePasswordAtLogon $must -ErrorAction Stop }
    if ($u.LockedOut) { Unlock-ADAccount @ad -Identity $u.ObjectGUID; Write-TbOk 'Account unlocked.' }
    Write-TbLog -Action 'Reset password' -Target $u.SamAccountName -Detail "ChangeAtLogon=$must"
    Write-TbOk 'Password reset.'
    if ($plain) { Show-TbSecret 'New password' $plain }
    Wait-TbKey
}

function Add-TbADUserGroupsInteractive($u) {
    $groups = @(Find-TbADGroup -Multi -Prompt 'Search groups to add (name; * wildcards ok)')
    if ($groups.Count -eq 0) { return }
    $current = @($u.MemberOf)
    $groups = @($groups | Where-Object { $current -notcontains $_.DistinguishedName })
    if ($groups.Count -eq 0) { Write-TbWarn 'User is already in all of those groups.'; Wait-TbKey; return }
    Write-TbTitle "Add $($u.SamAccountName) to groups"
    $groups | ForEach-Object {
        $flag = ''
        if (Test-TbProtectedGroup $_.Name) { $flag = '   <-- PRIVILEGED GROUP' }
        Write-Host "   + $($_.Name)$flag"
    }
    if (-not (Read-TbConfirm "Add $($u.SamAccountName) to $($groups.Count) group(s)?" -DefaultYes)) { return }
    $r = @(Add-TbUserToGroupList -MemberDN $u.DistinguishedName -MemberName $u.SamAccountName -Groups $groups)
    Show-TbResult -Title 'Add to groups' -InputObject $r
}

function Remove-TbADUserGroupsInteractive($u) {
    $refs = ConvertTo-TbGroupRef $u.MemberOf
    if ($refs.Count -eq 0) { Write-TbWarn 'User has no direct group memberships (besides the primary group).'; Wait-TbKey; return }
    $pick = @(Show-TbMenu -Title "Remove $($u.SamAccountName) from... (Space to check)" -Items $refs -MultiSelect -LabelScript { param($g) $g.Name })
    if ($pick.Count -eq 0) { return }
    Write-TbTitle "Remove $($u.SamAccountName) from groups"
    $pick | ForEach-Object { Write-Host "   - $($_.Name)" }
    if (-not (Read-TbConfirm "Remove from $($pick.Count) group(s)?")) { return }
    $r = @(Remove-TbUserFromGroupList -MemberDN $u.DistinguishedName -MemberName $u.SamAccountName -Groups $pick)
    Show-TbResult -Title 'Remove from groups' -InputObject $r
}

function Copy-TbADUserGroups {
    param($Target, $Source)
    $ad = Get-TbADParams
    if (-not $Target) { $Target = Find-TbADUser -Prompt 'User to copy groups TO'; if (-not $Target) { return } }
    if (-not $Source) { $Source = Find-TbADUser -Prompt 'User to copy groups FROM'; if (-not $Source) { return } }
    $t = Get-ADUser @ad -Identity $Target.ObjectGUID -Properties MemberOf
    $s = Get-ADUser @ad -Identity $Source.ObjectGUID -Properties MemberOf
    $have = @($t.MemberOf)
    $missing = @(ConvertTo-TbGroupRef $s.MemberOf | Where-Object { $have -notcontains $_.DN -and -not (Test-TbProtectedGroup $_.Name) })
    if ($missing.Count -eq 0) { Write-TbOk "$($t.SamAccountName) already has every (non-privileged) group $($s.SamAccountName) has."; Wait-TbKey; return }
    $pick = @(Show-TbMenu -Title "Groups $($s.SamAccountName) has that $($t.SamAccountName) doesn't (uncheck to skip)" -Items $missing -MultiSelect -PreSelectAll -LabelScript { param($g) $g.Name })
    if ($pick.Count -eq 0) { return }
    Write-TbTitle 'Copy groups'
    if (-not (Read-TbConfirm "Add $($t.SamAccountName) to $($pick.Count) group(s)?" -DefaultYes)) { return }
    $r = @(Add-TbUserToGroupList -MemberDN $t.DistinguishedName -MemberName $t.SamAccountName -Groups $pick)
    Show-TbResult -Title "Copy groups $($s.SamAccountName) -> $($t.SamAccountName)" -InputObject $r
}

function Compare-TbADUserGroups {
    param($A, $B)
    $ad = Get-TbADParams
    if (-not $A) { $A = Find-TbADUser -Prompt 'First user'; if (-not $A) { return } }
    if (-not $B) { $B = Find-TbADUser -Prompt "Compare $($A.SamAccountName) with which user?"; if (-not $B) { return } }
    $ua = Get-ADUser @ad -Identity $A.ObjectGUID -Properties MemberOf
    $ub = Get-ADUser @ad -Identity $B.ObjectGUID -Properties MemberOf
    $ga = @($ua.MemberOf); $gb = @($ub.MemberOf)
    $all = @($ga + $gb | Sort-Object -Unique)
    $na = $ua.SamAccountName; $nb = $ub.SamAccountName
    $rows = foreach ($dn in $all) {
        $inA = $ga -contains $dn; $inB = $gb -contains $dn
        $status = 'Both'
        if ($inA -and -not $inB) { $status = "Only $na" } elseif ($inB -and -not $inA) { $status = "Only $nb" }
        $row = [ordered]@{ Status = $status; Group = (ConvertFrom-TbDN $dn) }
        $row[$na] = ''; if ($inA) { $row[$na] = 'X' }
        $row[$nb] = ''; if ($inB) { $row[$nb] = 'X' }
        [pscustomobject]$row
    }
    $sortKey = { if ($_.Status -eq 'Both') { 2 } else { 1 } }
    $rows = @($rows | Sort-Object -Property @(@{ Expression = $sortKey }, 'Status', 'Group'))
    Show-TbResult -Title "Group comparison: $na vs $nb" -InputObject $rows -ExportName "compare-$na-$nb"

    $onlyB = @($rows | Where-Object { $_.Status -eq "Only $nb" })
    if ($onlyB.Count -gt 0) {
        Write-TbTitle 'Group comparison'
        if (Read-TbConfirm "Give $na the $($onlyB.Count) group(s) only $nb has?") { Copy-TbADUserGroups -Target $ua -Source $ub }
    }
}

function Edit-TbADUserAttributes($u) {
    $ad = Get-TbADParams
    # Label, Set-ADUser parameter, property name on the user object
    $fields = @(
        @('Display name', 'DisplayName', 'DisplayName'), @('Title', 'Title', 'Title'), @('Department', 'Department', 'Department'),
        @('Company', 'Company', 'Company'), @('Office', 'Office', 'Office'), @('Description', 'Description', 'Description'),
        @('Office phone', 'OfficePhone', 'telephoneNumber'), @('Mobile', 'MobilePhone', 'mobile'),
        @('Email', 'EmailAddress', 'mail'), @('Employee ID', 'EmployeeID', 'EmployeeID'), @('Manager', 'Manager', 'Manager')
    )
    while ($true) {
        $cur = Get-TbADUserFull $u.ObjectGUID
        $items = @($fields | ForEach-Object {
                $val = $cur.($_[2])
                if ($_[1] -eq 'Manager') { $val = ConvertFrom-TbDN $val }
                [pscustomobject]@{ Label = ('{0,-14} {1}' -f $_[0], $val); Field = $_ }
            })
        $pick = Show-TbMenu -Title "Edit $($cur.SamAccountName) - pick a field (Esc when done)" -Items $items
        if (-not $pick) { return }
        $f = $pick.Field
        Write-TbTitle "Edit $($cur.SamAccountName): $($f[0])"
        if ($f[1] -eq 'Manager') {
            $m = Find-TbADUser -Prompt "New manager ('-' to clear)"
            if (-not $m) { continue }
            Set-ADUser @ad -Identity $cur.ObjectGUID -Manager $m.DistinguishedName -ErrorAction Stop
            Write-TbLog -Action 'Set attribute' -Target $cur.SamAccountName -Detail "Manager=$($m.SamAccountName)"
            continue
        }
        $old = "$($cur.($f[2]))"
        Write-TbInfo "Current: $old"
        $new = Read-TbInput -Prompt "New value (Enter = keep, '-' = clear)" -Default $old
        if ($new -eq $old) { continue }
        $p = @{ Identity = $cur.ObjectGUID; ErrorAction = 'Stop' }
        if ($new) { $p[$f[1]] = $new } else { $p[$f[1]] = $null }
        Set-ADUser @ad @p
        Write-TbLog -Action 'Set attribute' -Target $cur.SamAccountName -Detail "$($f[1]): '$old' -> '$new'"
        Write-TbOk 'Saved.'
    }
}

function Enable-TbADUser($u) {
    $ad = Get-TbADParams
    Enable-ADAccount @ad -Identity $u.ObjectGUID -ErrorAction Stop
    Write-TbLog -Action 'Enable' -Target $u.SamAccountName
    Write-TbOk "Enabled $($u.SamAccountName)."
    if (Read-TbConfirm 'Reset the password too?') { Reset-TbADUserPassword (Get-TbADUserFull $u.ObjectGUID) } else { Wait-TbKey }
}

function Disable-TbADUser($u) {
    $ad = Get-TbADParams
    $cfg = $script:Tb.Config.Offboard
    $sam = $u.SamAccountName
    Write-TbInfo "Offboarding $($u.DisplayName) ($sam)"
    $reason = Read-TbInput -Prompt "Reason / ticket # ('-' for none)"
    $doReset = Read-TbConfirm 'Reset password to a random value?' -DefaultYes:([bool]$cfg.ResetPassword)
    $doGroups = $false
    if (@($u.MemberOf).Count -gt 0) { $doGroups = Read-TbConfirm "Remove from all $(@($u.MemberOf).Count) groups (list is logged first)?" -DefaultYes:([bool]$cfg.RemoveGroups) }
    $doDesc = Read-TbConfirm 'Stamp the description with date/tech/reason?' -DefaultYes:([bool]$cfg.StampDescription)
    $doMove = $false
    if ($cfg.DisabledOU) { $doMove = Read-TbConfirm "Move to $($cfg.DisabledOU)?" -DefaultYes }
    $doMailbox = $false
    if ($script:Tb.ExConnected) { $doMailbox = Read-TbConfirm 'Also offboard the mailbox afterwards (shared / hide / auto-reply / delegate)?' -DefaultYes }
    if (-not (Read-TbConfirm "Disable $sam now?")) { return }

    $log = @()
    Disable-ADAccount @ad -Identity $u.ObjectGUID -ErrorAction Stop
    Write-TbLog -Action 'Disable' -Target $sam -Detail $reason
    $log += [pscustomobject]@{ Item = 'Disable account'; Result = 'Done' }

    if ($doReset) {
        try {
            Set-ADAccountPassword @ad -Identity $u.ObjectGUID -Reset -NewPassword (ConvertTo-SecureString (New-TbPassword -Length 24) -AsPlainText -Force) -ErrorAction Stop
            $log += [pscustomobject]@{ Item = 'Random password'; Result = 'Done' }
        }
        catch { $log += [pscustomobject]@{ Item = 'Random password'; Result = "FAILED: $($_.Exception.Message)" } }
    }
    if ($doGroups) {
        $refs = ConvertTo-TbGroupRef $u.MemberOf
        Write-TbLog -Action 'Offboard group snapshot' -Target $sam -Detail (($refs | ForEach-Object { $_.Name }) -join '; ')
        $log += @(Remove-TbUserFromGroupList -MemberDN $u.DistinguishedName -MemberName $sam -Groups $refs)
    }
    if ($doDesc) {
        $stamp = "Disabled $(Get-Date -Format 'yyyy-MM-dd') by $env:USERNAME"
        if ($reason) { $stamp += ": $reason" }
        if ($u.Description) { $stamp += " | was: $($u.Description)" }
        if ($stamp.Length -gt 1024) { $stamp = $stamp.Substring(0, 1024) }
        Set-ADUser @ad -Identity $u.ObjectGUID -Description $stamp
        $log += [pscustomobject]@{ Item = 'Description'; Result = $stamp }
    }
    if ($doMove) {
        try {
            Move-ADObject @ad -Identity $u.ObjectGUID -TargetPath $cfg.DisabledOU -ErrorAction Stop
            Write-TbLog -Action 'Move' -Target $sam -Detail $cfg.DisabledOU
            $log += [pscustomobject]@{ Item = 'Move'; Result = $cfg.DisabledOU }
        }
        catch { $log += [pscustomobject]@{ Item = 'Move'; Result = "FAILED: $($_.Exception.Message)" } }
    }
    Show-TbResult -Title "Offboard $sam" -InputObject $log -ExportName "offboard-$sam"
    if ($doMailbox) {
        Write-TbTitle "Offboard mailbox: $sam"
        Invoke-TbSafely -Name 'Mailbox offboard' -ScriptBlock {
            $mid = "$($u.DistinguishedName)"
            if (Test-TbExOnline) { $mid = "$((Get-ADUser @ad -Identity $u.ObjectGUID -Properties UserPrincipalName).UserPrincipalName)" }
            $mbx = Get-Mailbox -Identity $mid -ErrorAction Stop
            $mgr = ''
            $full = Get-ADUser @ad -Identity $u.ObjectGUID -Properties Manager
            if ($full.Manager) {
                $mgr = "$($full.Manager)"
                if (Test-TbExOnline) { $mgr = "$((Get-ADUser @ad -Identity $full.Manager -Properties UserPrincipalName).UserPrincipalName)" }
            }
            Invoke-TbMailboxOffboard -Mbx $mbx -Manager $mgr
        }
    }
}

function Set-TbADUserExpiration($u) {
    $ad = Get-TbADParams
    Write-TbInfo "Current expiration: $(Format-TbDate $u.AccountExpirationDate)"
    $d = Read-TbDate -Prompt 'Expire at end of (yyyy-MM-dd)' -AllowNever
    if ($null -eq $d) {
        Clear-ADAccountExpiration @ad -Identity $u.ObjectGUID -ErrorAction Stop
        Write-TbLog -Action 'Clear expiration' -Target $u.SamAccountName
        Write-TbOk 'Expiration cleared.'
    }
    else {
        $when = $d.Date.AddDays(1)
        Set-ADAccountExpiration @ad -Identity $u.ObjectGUID -DateTime $when -ErrorAction Stop
        Write-TbLog -Action 'Set expiration' -Target $u.SamAccountName -Detail (Format-TbDate $when)
        Write-TbOk "Account expires $(Format-TbDate $when)."
    }
    Wait-TbKey
}

function Move-TbADUserOU($u) {
    $ad = Get-TbADParams
    $ou = Select-TbADOU -Title "Move $($u.SamAccountName) to..." -Default (Get-TbParentDN $u.DistinguishedName)
    if (-not $ou) { return }
    Write-TbTitle 'Move user'
    if (-not (Read-TbConfirm "Move $($u.SamAccountName) to $ou ?" -DefaultYes)) { return }
    Move-ADObject @ad -Identity $u.ObjectGUID -TargetPath $ou -ErrorAction Stop
    Write-TbLog -Action 'Move' -Target $u.SamAccountName -Detail $ou
    Write-TbOk 'Moved.'
    Wait-TbKey
}

function Find-TbLockoutSource($u) {
    $pdc = $script:Tb.ADPDC
    if (-not $pdc) { throw 'PDC emulator unknown.' }
    $hours = Read-TbInput -Prompt 'Look back how many hours' -Default '24' -Validate { param($v) $v -match '^\d+$' }
    Write-TbInfo "Reading Security log on $pdc (needs Event Log Readers or admin on the DC)..."
    $ms = [int64]$hours * 3600000
    $xp = "*[System[(EventID=4740) and TimeCreated[timediff(@SystemTime) <= $ms]] and EventData[Data[@Name='TargetUserName']='$($u.SamAccountName)']]"
    $p = @{ ComputerName = $pdc; LogName = 'Security'; FilterXPath = $xp; ErrorAction = 'Stop' }
    if ($script:Tb.ADCred) { $p.Credential = $script:Tb.ADCred }
    try { $ev = @(Get-WinEvent @p) }
    catch {
        if ($_.Exception.Message -match 'No events') { $ev = @() } else { throw }
    }
    $rows = $ev | ForEach-Object { [pscustomobject]@{ Time = $_.TimeCreated; User = $_.Properties[0].Value; CallerComputer = $_.Properties[1].Value } }
    Show-TbResult -Title "Lockouts of $($u.SamAccountName) (from $pdc)" -InputObject $rows -ExportName "lockouts-$($u.SamAccountName)"
}

# ---------------------------------------------------------------- new / clone / bulk

function New-TbADUserInteractive {
    param([string]$OU)
    $cfg = $script:Tb.Config.NewUser
    $id = Read-TbNewIdentity
    $presetOU = $OU
    $ou = $cfg.DefaultOU
    if ($presetOU) { $ou = $presetOU }
    elseif (-not $ou -or -not (Read-TbConfirm "Create in $ou ?" -DefaultYes)) {
        $ou = Select-TbADOU -Title 'Create the user in which OU?'
        if (-not $ou) { Stop-TbCancelled }
        Write-TbTitle 'New user'
    }
    $attrs = @{}
    if (Read-TbConfirm 'Fill in title / department / manager now?' -DefaultYes) {
        $attrs.Title = Read-TbInput -Prompt 'Title'
        $attrs.Department = Read-TbInput -Prompt 'Department'
        $attrs.Office = Read-TbInput -Prompt 'Office'
        $attrs.Description = Read-TbInput -Prompt 'Description'
        if (Read-TbConfirm 'Set a manager?') {
            $m = Find-TbADUser -Prompt 'Manager'
            if ($m) { $attrs.Manager = $m.DistinguishedName }
            Write-TbTitle 'New user'
        }
    }
    $homeDir = ''
    if ($cfg.HomeDirectory) { $homeDir = Read-TbInput -Prompt "Home folder ('-' for none)" -Default (Expand-TbFormat $cfg.HomeDirectory @{ sam = $id.Sam }) }

    $groups = @($cfg.DefaultGroups)
    if (Read-TbConfirm 'Add more groups (or copy from an existing user)?') {
        $how = Read-TbChoice -Title 'Groups for the new user' -Choices @('Search and pick groups', 'Copy groups from an existing user')
        if ($how -like 'Search*') { $groups += @(Find-TbADGroup -Multi -Prompt 'Search groups') }
        else {
            $src = Find-TbADUser -Prompt 'Copy groups from which user?'
            if ($src) {
                $s = Get-TbADUserFull $src.ObjectGUID
                $refs = @(ConvertTo-TbGroupRef $s.MemberOf | Where-Object { -not (Test-TbProtectedGroup $_.Name) })
                $groups += @(Show-TbMenu -Title "Groups from $($s.SamAccountName)" -Items $refs -MultiSelect -PreSelectAll -LabelScript { param($g) $g.Name })
            }
        }
        Write-TbTitle 'New user'
    }

    Write-TbTitle 'New user - review'
    $summary = [ordered]@{
        Name = $id.Display; Username = $id.Sam; UPN = $id.Upn; Email = $id.Mail; OU = $ou; HomeFolder = $homeDir
        Groups = (@($groups | ForEach-Object { if ($_ -is [string]) { $_ } else { $_.Name } }) -join ', ')
    }
    foreach ($k in $attrs.Keys) { if ($attrs[$k]) { $summary[$k] = $attrs[$k] } }
    foreach ($k in $summary.Keys) { Write-Host ('   {0,-12} {1}' -f $k, $summary[$k]) }
    if (-not (Read-TbConfirm 'Create this account?' -DefaultYes)) { return }

    $res = New-TbADUserCore -Identity $id -OU $ou -Attributes $attrs -HomeDirectory $homeDir -HomeDrive $cfg.HomeDrive -Groups $groups
    if ($res.Results.Count) { $res.Results | ForEach-Object { Write-Host ('   {0,-40} {1}' -f $_.Item, $_.Result) } }
    Show-TbSecret 'Initial password' $res.Password
    Invoke-TbNewUserMailboxOffer $res.User
    if (Read-TbConfirm 'Open the new user?' -DefaultYes) { Show-TbADUserWorkspace $res.User }
}

function New-TbADUserClone {
    param($Source)
    $ad = Get-TbADParams
    $cfg = $script:Tb.Config
    if (-not $Source) { $Source = Find-TbADUser -Prompt 'Clone FROM which user?'; if (-not $Source) { return } }
    $props = @($cfg.Clone.CopyAttributes) + @('MemberOf', 'HomeDirectory', 'HomeDrive', 'DisplayName')
    $src = Get-ADUser @ad -Identity $Source.ObjectGUID -Properties $props -ErrorAction Stop
    Write-TbTitle "Clone from $($src.SamAccountName)"
    Write-TbInfo "Template: $($src.DisplayName) ($($src.SamAccountName))"
    $id = Read-TbNewIdentity

    $ou = Get-TbParentDN $src.DistinguishedName
    if (-not $cfg.Clone.SameOU -or -not (Read-TbConfirm "Create in same OU ($ou)?" -DefaultYes)) {
        $ou = Select-TbADOU -Title 'Create the clone in which OU?' -Default $ou
        if (-not $ou) { Stop-TbCancelled }
        Write-TbTitle "Clone from $($src.SamAccountName)"
    }

    $attrs = @{}
    foreach ($a in $cfg.Clone.CopyAttributes) {
        $v = $src.$a
        if ($null -ne $v -and "$v" -ne '') { $attrs[$a] = $v }
    }

    $homeDir = ''
    if ($src.HomeDirectory -and $src.HomeDirectory -match [regex]::Escape($src.SamAccountName)) {
        $homeDir = $src.HomeDirectory -replace [regex]::Escape($src.SamAccountName), $id.Sam
    }
    elseif ($cfg.NewUser.HomeDirectory) { $homeDir = Expand-TbFormat $cfg.NewUser.HomeDirectory @{ sam = $id.Sam } }
    if ($homeDir) { $homeDir = Read-TbInput -Prompt "Home folder ('-' for none)" -Default $homeDir }
    $homeDrive = $src.HomeDrive
    if (-not $homeDrive) { $homeDrive = $cfg.NewUser.HomeDrive }

    $groups = @()
    $refs = @(ConvertTo-TbGroupRef $src.MemberOf | Where-Object { -not (Test-TbProtectedGroup $_.Name) })
    if ($cfg.Clone.CopyGroups -and $refs.Count -gt 0) {
        $groups = @(Show-TbMenu -Title "Groups to copy from $($src.SamAccountName) (uncheck to skip, Enter to accept)" -Items $refs -MultiSelect -PreSelectAll -LabelScript { param($g) $g.Name })
    }
    $skipped = @(ConvertTo-TbGroupRef $src.MemberOf | Where-Object { Test-TbProtectedGroup $_.Name })

    Write-TbTitle 'Clone - review'
    Write-Host ('   {0,-12} {1}' -f 'Name', $id.Display)
    Write-Host ('   {0,-12} {1}' -f 'Username', $id.Sam)
    Write-Host ('   {0,-12} {1}' -f 'UPN', $id.Upn)
    Write-Host ('   {0,-12} {1}' -f 'Email', $id.Mail)
    Write-Host ('   {0,-12} {1}' -f 'OU', $ou)
    Write-Host ('   {0,-12} {1}' -f 'Home', $homeDir)
    foreach ($k in ($attrs.Keys | Sort-Object)) {
        $val = $attrs[$k]
        if ($k -eq 'Manager') { $val = ConvertFrom-TbDN $val }
        Write-Host ('   {0,-12} {1}' -f $k, $val)
    }
    Write-Host ('   {0,-12} {1}' -f 'Groups', (@($groups | ForEach-Object { $_.Name }) -join ', '))
    if ($skipped.Count) { Write-TbWarn ("Privileged groups NOT copied: " + (($skipped | ForEach-Object { $_.Name }) -join ', ')) }
    if (-not (Read-TbConfirm 'Create this account?' -DefaultYes)) { return }

    $res = New-TbADUserCore -Identity $id -OU $ou -Attributes $attrs -HomeDirectory $homeDir -HomeDrive $homeDrive -Groups $groups
    Write-TbLog -Action 'Clone' -Target $id.Sam -Detail "from $($src.SamAccountName)"
    if ($res.Results.Count) { $res.Results | ForEach-Object { Write-Host ('   {0,-40} {1}' -f $_.Item, $_.Result) } }
    Show-TbSecret 'Initial password' $res.Password
    Invoke-TbNewUserMailboxOffer $res.User
    if (Read-TbConfirm 'Open the new user?' -DefaultYes) { Show-TbADUserWorkspace $res.User }
}

function New-TbADUsersFromCsv {
    Write-TbInfo 'CSV columns: FirstName, LastName  (optional: Sam, Title, Department, Office, OU, Groups, CloneFrom)'
    Write-TbInfo 'Groups = names separated by ;   CloneFrom = sAMAccountName to copy OU/attributes/groups from.'
    $path = Read-TbInput -Prompt 'Path to CSV' -Mandatory -Validate { param($v) Test-Path -LiteralPath $v } -ValidateMessage 'File not found.'
    $rows = @(Import-Csv -LiteralPath $path)
    if ($rows.Count -eq 0) { Write-TbWarn 'CSV is empty.'; Wait-TbKey; return }
    $ad = Get-TbADParams
    $cfg = $script:Tb.Config
    $defaultOU = $cfg.NewUser.DefaultOU
    if (-not $defaultOU -and @($rows | Where-Object { -not $_.OU -and -not $_.CloneFrom }).Count -gt 0) {
        $defaultOU = Select-TbADOU -Title 'OU for rows that have no OU / CloneFrom'
        if (-not $defaultOU) { Stop-TbCancelled }
        Write-TbTitle 'Bulk create'
    }
    if (-not (Read-TbConfirm "Create $($rows.Count) account(s)?")) { return }
    $out = foreach ($r in $rows) {
        try {
            $tok = @{ first = $r.FirstName; last = $r.LastName; f = $r.FirstName.Substring(0, 1); l = $r.LastName.Substring(0, 1) }
            $sam = $r.Sam
            if (-not $sam) { $sam = Get-TbUniqueSam (ConvertTo-TbSam (Expand-TbFormat $cfg.NewUser.SamFormat $tok)) }
            if (Test-TbSamExists $sam) { throw "Username $sam already exists" }
            $tok.sam = $sam
            $suffix = $cfg.NewUser.UpnSuffix; if (-not $suffix) { $suffix = $script:Tb.ADDomain }
            $mail = ''; if ($cfg.NewUser.EmailFormat) { $mail = Expand-TbFormat $cfg.NewUser.EmailFormat $tok }
            $id = @{ First = $r.FirstName; Last = $r.LastName; Sam = $sam; Display = (Expand-TbFormat $cfg.NewUser.DisplayNameFormat $tok); Upn = "$sam@$suffix"; Mail = $mail }
            $ou = $r.OU
            $attrs = @{}
            $groups = @($cfg.NewUser.DefaultGroups)
            if ($r.CloneFrom) {
                $src = Get-ADUser @ad -Identity $r.CloneFrom -Properties (@($cfg.Clone.CopyAttributes) + 'MemberOf') -ErrorAction Stop
                if (-not $ou) { $ou = Get-TbParentDN $src.DistinguishedName }
                foreach ($a in $cfg.Clone.CopyAttributes) { if ($src.$a) { $attrs[$a] = $src.$a } }
                $groups += @(ConvertTo-TbGroupRef $src.MemberOf | Where-Object { -not (Test-TbProtectedGroup $_.Name) })
            }
            if (-not $ou) { $ou = $defaultOU }
            foreach ($a in 'Title', 'Department', 'Office') { if ($r.$a) { $attrs[$a] = $r.$a } }
            if ($r.Groups) { $groups += @($r.Groups -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
            $homeDir = ''; if ($cfg.NewUser.HomeDirectory) { $homeDir = Expand-TbFormat $cfg.NewUser.HomeDirectory $tok }
            $res = New-TbADUserCore -Identity $id -OU $ou -Attributes $attrs -HomeDirectory $homeDir -HomeDrive $cfg.NewUser.HomeDrive -Groups $groups -Quiet
            $failed = @($res.Results | Where-Object { $_.Result -like 'FAILED*' } | ForEach-Object { "$($_.Item): $($_.Result)" })
            Write-TbOk "$sam created"
            [pscustomobject]@{ FirstName = $r.FirstName; LastName = $r.LastName; Sam = $sam; UPN = $id.Upn; Password = $res.Password; Status = 'Created'; Problems = ($failed -join ' | ') }
        }
        catch {
            Write-TbErr "$($r.FirstName) $($r.LastName): $($_.Exception.Message)"
            [pscustomobject]@{ FirstName = $r.FirstName; LastName = $r.LastName; Sam = $sam; UPN = ''; Password = ''; Status = 'FAILED'; Problems = $_.Exception.Message }
        }
    }
    Write-TbWarn 'Results include initial passwords. Use C to copy or E to export (exports are wiped at exit unless you move them).'
    Wait-TbKey
    Show-TbResult -Title 'Bulk create results' -InputObject $out -ExportName 'bulk-create'
}

# Offered after New / Clone: on-prem creates the mailbox; Exchange Online just explains licensing.
function Invoke-TbNewUserMailboxOffer($NewUser) {
    $t = $script:Tb
    $configured = $t.ExConnected -or "$($t.Config.Exchange.Server)" -or "$($t.Config.Exchange.Prefer)" -eq 'OnPrem'
    if (-not $configured) { return }
    if ($t.ExConnected -and $t.ExMode -eq 'Online') {
        Write-TbInfo 'Exchange Online: the mailbox appears after AD sync once the user has an Exchange license.'
        return
    }
    if (-not (Read-TbConfirm 'Create an on-prem Exchange mailbox for this user now?' -DefaultYes)) { return }
    Invoke-TbSafely -Name 'Create mailbox' -ScriptBlock {
        Connect-TbExchange -Mode OnPrem
        Enable-TbMailboxForUser -Identity "$($NewUser.DistinguishedName)" -Quiet
    }
}

# ---------------------------------------------------------------- reports

function Show-TbUserReportWithAction {
    param([string]$Title, [object[]]$Users, [string]$ActionLabel, [scriptblock]$Action, [string]$ExportName)
    $rows = @($Users | Sort-Object Name | Select-Object Name, SamAccountName, Enabled, LockedOut, LastLogonDate, PasswordLastSet, DistinguishedName)
    Show-TbResult -Title $Title -InputObject $rows -ExportName $ExportName
    if ($rows.Count -eq 0 -or -not $ActionLabel) { return }
    Write-TbTitle $Title
    if (-not (Read-TbConfirm "$ActionLabel some of these?")) { return }
    $pick = @(Show-TbMenu -Title "$ActionLabel - check accounts" -Items $Users -MultiSelect -LabelScript { param($u) Format-TbUserLabel $u })
    if ($pick.Count -eq 0) { return }
    Write-TbTitle $Title
    if (-not (Read-TbConfirm "$ActionLabel $($pick.Count) account(s)?")) { return }
    foreach ($p in $pick) {
        try { & $Action $p; Write-TbOk "$($p.SamAccountName)" }
        catch { Write-TbErr "$($p.SamAccountName): $($_.Exception.Message)" }
    }
    Wait-TbKey
}

function Show-TbLockedOutUsers {
    $ad = Get-TbADSearchParams
    $u = @(Search-ADAccount @ad -LockedOut -UsersOnly)
    Show-TbUserReportWithAction -Title 'Locked-out users' -Users $u -ExportName 'locked-out' -ActionLabel 'Unlock' -Action {
        param($x) $a = Get-TbADParams; Unlock-ADAccount @a -Identity $x.ObjectGUID -ErrorAction Stop; Write-TbLog -Action 'Unlock' -Target $x.SamAccountName
    }
}

function Show-TbStaleUsers {
    $ad = Get-TbADSearchParams
    $days = [int](Read-TbInput -Prompt 'No logon in how many days' -Default "$($script:Tb.Config.Reports.StaleDays)" -Validate { param($v) $v -match '^\d+$' })
    Write-TbInfo 'Note: LastLogonDate (lastLogonTimestamp) can lag by up to ~14 days.'
    $u = @(Search-ADAccount @ad -AccountInactive -TimeSpan ([timespan]::FromDays($days)) -UsersOnly | Where-Object { $_.Enabled })
    Show-TbUserReportWithAction -Title "Enabled users with no logon in $days days" -Users $u -ExportName "stale-$days" -ActionLabel 'Disable' -Action {
        param($x) $a = Get-TbADParams; Disable-ADAccount @a -Identity $x.ObjectGUID -ErrorAction Stop; Write-TbLog -Action 'Disable (stale)' -Target $x.SamAccountName
    }
}

function Show-TbDisabledUsers {
    $ad = Get-TbADSearchParams
    $u = @(Search-ADAccount @ad -AccountDisabled -UsersOnly)
    Show-TbUserReportWithAction -Title 'Disabled users' -Users $u -ExportName 'disabled-users'
}

function Show-TbPasswordExpiring {
    $ad = Get-TbADSearchParams
    $days = [int](Read-TbInput -Prompt 'Expiring within how many days' -Default "$($script:Tb.Config.Reports.PasswordExpiryDays)" -Validate { param($v) $v -match '^\d+$' })
    $f = '(&(objectCategory=person)(objectClass=user)(!(userAccountControl:1.2.840.113556.1.4.803:=2))(!(userAccountControl:1.2.840.113556.1.4.803:=65536)))'
    $now = Get-Date
    $rows = Get-ADUser @ad -LDAPFilter $f -Properties DisplayName, mail, 'msDS-UserPasswordExpiryTimeComputed', PasswordLastSet |
        ForEach-Object {
            $raw = $_.'msDS-UserPasswordExpiryTimeComputed'
            if ($raw -and $raw -gt 0 -and $raw -lt 9223372036854775807) {
                $exp = [datetime]::FromFileTime([int64]$raw)
                $left = [Math]::Floor(($exp - $now).TotalDays)
                if ($left -le $days) {
                    [pscustomobject]@{ Name = $_.DisplayName; SamAccountName = $_.SamAccountName; Mail = $_.mail; PasswordLastSet = $_.PasswordLastSet; Expires = $exp; DaysLeft = $left }
                }
            }
        } | Sort-Object Expires
    Show-TbResult -Title "Passwords expired or expiring within $days days" -InputObject $rows -ExportName 'password-expiry'
}

function Show-TbRecentUsers {
    $ad = Get-TbADSearchParams
    $days = [int](Read-TbInput -Prompt 'Created in the last how many days' -Default "$($script:Tb.Config.Reports.RecentDays)" -Validate { param($v) $v -match '^\d+$' })
    $since = (Get-Date).ToUniversalTime().AddDays(-$days).ToString('yyyyMMddHHmmss') + '.0Z'
    $rows = Get-ADUser @ad -LDAPFilter "(&(objectCategory=person)(objectClass=user)(whenCreated>=$since))" -Properties whenCreated, DisplayName, Department, Title, Enabled |
        Sort-Object whenCreated -Descending | Select-Object whenCreated, DisplayName, SamAccountName, Department, Title, Enabled
    Show-TbResult -Title "Users created in the last $days days" -InputObject $rows -ExportName 'recent-users'
}

function Show-TbPwdNeverExpires {
    $ad = Get-TbADSearchParams
    $rows = Search-ADAccount @ad -PasswordNeverExpires -UsersOnly | Sort-Object Name | Select-Object Name, SamAccountName, Enabled, LastLogonDate, DistinguishedName
    Show-TbResult -Title 'Users with password set to never expire' -InputObject $rows -ExportName 'pwd-never-expires'
}

# ---------------------------------------------------------------- registration

$c = 'AD Users'
Register-TbAction -Category $c -Order 10 -Requires AD -Name 'Find user' -Description 'Open a user: unlock, reset, groups, edit, disable...' -Action { Show-TbADUserWorkspace }
Register-TbAction -Category $c -Order 20 -Requires AD -Name 'New user' -Description 'Create a user from the config template' -Action { New-TbADUserInteractive }
Register-TbAction -Category $c -Order 30 -Requires AD -Name 'Clone user' -Description 'New account copying OU, attributes and groups' -Action { New-TbADUserClone }
Register-TbAction -Category $c -Order 40 -Requires AD -Name 'Copy groups between users' -Description 'Give user B the groups user A has' -Action { Copy-TbADUserGroups }
Register-TbAction -Category $c -Order 45 -Requires AD -Name 'Compare two users' -Description 'Side-by-side group membership' -Action { Compare-TbADUserGroups }
Register-TbAction -Category $c -Order 50 -Requires AD -Name 'Bulk create from CSV' -Description 'Create many users at once' -Action { New-TbADUsersFromCsv }
Register-TbAction -Category $c -Order 60 -Requires AD -Name 'Locked-out users' -Description 'List and bulk-unlock' -Action { Show-TbLockedOutUsers }
Register-TbAction -Category $c -Order 61 -Requires AD -Name 'Passwords expiring' -Description 'Expired / expiring soon' -Action { Show-TbPasswordExpiring }
Register-TbAction -Category $c -Order 62 -Requires AD -Name 'Stale accounts' -Description 'No logon in N days; bulk-disable' -Action { Show-TbStaleUsers }
Register-TbAction -Category $c -Order 63 -Requires AD -Name 'Disabled users' -Description 'All disabled user accounts' -Action { Show-TbDisabledUsers }
Register-TbAction -Category $c -Order 64 -Requires AD -Name 'Recently created users' -Description 'Created in the last N days' -Action { Show-TbRecentUsers }
Register-TbAction -Category $c -Order 65 -Requires AD -Name 'Password never expires' -Description 'Accounts with non-expiring passwords' -Action { Show-TbPwdNeverExpires }
