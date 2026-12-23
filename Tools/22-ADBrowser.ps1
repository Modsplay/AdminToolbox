# Browse the AD tree like ADUC: walk OUs / containers, open users, groups and computers,
# and act on the current OU (new user / group / OU here, move objects, export, OU properties).

$script:TbBrowseLimit = 3000

function Get-TbADChildren([string]$DN) {
    $ad = Get-TbADParams
    $props = @('name', 'objectClass', 'description', 'userAccountControl', 'sAMAccountName', 'displayName', 'operatingSystem')
    $kids = @(Get-ADObject @ad -SearchBase $DN -SearchScope OneLevel -LDAPFilter '(objectClass=*)' -Properties $props -ResultSetSize $script:TbBrowseLimit -ErrorAction Stop)
    $order = @{ 'organizationalUnit' = 0; 'container' = 1; 'builtinDomain' = 1; 'msDS-ManagedServiceAccount' = 4; 'group' = 3; 'user' = 2; 'inetOrgPerson' = 2; 'computer' = 5; 'contact' = 6 }
    $rows = foreach ($k in $kids) {
        $cls = "$($k.ObjectClass)"
        $rank = $order[$cls]
        if ($null -eq $rank) { $rank = 7 }
        $disabled = $false
        if ($k.userAccountControl -and ([int64]$k.userAccountControl -band 2)) { $disabled = $true }
        [pscustomobject]@{ Name = "$($k.Name)"; Class = $cls; DN = "$($k.DistinguishedName)"; Guid = $k.ObjectGUID; Sam = "$($k.sAMAccountName)"
            Description = "$($k.description)"; Display = "$($k.displayName)"; OS = "$($k.operatingSystem)"; Disabled = $disabled; Rank = $rank }
    }
    return @($rows | Sort-Object Rank, Name)
}

function Test-TbADContainer([string]$Class) {
    return (@('organizationalUnit', 'container', 'builtinDomain', 'lostAndFound', 'msDS-QuotaContainer') -contains $Class)
}

function Format-TbADNode($n) {
    if ($n.PSObject.Properties['Special']) { return $n.Label }
    $tag = switch -Wildcard ($n.Class) {
        'organizationalUnit' { '[OU]   ' }
        'container' { '[CN]   ' }
        'builtinDomain' { '[CN]   ' }
        'user' { 'user   ' }
        'inetOrgPerson' { 'user   ' }
        'group' { 'group  ' }
        'computer' { 'pc     ' }
        'contact' { 'contact' }
        'msDS-*ServiceAccount' { 'svcacct' }
        default { $n.Class.PadRight(7).Substring(0, 7) }
    }
    $name = $n.Name
    if ($n.Display -and $n.Display -ne $n.Name) { $name = $n.Display }
    $extra = ''
    if ($n.Sam -and $n.Class -match 'user|inetOrgPerson') { $extra = "($($n.Sam))" }
    elseif ($n.OS) { $extra = $n.OS }
    $flag = ''
    if ($n.Disabled) { $flag = ' DISABLED' }
    return ('{0} {1,-34} {2,-28} {3}{4}' -f $tag, (Limit-TbText $name 34), (Limit-TbText $extra 28), (Limit-TbText $n.Description 40), $flag)
}

function Get-TbCanonicalFromDN([string]$DN) {
    $parts = @($DN -split '(?<!\\),')
    $dc = @($parts | Where-Object { $_ -like 'DC=*' } | ForEach-Object { $_.Substring(3) }) -join '.'
    $fwd = @($parts | Where-Object { $_ -notlike 'DC=*' } | ForEach-Object { ($_ -replace '^(OU|CN)=', '') -replace '\\(.)', '$1' })
    $rest = @()
    for ($i = $fwd.Count - 1; $i -ge 0; $i--) { $rest += $fwd[$i] }
    if ($rest.Count) { return "$dc/" + ($rest -join '/') }
    return $dc
}

function Show-TbADBrowser {
    param([string]$StartDN)
    Assert-TbAD
    $ad = Get-TbADParams
    $root = "$((Get-ADDomain @ad).DistinguishedName)"
    $dn = $StartDN
    if (-not $dn) { $dn = $root }
    $filterHint = ''
    while ($true) {
        $kids = @(Get-TbADChildren $dn)
        $nOU = @($kids | Where-Object { Test-TbADContainer $_.Class }).Count
        $nUser = @($kids | Where-Object { $_.Class -match '^(user|inetOrgPerson)$' }).Count
        $nGroup = @($kids | Where-Object { $_.Class -eq 'group' }).Count
        $nPc = @($kids | Where-Object { $_.Class -eq 'computer' }).Count
        $hdr = @(
            (Get-TbCanonicalFromDN $dn),
            "Containers: $nOU   Users: $nUser   Groups: $nGroup   Computers: $nPc   Other: $($kids.Count - $nOU - $nUser - $nGroup - $nPc)",
            ''
        )
        if ($kids.Count -ge $script:TbBrowseLimit) { $hdr = @("*** Showing the first $($script:TbBrowseLimit) objects - type to filter, or use Find user / group ***") + $hdr }
        $items = @()
        if ($dn -ne $root) { $items += [pscustomobject]@{ Special = 'up'; Label = '..      (up one level)' } }
        $items += [pscustomobject]@{ Special = 'actions'; Label = '*       Actions for this OU / container...' }
        $items += $kids
        $pick = Show-TbMenu -Title 'Browse AD - Enter opens, Esc goes back' -Header $hdr -Items $items -LabelScript { param($n) Format-TbADNode $n }
        if (-not $pick) {
            if ($dn -eq $root) { return }
            $dn = Get-TbParentDN $dn
            continue
        }
        if ($pick.PSObject.Properties['Special']) {
            if ($pick.Special -eq 'up') { $dn = Get-TbParentDN $dn; continue }
            Write-TbTitle "Browse AD > $(Get-TbCanonicalFromDN $dn)"
            $cur = $dn
            $curKids = $kids
            Invoke-TbSafely -Name 'OU actions' -ScriptBlock { Show-TbADContainerActions -DN $cur -Children $curKids }
            continue
        }
        if (Test-TbADContainer $pick.Class) { $dn = $pick.DN; continue }
        Write-TbTitle "Browse AD > $($pick.Name)"
        $obj = $pick
        Invoke-TbSafely -Name "Open $($pick.Name)" -ScriptBlock { Open-TbADObject $obj }
    }
}

function Open-TbADObject($Node) {
    $ad = Get-TbADParams
    switch -Regex ($Node.Class) {
        '^(user|inetOrgPerson)$' { Show-TbADUserWorkspace (Get-ADUser @ad -Identity $Node.Guid); return }
        '^group$' { Show-TbADGroupWorkspace (Get-ADGroup @ad -Identity $Node.Guid); return }
        '^computer$' { Show-TbADComputerWorkspace -Identity $Node.Guid; return }
    }
    $o = Get-ADObject @ad -Identity $Node.Guid -Properties * -ErrorAction Stop
    Show-TbResult -Title "$($Node.Class): $($Node.Name)" -List -InputObject ($o | Select-Object -Property * -ExcludeProperty nTSecurityDescriptor, PropertyNames, AddedProperties, RemovedProperties, ModifiedProperties, PropertyCount)
}

function Show-TbADContainerActions {
    param([string]$DN, [object[]]$Children = @())
    $ad = Get-TbADParams
    $isOU = $DN -like 'OU=*'
    $items = @(
        New-TbItem 'New user here' 'newuser'
        New-TbItem 'New group here' 'newgroup'
    )
    if ($isOU -or $DN -like 'DC=*') { $items += New-TbItem 'New OU here' 'newou' }
    $items += @(
        New-TbItem 'Move objects from here to another OU' 'move'
        New-TbItem 'List everything below here (all levels)' 'subtree'
        New-TbItem 'Export this level' 'export'
    )
    if ($isOU) { $items += New-TbItem 'OU properties (description, protection, linked GPOs)' 'props' }
    $c = Show-TbMenu -Title "Actions: $(Get-TbCanonicalFromDN $DN)" -Items $items
    if (-not $c) { return }
    Write-TbTitle "$(Get-TbCanonicalFromDN $DN) > $($c.Label)"
    switch ($c.Value) {
        'newuser' { New-TbADUserInteractive -OU $DN }
        'newgroup' {
            $name = Read-TbInput -Prompt 'Group name' -Mandatory
            $sam = Read-TbInput -Prompt 'sAMAccountName' -Default (($name -replace '[^A-Za-z0-9 \-_\.]', '').Trim()) -Mandatory -Validate { param($v) $v.Length -le 64 -and -not (Test-TbSamExists $v) } -ValidateMessage 'Too long or already in use.'
            $scope = Read-TbChoice -Title 'Scope' -Choices @('Global', 'Universal', 'DomainLocal')
            $cat = Read-TbChoice -Title 'Type' -Choices @('Security', 'Distribution')
            Write-TbTitle 'New group'
            $desc = Read-TbInput -Prompt "Description ('-' for none)"
            if (-not (Read-TbConfirm "Create $cat group '$name' ($scope) in $(Get-TbCanonicalFromDN $DN)?" -DefaultYes)) { return }
            $p = @{ Name = $name; SamAccountName = $sam; GroupScope = $scope; GroupCategory = $cat; Path = $DN; PassThru = $true; ErrorAction = 'Stop' }
            if ($desc) { $p.Description = $desc }
            $g = New-ADGroup @ad @p
            Write-TbLog -Action 'Create group' -Target $name -Detail $DN
            Write-TbOk "Created $name."
            if (Read-TbConfirm 'Open it to add members?' -DefaultYes) { Show-TbADGroupWorkspace $g }
        }
        'newou' {
            $name = Read-TbInput -Prompt 'OU name' -Mandatory -Validate { param($v) $v -notmatch '[,=+<>#;"\\]' } -ValidateMessage 'No , = + < > # ; " or \ characters.'
            $desc = Read-TbInput -Prompt "Description ('-' for none)"
            $protect = Read-TbConfirm 'Protect from accidental deletion?' -DefaultYes
            if (-not (Read-TbConfirm "Create OU '$name' in $(Get-TbCanonicalFromDN $DN)?" -DefaultYes)) { return }
            $p = @{ Name = $name; Path = $DN; ProtectedFromAccidentalDeletion = $protect; ErrorAction = 'Stop' }
            if ($desc) { $p.Description = $desc }
            New-ADOrganizationalUnit @ad @p
            Write-TbLog -Action 'Create OU' -Target $name -Detail $DN
            Write-TbOk "Created OU $name."; Wait-TbKey
        }
        'move' {
            $movable = @($Children | Where-Object { -not (Test-TbADContainer $_.Class) })
            if ($movable.Count -eq 0) { Write-TbInfo 'No objects at this level (containers are not moved from here).'; Wait-TbKey; return }
            $pick = @(Show-TbMenu -Title 'Move which objects? (Space to check)' -Items $movable -MultiSelect -LabelScript { param($n) Format-TbADNode $n } | Where-Object { $_ })
            if ($pick.Count -eq 0) { return }
            $target = Select-TbADOU -Title "Move $($pick.Count) object(s) to..."
            if (-not $target) { return }
            Write-TbTitle 'Move objects'
            if (-not (Read-TbConfirm "Move $($pick.Count) object(s) to $(Get-TbCanonicalFromDN $target)?" -DefaultYes)) { return }
            foreach ($o in $pick) {
                try {
                    Move-ADObject @ad -Identity $o.Guid -TargetPath $target -ErrorAction Stop
                    Write-TbLog -Action 'Move' -Target $o.Name -Detail $target
                    Write-TbOk $o.Name
                }
                catch { Write-TbErr "$($o.Name): $($_.Exception.Message)" }
            }
            Wait-TbKey
        }
        'subtree' {
            $kind = Read-TbChoice -Title 'List which objects below here?' -Choices @('Users', 'Computers', 'Groups', 'Everything')
            Write-TbTitle 'Below here'
            $f = switch ($kind) {
                'Users' { '(&(objectCategory=person)(objectClass=user))' }
                'Computers' { '(objectClass=computer)' }
                'Groups' { '(objectClass=group)' }
                default { '(objectClass=*)' }
            }
            $rows = Get-ADObject @ad -SearchBase $DN -SearchScope Subtree -LDAPFilter $f -Properties sAMAccountName, description, whenCreated, CanonicalName, userAccountControl -ResultSetSize 20000 |
                ForEach-Object {
                    $dis = ''
                    if ($_.userAccountControl -and ([int64]$_.userAccountControl -band 2)) { $dis = 'disabled' }
                    [pscustomobject]@{ Name = $_.Name; Type = $_.ObjectClass; Sam = $_.sAMAccountName; State = $dis; Location = (Split-Path -Path "$($_.CanonicalName)" -Parent); Description = $_.description }
                } | Sort-Object Location, Type, Name
            Show-TbResult -Title "$kind below $(Get-TbCanonicalFromDN $DN)" -InputObject $rows -ExportName 'ad-subtree'
        }
        'export' {
            Show-TbResult -Title "Objects in $(Get-TbCanonicalFromDN $DN)" -InputObject ($Children | Select-Object Name, Class, Sam, Disabled, Description, DN) -ExportName 'ad-level'
        }
        'props' {
            $ou = Get-ADOrganizationalUnit @ad -Identity $DN -Properties Description, ManagedBy, ProtectedFromAccidentalDeletion, gPLink, gPOptions, whenCreated
            $gpos = @()
            foreach ($m in [regex]::Matches("$($ou.gPLink)", '\[LDAP://([^;\]]+);(\d)\]')) {
                $gpDN = $m.Groups[1].Value
                $flag = [int]$m.Groups[2].Value
                $gname = $gpDN
                try { $gname = "$((Get-ADObject @ad -Identity $gpDN -Properties displayName).displayName)" } catch { }
                $state = 'linked'
                if ($flag -band 1) { $state = 'link disabled' }
                if ($flag -band 2) { $state += ', enforced' }
                $gpos += "$gname ($state)"
            }
            $inherit = 'inherits'
            if ("$($ou.gPOptions)" -eq '1') { $inherit = 'BLOCKS inheritance' }
            Write-Host "   Name:         $($ou.Name)"
            Write-Host "   Description:  $($ou.Description)"
            Write-Host "   Managed by:   $(ConvertFrom-TbDN $ou.ManagedBy)"
            Write-Host "   Protected:    $($ou.ProtectedFromAccidentalDeletion)"
            Write-Host "   Created:      $(Format-TbDate $ou.whenCreated)"
            Write-Host "   GPO:          $inherit"
            if ($gpos.Count) { $gpos | ForEach-Object { Write-Host "                 - $_" } } else { Write-Host '                 (no GPOs linked here)' }
            Write-Host ''
            $what = Read-TbChoice -Title 'Change something?' -Choices @('No', 'Description', 'Toggle accidental-deletion protection')
            if ($what -eq 'Description') {
                $d = Read-TbInput -Prompt "New description ('-' to clear)" -Default "$($ou.Description)"
                if ($d) { Set-ADOrganizationalUnit @ad -Identity $DN -Description $d } else { Set-ADOrganizationalUnit @ad -Identity $DN -Clear description }
                Write-TbLog -Action 'Set OU description' -Target $DN -Detail $d
                Write-TbOk 'Saved.'; Wait-TbKey
            }
            elseif ($what -like 'Toggle*') {
                $new = -not [bool]$ou.ProtectedFromAccidentalDeletion
                Set-ADOrganizationalUnit @ad -Identity $DN -ProtectedFromAccidentalDeletion $new
                Write-TbLog -Action 'OU protection' -Target $DN -Detail "$new"
                Write-TbOk "Protected from accidental deletion: $new"; Wait-TbKey
            }
        }
    }
}

# ---------------------------------------------------------------- computer objects

function Show-TbADComputerWorkspace {
    param($Identity)
    $ad = Get-TbADParams
    while ($true) {
        $pc = Get-ADComputer @ad -Identity $Identity -Properties OperatingSystem, OperatingSystemVersion, LastLogonDate, IPv4Address, Description, Enabled, whenCreated, CanonicalName, ManagedBy, PasswordLastSet, DNSHostName
        $state = 'enabled'
        if (-not $pc.Enabled) { $state = 'DISABLED' }
        $hdr = @(
            "$($pc.Name)   $($pc.DNSHostName)   [$state]",
            "OS: $($pc.OperatingSystem) $($pc.OperatingSystemVersion)   IP (last known): $($pc.IPv4Address)",
            "Last logon: $(Format-TbDate $pc.LastLogonDate)   Machine pwd set: $(Format-TbDate $pc.PasswordLastSet)   Created: $(Format-TbDate $pc.whenCreated)",
            "Location: $($pc.CanonicalName)   Description: $($pc.Description)",
            ''
        )
        $items = @(
            New-TbItem 'Use as the toolbox target computer' 'target'
            New-TbItem 'Show LAPS local admin password' 'laps'
            New-TbItem 'Group memberships' 'groups'
            New-TbItem 'Edit description' 'desc'
            New-TbItem 'Move to another OU' 'move'
        )
        if ($pc.Enabled) { $items += New-TbItem 'Disable computer account' 'disable' } else { $items += New-TbItem 'Enable computer account' 'enable' }
        $items += New-TbItem 'All properties' 'details'
        $c = Show-TbMenu -Title "Computer: $($pc.Name)" -Header $hdr -Items $items
        if (-not $c) { return }
        Write-TbTitle "Computer: $($pc.Name) > $($c.Label)"
        $act = $c.Value
        Invoke-TbSafely -Name $c.Label -ScriptBlock {
            switch ($act) {
                'target' {
                    $script:Tb.Target = "$($pc.DNSHostName)"
                    if (-not $script:Tb.Target) { $script:Tb.Target = "$($pc.Name)" }
                    Write-TbOk "Target is now $($script:Tb.Target) - Local Accounts / Network / System / Wi-Fi tools run against it."
                    Wait-TbKey
                }
                'laps' { Show-TbLapsPassword $pc }
                'groups' { Show-TbResult -Title "Groups of $($pc.Name)" -InputObject (Get-ADPrincipalGroupMembership @ad -Identity $pc.ObjectGUID | Sort-Object Name | Select-Object Name, GroupScope, GroupCategory) }
                'desc' {
                    $d = Read-TbInput -Prompt "Description ('-' to clear)" -Default "$($pc.Description)"
                    if ($d) { Set-ADComputer @ad -Identity $pc.ObjectGUID -Description $d } else { Set-ADComputer @ad -Identity $pc.ObjectGUID -Clear description }
                    Write-TbLog -Action 'Set computer description' -Target $pc.Name -Detail $d
                    Write-TbOk 'Saved.'; Wait-TbKey
                }
                'move' {
                    $t = Select-TbADOU -Title "Move $($pc.Name) to..."
                    if ($t) {
                        Move-ADObject @ad -Identity $pc.ObjectGUID -TargetPath $t -ErrorAction Stop
                        Write-TbLog -Action 'Move computer' -Target $pc.Name -Detail $t
                        Write-TbTitle 'Move'; Write-TbOk 'Moved.'; Wait-TbKey
                    }
                }
                'disable' {
                    if (Read-TbConfirm "Disable $($pc.Name)? It can no longer authenticate to the domain.") {
                        Disable-ADAccount @ad -Identity $pc.ObjectGUID -ErrorAction Stop
                        Write-TbLog -Action 'Disable computer' -Target $pc.Name
                        Write-TbOk 'Disabled.'
                    }
                    Wait-TbKey
                }
                'enable' {
                    Enable-ADAccount @ad -Identity $pc.ObjectGUID -ErrorAction Stop
                    Write-TbLog -Action 'Enable computer' -Target $pc.Name
                    Write-TbOk 'Enabled.'; Wait-TbKey
                }
                'details' { Show-TbResult -Title "Computer: $($pc.Name)" -List -InputObject (Get-ADComputer @ad -Identity $pc.ObjectGUID -Properties * | Select-Object -Property * -ExcludeProperty nTSecurityDescriptor, PropertyNames, AddedProperties, RemovedProperties, ModifiedProperties, PropertyCount) }
            }
        }
    }
}

function Show-TbLapsPassword($Computer) {
    $ad = Get-TbADParams
    $pw = ''; $exp = $null; $src = ''
    if (Get-Command Get-LapsADPassword -ErrorAction SilentlyContinue) {
        try {
            $p = @{ Identity = "$($Computer.Name)"; AsPlainText = $true; ErrorAction = 'Stop' }
            if ($ad.Server) { $p.DomainController = $ad.Server }
            if ($ad.Credential) { $p.Credential = $ad.Credential }
            $l = Get-LapsADPassword @p
            if ($l.Password) { $pw = "$($l.Password)"; $exp = $l.ExpirationTimestamp; $src = 'Windows LAPS' }
        }
        catch { }
    }
    if (-not $pw) {
        $o = Get-ADComputer @ad -Identity $Computer.ObjectGUID -Properties 'ms-Mcs-AdmPwd', 'ms-Mcs-AdmPwdExpirationTime' -ErrorAction SilentlyContinue
        if ($o.'ms-Mcs-AdmPwd') {
            $pw = "$($o.'ms-Mcs-AdmPwd')"; $src = 'legacy LAPS'
            if ($o.'ms-Mcs-AdmPwdExpirationTime') { $exp = [datetime]::FromFileTime([int64]$o.'ms-Mcs-AdmPwdExpirationTime') }
        }
    }
    if (-not $pw) {
        Write-TbWarn 'No LAPS password found - LAPS is not deployed to this computer, it is encrypted for a group you are not in, or you lack read rights.'
        Wait-TbKey; return
    }
    Write-TbLog -Action 'Read LAPS password' -Target $Computer.Name -Detail $src
    Write-TbInfo "Source: $src   Expires: $(Format-TbDate $exp)"
    Show-TbSecret 'Local admin password' $pw
    Wait-TbKey
}

$c = 'AD Users'
Register-TbAction -Category $c -Order 5 -Requires AD -Name 'Browse AD (OU tree)' -Description 'Walk OUs like ADUC; open users, groups, computers' -Action { Show-TbADBrowser }
$c = 'AD Groups'
Register-TbAction -Category $c -Order 5 -Requires AD -Name 'Browse AD (OU tree)' -Description 'Walk OUs like ADUC; open users, groups, computers' -Action { Show-TbADBrowser }
