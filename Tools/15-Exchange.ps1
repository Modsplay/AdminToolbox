# Exchange tools for on-premises Exchange (2013/2016/2019/SE, implicit remoting to http(s)://<server>/PowerShell/)
# and Exchange Online / Microsoft 365 (ExchangeOnlineManagement module, modern auth).
# The same menus work against either; a few tools only apply to one side and say so.
# Objects come back deserialized: sizes are strings like "1.2 GB (1,288,490,188 bytes)".

$script:TbMailboxTypes = @('UserMailbox', 'SharedMailbox', 'RoomMailbox', 'EquipmentMailbox', 'LinkedMailbox')
$script:TbExLeaveWorkspace = $false

# ================================================================ connection

function Test-TbExOnline { return ($script:Tb.ExMode -eq 'Online') }

function Assert-TbExMode([ValidateSet('OnPrem', 'Online')][string]$Mode) {
    Assert-TbExchange
    if ($script:Tb.ExMode -ne $Mode) {
        if ($Mode -eq 'OnPrem') { throw 'This tool is for on-premises Exchange. You are connected to Exchange Online - switch under Exchange Org > Connect / switch Exchange.' }
        throw 'This tool is for Exchange Online. You are connected to on-premises Exchange - switch under Exchange Org > Connect / switch Exchange.'
    }
}

function Assert-TbExchange {
    if (-not $script:Tb.ExConnected) { Connect-TbExchange }
    if (-not $script:Tb.ExConnected) { throw 'Not connected to Exchange.' }
}

function Connect-TbExchange {
    param([ValidateSet('', 'OnPrem', 'Online')][string]$Mode = '', [switch]$Pick)
    $t = $script:Tb
    if ($t.ExConnected -and -not $Pick -and (-not $Mode -or $Mode -eq $t.ExMode)) { return }
    if (-not $Mode) { $Mode = "$($t.Config.Exchange.Prefer)" }
    if (-not $Mode -or $Pick) {
        $c = Read-TbChoice -Title 'Connect to which Exchange?' -Choices @('Exchange on-premises', 'Exchange Online (Microsoft 365)')
        if ($c -like '*Online*') { $Mode = 'Online' } else { $Mode = 'OnPrem' }
        Write-TbTitle 'Connect to Exchange'
    }
    Disconnect-TbExchange
    if ($Mode -eq 'Online') { Connect-TbExchangeOnline } else { Connect-TbExchangeOnPrem -Pick:$Pick }
}

function Get-TbExchangeServers {
    $rootDse = [adsi]'LDAP://RootDSE'
    $cfgNc = "$($rootDse.configurationNamingContext)"
    $searcher = New-Object DirectoryServices.DirectorySearcher([adsi]"LDAP://$cfgNc", '(objectClass=msExchExchangeServer)')
    [void]$searcher.PropertiesToLoad.AddRange([string[]]@('name', 'dnshostname', 'serialnumber'))
    foreach ($r in $searcher.FindAll()) {
        $fqdn = "$($r.Properties['dnshostname'])"
        if (-not $fqdn) { continue }
        [pscustomobject]@{ Name = "$($r.Properties['name'])"; Fqdn = $fqdn; Version = "$($r.Properties['serialnumber'])" }
    }
}

function Connect-TbExchangeOnPrem {
    param([switch]$Pick)
    $t = $script:Tb
    $server = "$($t.Config.Exchange.Server)"
    if ($t.ExServer -and $t.ExMode -eq 'OnPrem') { $server = $t.ExServer }
    if (-not $server -or $Pick) {
        $list = @()
        try { $list = @(Get-TbExchangeServers | Sort-Object Name) } catch { }
        if ($list.Count -eq 1 -and -not $Pick) { $server = $list[0].Fqdn }
        elseif ($list.Count -gt 0) {
            $p = Show-TbMenu -Title 'Exchange server to connect to' -Items $list -LabelScript { param($x) '{0,-20} {1,-40} {2}' -f $x.Name, $x.Fqdn, $x.Version }
            if (-not $p) { Stop-TbCancelled }
            $server = $p.Fqdn
            Write-TbTitle 'Connect to Exchange'
        }
        else { $server = Read-TbInput -Prompt 'Exchange server FQDN' -Mandatory }
    }
    $scheme = 'http'
    if ($t.Config.Exchange.UseSSL) { $scheme = 'https' }
    Write-TbInfo "Connecting to Exchange on $server..."
    $p = @{ ConfigurationName = 'Microsoft.Exchange'; ConnectionUri = "${scheme}://$server/PowerShell/"; Authentication = 'Kerberos'; ErrorAction = 'Stop' }
    if ($t.ADCred) { $p.Credential = $t.ADCred }
    try { $t.ExSession = New-PSSession @p }
    catch {
        throw "Could not open an Exchange session on $server : $($_.Exception.Message)  (Use the FQDN. If you are running as SYSTEM or a non-Exchange admin, set Toolbox > Set / clear AD credential first.)"
    }
    $tmp = Import-PSSession -Session $t.ExSession -DisableNameChecking -AllowClobber -ErrorAction Stop -WarningAction SilentlyContinue
    $t.ExModule = Import-Module $tmp -Global -DisableNameChecking -Force -PassThru -WarningAction SilentlyContinue
    $t.ExServer = $server
    $t.ExMode = 'OnPrem'
    $t.ExConnected = $true
    Write-TbLog -Level Info -Action 'Exchange connect' -Target $server
    Write-TbOk "Connected to Exchange on-premises ($server)."
}

# Uses an installed ExchangeOnlineManagement (3.7+) if there is one; otherwise downloads it from the
# PowerShell Gallery into the session folder, so nothing is installed on the machine.
function Import-TbExoModule {
    $t = $script:Tb
    if (Get-Command Connect-ExchangeOnline -ErrorAction SilentlyContinue) { return }
    $installed = Get-Module -ListAvailable -Name ExchangeOnlineManagement | Sort-Object Version -Descending | Select-Object -First 1
    if ($installed -and $installed.Version -ge [version]'3.7.0') {
        Import-Module $installed.Path -Global -DisableNameChecking -WarningAction SilentlyContinue -ErrorAction Stop
        return
    }
    $dir = Join-Path $t.SessionDir 'modules\ExchangeOnlineManagement'
    $psd = Join-Path $dir 'ExchangeOnlineManagement.psd1'
    if (-not (Test-Path -LiteralPath $psd)) {
        Write-TbInfo 'Downloading the ExchangeOnlineManagement module into the session folder (nothing is installed)...'
        if (-not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }
        $zip = Join-Path $t.SessionDir 'exo-module.zip'
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
        $ProgressPreference = 'SilentlyContinue'
        Invoke-WebRequest -Uri 'https://www.powershellgallery.com/api/v2/package/ExchangeOnlineManagement' -OutFile $zip -UseBasicParsing -ErrorAction Stop
        Expand-Archive -LiteralPath $zip -DestinationPath $dir -Force
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
        Get-ChildItem -LiteralPath $dir -Recurse -File | Unblock-File -ErrorAction SilentlyContinue
    }
    Import-Module $psd -Global -DisableNameChecking -WarningAction SilentlyContinue -ErrorAction Stop
}

function Connect-TbExchangeOnline {
    $t = $script:Tb
    $cfg = $t.Config.Exchange
    Import-TbExoModule
    $how = Read-TbChoice -Title 'Sign in to Exchange Online' -Choices @(
        'Sign in here (browser / pop-up)',
        'Device code (sign in on your own PC or phone - use this in RMM / SYSTEM shells)')
    Write-TbTitle 'Connect to Exchange Online'
    $upn = Read-TbInput -Prompt "Admin account UPN ('-' = choose at sign-in)" -Default "$($cfg.OnlineAdminUPN)"
    $cmd = Get-Command Connect-ExchangeOnline
    $p = @{ ShowBanner = $false; ErrorAction = 'Stop' }
    if ($upn) { $p.UserPrincipalName = $upn }
    if ($how -like 'Device*') { $p.Device = $true }
    if ($cfg.DisableWAM -and $cmd.Parameters.ContainsKey('DisableWAM')) { $p.DisableWAM = $true }
    if ($cmd.Parameters.ContainsKey('EXOModuleBasePath')) {
        $base = Join-Path $t.SessionDir 'exo-tmp'
        if (-not (Test-Path -LiteralPath $base)) { $null = New-Item -ItemType Directory -Path $base -Force }
        $p.EXOModuleBasePath = $base
    }
    if ($p.Device) { Write-TbInfo 'A code and URL will appear below - open the URL on any device and enter the code.' }
    else { Write-TbInfo 'Complete the sign-in in the window that opens...' }
    Connect-ExchangeOnline @p
    $org = ''
    try { $org = "$((Get-OrganizationConfig -ErrorAction Stop).Name)" } catch { }
    if (-not $org) { try { $org = "$((Get-ConnectionInformation | Select-Object -First 1).UserPrincipalName)" } catch { } }
    $t.ExServer = $org
    $t.ExMode = 'Online'
    $t.ExConnected = $true
    Write-TbLog -Level Info -Action 'Exchange Online connect' -Target $org -Detail $upn
    Write-TbOk "Connected to Exchange Online ($org)."
}

function Disconnect-TbExchange {
    $t = $script:Tb
    if ($t.ExMode -eq 'Online' -and $t.ExConnected) {
        try { Disconnect-ExchangeOnline -Confirm:$false -ErrorAction SilentlyContinue -WarningAction SilentlyContinue | Out-Null } catch { }
    }
    if ($t.ExModule) { Remove-TbImplicitModule $t.ExModule; $t.ExModule = $null }
    if ($t.ExSession) { Remove-PSSession $t.ExSession -ErrorAction SilentlyContinue; $t.ExSession = $null }
    $t.ExConnected = $false
    $t.ExMode = ''
    $t.ExServer = ''
}

# ================================================================ helpers

# Identity that works for the connected side: DN on-prem, object id / guid online.
function Get-TbExId($Obj) {
    if (Test-TbExOnline) {
        foreach ($prop in 'ExternalDirectoryObjectId', 'Guid', 'PrimarySmtpAddress') {
            $v = "$($Obj.$prop)"
            if ($v -and $v -ne '00000000-0000-0000-0000-000000000000') { return $v }
        }
    }
    return "$($Obj.DistinguishedName)"
}

function ConvertFrom-TbExSize($Value) {
    # "1.234 GB (1,325,000,000 bytes)" -> 1325000000 ; "Unlimited" -> -1
    $s = "$Value"
    if ($s -match '\(([\d,\.\s]+) bytes\)') { return [int64]($Matches[1] -replace '[^\d]', '') }
    if ($s -eq 'Unlimited') { return -1 }
    return 0
}

function Format-TbBytes([int64]$Bytes) {
    if ($Bytes -lt 0) { return 'Unlimited' }
    if ($Bytes -ge 1073741824) { return ('{0:N2} GB' -f ($Bytes / 1073741824)) }
    if ($Bytes -ge 1048576) { return ('{0:N1} MB' -f ($Bytes / 1048576)) }
    return ('{0:N0} KB' -f ($Bytes / 1024))
}

function Test-TbEmail([string]$Value) { return ($Value -match '^[^@\s]+@[^@\s]+\.[^@\s]+$') }

function Find-TbExRecipient {
    param(
        [string]$Prompt = 'Find recipient (name, alias or email; * wildcards ok)',
        [string[]]$Types,
        [string]$Search,
        [switch]$Multi
    )
    Assert-TbExchange
    if (-not $Search) { $Search = Read-TbInput -Prompt $Prompt -Mandatory }
    $p = @{ ResultSize = 300; ErrorAction = 'Stop' }
    if ($Search -match '\*') {
        $v = $Search -replace "'", "''"
        $p.Filter = "Name -like '$v' -or Alias -like '$v' -or DisplayName -like '$v' -or PrimarySmtpAddress -like '$v'"
    }
    else { $p.Anr = $Search }
    if ($Types) { $p.RecipientTypeDetails = $Types }
    $r = @(Get-Recipient @p | Sort-Object DisplayName)
    if ($r.Count -eq 0) { Write-TbWarn "No recipients match '$Search'."; Wait-TbKey; return }
    if ($r.Count -eq 1 -and -not $Multi) { return $r[0] }
    $label = { param($x) '{0,-32} {1,-38} {2}' -f (Limit-TbText $x.DisplayName 32), (Limit-TbText $x.PrimarySmtpAddress 38), $x.RecipientTypeDetails }
    if ($Multi) { return @(Show-TbMenu -Title "Recipients matching '$Search' - Space to check" -Items $r -MultiSelect -LabelScript $label) }
    return (Show-TbMenu -Title "Recipients matching '$Search' ($($r.Count))" -Items $r -LabelScript $label)
}

function Find-TbMailbox {
    param([string]$Prompt = 'Find mailbox (name, alias or email; * wildcards ok)', [string]$Search)
    $r = Find-TbExRecipient -Prompt $Prompt -Types $script:TbMailboxTypes -Search $Search
    if (-not $r) { return }
    return (Get-Mailbox -Identity (Get-TbExId $r) -ErrorAction Stop)
}

# Who to grant something to. Returns @{ Id; Label }.
function Read-TbExPrincipal {
    param([string]$Title = 'Grant to whom?', [switch]$RecipientOnly)
    $online = Test-TbExOnline
    $choices = @('Search mailboxes / recipients')
    if (-not $RecipientOnly -and $script:Tb.ADAvailable) {
        $choices += 'Search AD users'
        if (-not $online) { $choices += 'Search AD groups (security)' }
    }
    if (-not $RecipientOnly) { $choices += 'Type a name / UPN / email' }
    $how = $choices[0]
    if ($choices.Count -gt 1) { $how = Read-TbChoice -Title $Title -Choices $choices; Write-TbTitle $Title }
    switch -Wildcard ($how) {
        'Search mailboxes*' {
            $r = Find-TbExRecipient
            if (-not $r) { Stop-TbCancelled }
            return [pscustomobject]@{ Id = (Get-TbExId $r); Label = "$($r.DisplayName) <$($r.PrimarySmtpAddress)>" }
        }
        'Search AD users' {
            $u = Find-TbADUser
            if (-not $u) { Stop-TbCancelled }
            $id = "$($u.DistinguishedName)"
            if ($online) {
                $ad = Get-TbADParams
                $id = "$((Get-ADUser @ad -Identity $u.ObjectGUID -Properties UserPrincipalName).UserPrincipalName)"
            }
            return [pscustomobject]@{ Id = $id; Label = "$($u.DisplayName) ($($u.SamAccountName))" }
        }
        'Search AD groups*' {
            $g = Find-TbADGroup
            if (-not $g) { Stop-TbCancelled }
            return [pscustomobject]@{ Id = "$($g.DistinguishedName)"; Label = $g.Name }
        }
        default {
            $n = Read-TbInput -Prompt 'Name, UPN or email' -Mandatory
            return [pscustomobject]@{ Id = $n; Label = $n }
        }
    }
}

function Get-TbCalendarFolderId($Mbx) {
    # The calendar's display name is localized, so look it up instead of assuming "\Calendar".
    $path = '\Calendar'
    try {
        $f = Get-MailboxFolderStatistics -Identity (Get-TbExId $Mbx) -FolderScope Calendar -ErrorAction Stop |
            Where-Object { "$($_.FolderType)" -eq 'Calendar' } | Select-Object -First 1
        if ($f) { $path = ("$($f.FolderPath)" -replace '/', '\') }
    }
    catch { }
    return "$($Mbx.PrimarySmtpAddress):$path"
}

# ================================================================ Send As (different cmdlets per side)

function Get-TbSendAsRows($Mbx) {
    if (Test-TbExOnline) {
        foreach ($p in @(Get-RecipientPermission -Identity (Get-TbExId $Mbx) -AccessRights SendAs -ErrorAction SilentlyContinue)) {
            $u = "$($p.Trustee)"
            if ($u -like 'NT AUTHORITY\*' -or "$($p.AccessControlType)" -eq 'Deny') { continue }
            [pscustomobject]@{ Access = 'Send As'; User = $u; Detail = '' }
        }
        return
    }
    foreach ($p in @(Get-ADPermission -Identity "$($Mbx.DistinguishedName)" -ErrorAction SilentlyContinue)) {
        if ($p.IsInherited -or "$($p.Deny)" -eq 'True') { continue }
        if ("$($p.ExtendedRights)" -notmatch 'Send-As') { continue }
        $u = "$($p.User)"
        if ($u -like 'NT AUTHORITY\*') { continue }
        [pscustomobject]@{ Access = 'Send As'; User = $u; Detail = '' }
    }
}

function Add-TbSendAs($Mbx, [string]$Who) {
    if (Test-TbExOnline) { Add-RecipientPermission -Identity (Get-TbExId $Mbx) -Trustee $Who -AccessRights SendAs -Confirm:$false -ErrorAction Stop | Out-Null }
    else { Add-ADPermission -Identity "$($Mbx.DistinguishedName)" -User $Who -ExtendedRights 'Send-As' -ErrorAction Stop | Out-Null }
}

function Remove-TbSendAs($Mbx, [string]$Who) {
    if (Test-TbExOnline) { Remove-RecipientPermission -Identity (Get-TbExId $Mbx) -Trustee $Who -AccessRights SendAs -Confirm:$false -ErrorAction Stop }
    else { Remove-ADPermission -Identity "$($Mbx.DistinguishedName)" -User $Who -ExtendedRights 'Send-As' -Confirm:$false -ErrorAction Stop }
}

function Get-TbMobileStats($Mbx) {
    $id = Get-TbExId $Mbx
    if ((Test-TbExOnline) -and (Get-Command Get-EXOMobileDeviceStatistics -ErrorAction SilentlyContinue)) {
        return @(Get-EXOMobileDeviceStatistics -Mailbox $id -ErrorAction SilentlyContinue)
    }
    return @(Get-MobileDeviceStatistics -Mailbox $id -ErrorAction SilentlyContinue)
}

# ================================================================ mailbox access

function Get-TbMailboxAccessRows($Mbx) {
    $id = Get-TbExId $Mbx
    foreach ($p in @(Get-MailboxPermission -Identity $id -ErrorAction Stop)) {
        if ($p.IsInherited -or "$($p.Deny)" -eq 'True') { continue }
        $u = "$($p.User)"
        if ($u -like 'NT AUTHORITY\*' -or $u -like 'S-1-5-*') { continue }
        if ("$($p.AccessRights)" -notmatch 'FullAccess') { continue }
        [pscustomobject]@{ Access = 'Full Access'; User = $u; Detail = "$($p.AccessRights)" }
    }
    Get-TbSendAsRows $Mbx
    foreach ($d in @($Mbx.GrantSendOnBehalfTo)) {
        if ("$d") { [pscustomobject]@{ Access = 'Send on Behalf'; User = "$d"; Detail = '' } }
    }
}

function Show-TbMailboxAccessWorkspace($Mbx) {
    while ($true) {
        $m = Get-Mailbox -Identity (Get-TbExId $Mbx) -ErrorAction Stop
        $rows = @(Get-TbMailboxAccessRows $m)
        $hdr = @("$($m.DisplayName) <$($m.PrimarySmtpAddress)>", '') + @($rows | ForEach-Object { '   {0,-15} {1}' -f $_.Access, $_.User })
        if ($rows.Count -eq 0) { $hdr += '   (nobody has delegated access)' }
        $hdr += ''
        $c = Show-TbMenu -Title "Mailbox access: $($m.Alias)" -Header $hdr -Items @(
            New-TbItem 'Grant Full Access (optionally + Send As)' 'fa-add'
            New-TbItem 'Remove Full Access' 'fa-del'
            New-TbItem 'Grant Send As' 'sa-add'
            New-TbItem 'Remove Send As' 'sa-del'
            New-TbItem 'Grant Send on Behalf' 'sob-add'
            New-TbItem 'Remove Send on Behalf' 'sob-del'
            New-TbItem 'Export this list' 'export'
        )
        if (-not $c) { return }
        Write-TbTitle "Mailbox access: $($m.Alias) > $($c.Label)"
        $act = $c.Value
        Invoke-TbSafely -Name $c.Label -ScriptBlock {
            $id = Get-TbExId $m
            $addr = "$($m.PrimarySmtpAddress)"
            switch ($act) {
                'fa-add' {
                    $who = Read-TbExPrincipal -Title 'Grant Full Access to'
                    $auto = Read-TbConfirm 'Auto-map the mailbox in their Outlook?' -DefaultYes
                    Add-MailboxPermission -Identity $id -User $who.Id -AccessRights FullAccess -InheritanceType All -AutoMapping $auto -ErrorAction Stop | Out-Null
                    Write-TbLog -Action 'Grant FullAccess' -Target $addr -Detail "$($who.Label) automap=$auto"
                    Write-TbOk "Full Access granted to $($who.Label)."
                    if (Read-TbConfirm 'Also grant Send As?') {
                        Add-TbSendAs $m $who.Id
                        Write-TbLog -Action 'Grant SendAs' -Target $addr -Detail $who.Label
                        Write-TbOk 'Send As granted.'
                    }
                    Wait-TbKey
                }
                'fa-del' {
                    $sel = @($rows | Where-Object { $_.Access -eq 'Full Access' })
                    $pick = @(Show-TbMenu -Title 'Remove Full Access from (Space to check)' -Items $sel -MultiSelect -LabelScript { param($x) $x.User } | Where-Object { $_ })
                    if ($pick.Count -eq 0) { return }
                    Write-TbTitle 'Remove Full Access'
                    if (-not (Read-TbConfirm "Remove Full Access for $($pick.Count) user(s)?")) { return }
                    foreach ($x in $pick) {
                        Remove-MailboxPermission -Identity $id -User $x.User -AccessRights FullAccess -InheritanceType All -Confirm:$false -ErrorAction Stop
                        Write-TbLog -Action 'Remove FullAccess' -Target $addr -Detail $x.User
                        Write-TbOk $x.User
                    }
                    Wait-TbKey
                }
                'sa-add' {
                    $who = Read-TbExPrincipal -Title 'Grant Send As to'
                    Add-TbSendAs $m $who.Id
                    Write-TbLog -Action 'Grant SendAs' -Target $addr -Detail $who.Label
                    Write-TbOk "Send As granted to $($who.Label)."; Wait-TbKey
                }
                'sa-del' {
                    $sel = @($rows | Where-Object { $_.Access -eq 'Send As' })
                    $pick = @(Show-TbMenu -Title 'Remove Send As from (Space to check)' -Items $sel -MultiSelect -LabelScript { param($x) $x.User } | Where-Object { $_ })
                    if ($pick.Count -eq 0) { return }
                    Write-TbTitle 'Remove Send As'
                    if (-not (Read-TbConfirm "Remove Send As for $($pick.Count) user(s)?")) { return }
                    foreach ($x in $pick) {
                        Remove-TbSendAs $m $x.User
                        Write-TbLog -Action 'Remove SendAs' -Target $addr -Detail $x.User
                        Write-TbOk $x.User
                    }
                    Wait-TbKey
                }
                'sob-add' {
                    $who = Read-TbExPrincipal -Title 'Grant Send on Behalf to' -RecipientOnly
                    Set-Mailbox -Identity $id -GrantSendOnBehalfTo @{ Add = $who.Id } -ErrorAction Stop
                    Write-TbLog -Action 'Grant SendOnBehalf' -Target $addr -Detail $who.Label
                    Write-TbOk "Send on Behalf granted to $($who.Label)."; Wait-TbKey
                }
                'sob-del' {
                    $sel = @($rows | Where-Object { $_.Access -eq 'Send on Behalf' })
                    $pick = @(Show-TbMenu -Title 'Remove Send on Behalf from (Space to check)' -Items $sel -MultiSelect -LabelScript { param($x) $x.User } | Where-Object { $_ })
                    if ($pick.Count -eq 0) { return }
                    foreach ($x in $pick) {
                        Set-Mailbox -Identity $id -GrantSendOnBehalfTo @{ Remove = $x.User } -ErrorAction Stop
                        Write-TbLog -Action 'Remove SendOnBehalf' -Target $addr -Detail $x.User
                        Write-TbOk $x.User
                    }
                    Wait-TbKey
                }
                'export' { Show-TbResult -Title "Access to $addr" -InputObject $rows -ExportName "mbx-access-$($m.Alias)" }
            }
        }
    }
}

# ================================================================ calendars

$script:TbCalendarLevels = @('Reviewer', 'LimitedDetails', 'AvailabilityOnly', 'Author', 'NonEditingAuthor', 'Editor', 'PublishingEditor', 'Owner', 'None')

function Set-TbCalendarPermission {
    param([string]$Folder, [string]$User, [string]$Level, [string]$Label)
    $exists = $false
    if ($User -eq 'Default' -or $User -eq 'Anonymous') { $exists = $true }
    else {
        try { $null = Get-MailboxFolderPermission -Identity $Folder -User $User -ErrorAction Stop; $exists = $true } catch { $exists = $false }
    }
    if ($exists) { Set-MailboxFolderPermission -Identity $Folder -User $User -AccessRights $Level -ErrorAction Stop }
    else { Add-MailboxFolderPermission -Identity $Folder -User $User -AccessRights $Level -ErrorAction Stop | Out-Null }
    Write-TbLog -Action 'Set calendar permission' -Target $Folder -Detail "$Label=$Level"
}

function Show-TbCalendarWorkspace($Mbx) {
    $folder = Get-TbCalendarFolderId $Mbx
    while ($true) {
        $perms = @(Get-MailboxFolderPermission -Identity $folder -ErrorAction Stop)
        $hdr = @("Calendar: $folder", '') + @($perms | ForEach-Object { '   {0,-40} {1}' -f "$($_.User)", "$($_.AccessRights)" }) + @('')
        $items = @(
            New-TbItem 'Grant / change one person' 'set'
            New-TbItem 'Grant the same level to several people' 'bulk'
            New-TbItem 'Change Default (everyone in the org)' 'default'
            New-TbItem 'Remove people' 'remove'
        )
        if ("$($Mbx.RecipientTypeDetails)" -match 'Room|Equipment') { $items += New-TbItem 'Booking settings (auto-accept, delegates, limits)' 'booking' }
        $c = Show-TbMenu -Title "Calendar: $($Mbx.Alias)" -Header $hdr -Items $items
        if (-not $c) { return }
        Write-TbTitle "Calendar: $($Mbx.Alias) > $($c.Label)"
        $act = $c.Value
        Invoke-TbSafely -Name $c.Label -ScriptBlock {
            switch ($act) {
                'remove' {
                    $sel = @($perms | Where-Object { "$($_.User)" -notin @('Default', 'Anonymous') })
                    $pick = @(Show-TbMenu -Title 'Remove whom? (Space to check)' -Items $sel -MultiSelect -LabelScript { param($p) '{0,-40} {1}' -f "$($p.User)", "$($p.AccessRights)" } | Where-Object { $_ })
                    if ($pick.Count -eq 0) { return }
                    Write-TbTitle "Calendar: $($Mbx.Alias)"
                    if (-not (Read-TbConfirm "Remove $($pick.Count) calendar permission(s)?")) { return }
                    foreach ($x in $pick) {
                        Remove-MailboxFolderPermission -Identity $folder -User "$($x.User)" -Confirm:$false -ErrorAction Stop
                        Write-TbLog -Action 'Remove calendar permission' -Target $folder -Detail "$($x.User)"
                        Write-TbOk "$($x.User)"
                    }
                    Wait-TbKey
                }
                'default' {
                    $lvl = Read-TbChoice -Title 'Default access (everyone in the organization)' -Choices @('AvailabilityOnly', 'LimitedDetails', 'Reviewer', 'None', 'Author', 'Editor')
                    Write-TbTitle "Calendar: $($Mbx.Alias)"
                    Set-TbCalendarPermission -Folder $folder -User 'Default' -Level $lvl -Label 'Default'
                    Write-TbOk "Default is now $lvl."; Wait-TbKey
                }
                'set' {
                    $who = Read-TbExPrincipal -Title 'Calendar access for' -RecipientOnly
                    $lvl = Read-TbChoice -Title "Access level for $($who.Label)" -Choices $script:TbCalendarLevels
                    Write-TbTitle "Calendar: $($Mbx.Alias)"
                    Set-TbCalendarPermission -Folder $folder -User $who.Id -Level $lvl -Label $who.Label
                    Write-TbOk "$($who.Label) now has $lvl."; Wait-TbKey
                }
                'bulk' {
                    $people = @(Find-TbExRecipient -Prompt 'Search people' -Multi | Where-Object { $_ })
                    if ($people.Count -eq 0) { return }
                    $lvl = Read-TbChoice -Title "Access level for $($people.Count) people" -Choices $script:TbCalendarLevels
                    Write-TbTitle "Calendar: $($Mbx.Alias)"
                    foreach ($r in $people) {
                        try { Set-TbCalendarPermission -Folder $folder -User (Get-TbExId $r) -Level $lvl -Label "$($r.PrimarySmtpAddress)"; Write-TbOk "$($r.DisplayName)" }
                        catch { Write-TbErr "$($r.DisplayName): $($_.Exception.Message)" }
                    }
                    Wait-TbKey
                }
                'booking' { Show-TbBookingWorkspace $Mbx }
            }
        }
    }
}

# Gives one person the same level on several calendars (e.g. an assistant on a team's calendars, or a room list).
function Grant-TbCalendarAccessToMany {
    Assert-TbExchange
    $who = Read-TbExPrincipal -Title 'Who gets access?' -RecipientOnly
    $cals = @(Find-TbExRecipient -Prompt 'Search the calendars (mailboxes / rooms) to grant on' -Types $script:TbMailboxTypes -Multi | Where-Object { $_ })
    if ($cals.Count -eq 0) { return }
    $lvl = Read-TbChoice -Title "Access level for $($who.Label) on $($cals.Count) calendar(s)" -Choices $script:TbCalendarLevels
    Write-TbTitle 'Grant calendar access'
    foreach ($r in $cals) {
        try {
            Set-TbCalendarPermission -Folder (Get-TbCalendarFolderId $r) -User $who.Id -Level $lvl -Label $who.Label
            Write-TbOk "$($r.DisplayName)"
        }
        catch { Write-TbErr "$($r.DisplayName): $($_.Exception.Message)" }
    }
    Wait-TbKey
}

function Show-TbBookingWorkspace($Mbx) {
    $id = Get-TbExId $Mbx
    while ($true) {
        $cp = Get-CalendarProcessing -Identity $id -ErrorAction Stop
        $delegates = @($cp.ResourceDelegates | ForEach-Object { "$_" }) -join ', '
        $hdr = @(
            "Resource: $($Mbx.DisplayName) <$($Mbx.PrimarySmtpAddress)>   capacity: $($Mbx.ResourceCapacity)",
            "Processing: $($cp.AutomateProcessing)   Book-in policy (auto-accept for all): $($cp.AllBookInPolicy)",
            "Allow conflicts: $($cp.AllowConflicts)   Booking window: $($cp.BookingWindowInDays) days   Max duration: $($cp.MaximumDurationInMinutes) min",
            "Organizer in subject: $($cp.AddOrganizerToSubject)   Delete subject: $($cp.DeleteSubject)   Recurring allowed: $($cp.AllowRecurringMeetings)",
            "Delegates (approve requests): $delegates",
            ''
        )
        $c = Show-TbMenu -Title "Booking settings: $($Mbx.Alias)" -Header $hdr -Items @(
            New-TbItem 'Auto-accept bookings for everyone' 'autoaccept'
            New-TbItem 'Require approval by delegates' 'approval'
            New-TbItem 'Toggle: allow conflicts' 'conflicts'
            New-TbItem 'Toggle: show organizer + keep subject' 'subject'
            New-TbItem 'Toggle: allow recurring meetings' 'recurring'
            New-TbItem 'Booking window (days ahead)' 'window'
            New-TbItem 'Maximum meeting length (minutes)' 'duration'
            New-TbItem 'Capacity (seats)' 'capacity'
        )
        if (-not $c) { return }
        Write-TbTitle "Booking settings: $($Mbx.Alias) > $($c.Label)"
        $act = $c.Value
        Invoke-TbSafely -Name $c.Label -ScriptBlock {
            $detail = ''
            switch ($act) {
                'autoaccept' {
                    Set-CalendarProcessing -Identity $id -AutomateProcessing AutoAccept -AllBookInPolicy $true -AllRequestInPolicy $false -ResourceDelegates $null -ErrorAction Stop
                    $detail = 'AutoAccept for all'
                }
                'approval' {
                    $people = @(Find-TbExRecipient -Prompt 'Delegates who approve requests' -Types @('UserMailbox') -Multi | Where-Object { $_ })
                    if ($people.Count -eq 0) { return }
                    Set-CalendarProcessing -Identity $id -AutomateProcessing AutoAccept -AllBookInPolicy $false -AllRequestInPolicy $true -ResourceDelegates ([string[]]@($people | ForEach-Object { Get-TbExId $_ })) -ErrorAction Stop
                    $detail = 'Approval by ' + (($people | ForEach-Object { "$($_.PrimarySmtpAddress)" }) -join ', ')
                }
                'conflicts' { $v = -not ("$($cp.AllowConflicts)" -eq 'True'); Set-CalendarProcessing -Identity $id -AllowConflicts $v -ErrorAction Stop; $detail = "AllowConflicts=$v" }
                'subject' {
                    $v = -not ("$($cp.AddOrganizerToSubject)" -eq 'True' -or "$($cp.DeleteSubject)" -eq 'True')
                    # v = $true -> restore normal subjects; $false -> default Exchange behaviour (organizer replaces subject)
                    Set-CalendarProcessing -Identity $id -AddOrganizerToSubject (-not $v) -DeleteSubject (-not $v) -DeleteComments (-not $v) -ErrorAction Stop
                    $detail = "Keep subject=$v"
                }
                'recurring' { $v = -not ("$($cp.AllowRecurringMeetings)" -eq 'True'); Set-CalendarProcessing -Identity $id -AllowRecurringMeetings $v -ErrorAction Stop; $detail = "AllowRecurring=$v" }
                'window' {
                    $d = [int](Read-TbInput -Prompt 'Days ahead people can book' -Default "$($cp.BookingWindowInDays)" -Validate { param($v) $v -match '^\d+$' -and [int]$v -le 1080 })
                    Set-CalendarProcessing -Identity $id -BookingWindowInDays $d -ErrorAction Stop; $detail = "BookingWindow=$d"
                }
                'duration' {
                    $d = [int](Read-TbInput -Prompt 'Maximum minutes' -Default "$($cp.MaximumDurationInMinutes)" -Validate { param($v) $v -match '^\d+$' })
                    Set-CalendarProcessing -Identity $id -MaximumDurationInMinutes $d -ErrorAction Stop; $detail = "MaxDuration=$d"
                }
                'capacity' {
                    $d = [int](Read-TbInput -Prompt 'Seats' -Default "$($Mbx.ResourceCapacity)" -Validate { param($v) $v -match '^\d+$' })
                    Set-Mailbox -Identity $id -ResourceCapacity $d -ErrorAction Stop; $detail = "Capacity=$d"
                }
            }
            Write-TbLog -Action 'Booking settings' -Target "$($Mbx.PrimarySmtpAddress)" -Detail $detail
            Write-TbOk $detail; Wait-TbKey
        }
    }
}

# ================================================================ mailbox settings

function Show-TbEmailAddressWorkspace($Mbx) {
    while ($true) {
        $m = Get-Mailbox -Identity (Get-TbExId $Mbx) -ErrorAction Stop
        $addrs = @($m.EmailAddresses | ForEach-Object { "$_" } | Where-Object { $_ -match '^smtp:' })
        $hdr = @()
        if (-not (Test-TbExOnline)) { $hdr += "Email address policy applies: $($m.EmailAddressPolicyEnabled)" }
        $hdr += ''
        $hdr += @($addrs | ForEach-Object { if ($_ -cmatch '^SMTP:') { "   * $($_.Substring(5))   (primary)" } else { "     $($_.Substring(5))" } })
        $hdr += ''
        $c = Show-TbMenu -Title "Email addresses: $($m.Alias)" -Header $hdr -Items @(
            New-TbItem 'Add an alias address' 'add'
            New-TbItem 'Remove alias address(es)' 'remove'
            New-TbItem 'Change the primary address' 'primary'
            New-TbItem 'Show all proxy addresses (X500, SIP...)' 'all'
        )
        if (-not $c) { return }
        Write-TbTitle "Email addresses: $($m.Alias) > $($c.Label)"
        $act = $c.Value
        Invoke-TbSafely -Name $c.Label -ScriptBlock {
            $id = Get-TbExId $m
            switch ($act) {
                'add' {
                    $a = Read-TbInput -Prompt 'New alias address' -Mandatory -Validate { param($v) Test-TbEmail $v } -ValidateMessage 'Not an email address.'
                    Set-Mailbox -Identity $id -EmailAddresses @{ Add = "smtp:$a" } -ErrorAction Stop
                    Write-TbLog -Action 'Add email address' -Target "$($m.PrimarySmtpAddress)" -Detail $a
                    Write-TbOk "Added $a."; Wait-TbKey
                }
                'remove' {
                    $sel = @($addrs | Where-Object { $_ -cnotmatch '^SMTP:' })
                    $pick = @(Show-TbMenu -Title 'Remove which aliases? (Space to check)' -Items $sel -MultiSelect | Where-Object { $_ })
                    if ($pick.Count -eq 0) { return }
                    Write-TbTitle 'Remove aliases'
                    if (-not (Read-TbConfirm "Remove $($pick.Count) address(es)?")) { return }
                    Set-Mailbox -Identity $id -EmailAddresses @{ Remove = [string[]]$pick } -ErrorAction Stop
                    Write-TbLog -Action 'Remove email address' -Target "$($m.PrimarySmtpAddress)" -Detail ($pick -join '; ')
                    Write-TbOk 'Removed.'; Wait-TbKey
                }
                'primary' {
                    $new = Read-TbInput -Prompt 'New primary address' -Mandatory -Validate { param($v) Test-TbEmail $v } -ValidateMessage 'Not an email address.'
                    if ((Test-TbExOnline) -and "$($m.IsDirSynced)" -eq 'True') {
                        throw 'This mailbox is synced from on-premises AD - change the primary address on-premises (or in the on-prem Exchange tools).'
                    }
                    if (-not (Test-TbExOnline) -and "$($m.EmailAddressPolicyEnabled)" -eq 'True') {
                        Write-TbWarn 'An email address policy controls this mailbox; it has to be turned off for a manual primary address.'
                        if (-not (Read-TbConfirm 'Turn the policy off for this mailbox?' -DefaultYes)) { return }
                        Set-Mailbox -Identity $id -EmailAddressPolicyEnabled $false -ErrorAction Stop
                    }
                    if (Test-TbExOnline) { Set-Mailbox -Identity $id -WindowsEmailAddress $new -ErrorAction Stop }
                    else { Set-Mailbox -Identity $id -PrimarySmtpAddress $new -ErrorAction Stop }
                    Write-TbLog -Action 'Set primary address' -Target "$($m.PrimarySmtpAddress)" -Detail $new
                    Write-TbOk "Primary address is now $new (the old one stays as an alias)."; Wait-TbKey
                }
                'all' { Show-TbResult -Title "Proxy addresses: $($m.Alias)" -InputObject @($m.EmailAddresses | ForEach-Object { "$_" }) }
            }
        }
    }
}

function Set-TbMailboxForwarding($Mbx) {
    $m = Get-Mailbox -Identity (Get-TbExId $Mbx) -ErrorAction Stop
    Write-TbInfo "Forward to (internal): $($m.ForwardingAddress)"
    Write-TbInfo "Forward to (external): $($m.ForwardingSmtpAddress)"
    Write-TbInfo "Keep a copy:           $($m.DeliverToMailboxAndForward)"
    $how = Read-TbChoice -Title "Forwarding for $($m.Alias)" -Choices @('Forward to an internal recipient', 'Forward to an external address', 'Turn forwarding off')
    Write-TbTitle "Forwarding: $($m.Alias)"
    $id = Get-TbExId $m
    if ($how -like 'Turn*') {
        Set-Mailbox -Identity $id -ForwardingAddress $null -ForwardingSmtpAddress $null -DeliverToMailboxAndForward $false -ErrorAction Stop
        Write-TbLog -Action 'Clear forwarding' -Target "$($m.PrimarySmtpAddress)"
        Write-TbOk 'Forwarding off.'; Wait-TbKey; return
    }
    if ($how -like '*internal*') {
        $r = Find-TbExRecipient -Prompt 'Forward to'
        if (-not $r) { return }
        $keep = Read-TbConfirm 'Keep a copy in this mailbox too?' -DefaultYes
        Set-Mailbox -Identity $id -ForwardingAddress (Get-TbExId $r) -ForwardingSmtpAddress $null -DeliverToMailboxAndForward $keep -ErrorAction Stop
        $dest = "$($r.PrimarySmtpAddress)"
    }
    else {
        $dest = Read-TbInput -Prompt 'External address' -Mandatory -Validate { param($v) Test-TbEmail $v } -ValidateMessage 'Not an email address.'
        if (Test-TbExOnline) { Write-TbWarn 'Exchange Online blocks external forwarding unless the outbound spam policy allows it.' }
        else { Write-TbWarn 'External forwarding only works if your remote domain / transport settings allow it.' }
        $keep = Read-TbConfirm 'Keep a copy in this mailbox too?' -DefaultYes
        Set-Mailbox -Identity $id -ForwardingSmtpAddress "smtp:$dest" -ForwardingAddress $null -DeliverToMailboxAndForward $keep -ErrorAction Stop
    }
    Write-TbLog -Action 'Set forwarding' -Target "$($m.PrimarySmtpAddress)" -Detail "$dest keepCopy=$keep"
    Write-TbOk "Forwarding to $dest."; Wait-TbKey
}

function Set-TbMailboxAutoReply {
    param($Mbx)
    $id = Get-TbExId $Mbx
    $cur = Get-MailboxAutoReplyConfiguration -Identity $id -ErrorAction Stop
    Write-TbInfo "Current state: $($cur.AutoReplyState)   external audience: $($cur.ExternalAudience)"
    if ("$($cur.AutoReplyState)" -eq 'Scheduled') { Write-TbInfo "Scheduled: $($cur.StartTime) -> $($cur.EndTime)" }
    $state = Read-TbChoice -Title "Automatic replies for $($Mbx.Alias)" -Choices @('On', 'On between two dates', 'Off')
    Write-TbTitle "Automatic replies: $($Mbx.Alias)"
    if ($state -eq 'Off') {
        Set-MailboxAutoReplyConfiguration -Identity $id -AutoReplyState Disabled -ErrorAction Stop
        Write-TbLog -Action 'Auto-reply off' -Target "$($Mbx.PrimarySmtpAddress)"
        Write-TbOk 'Automatic replies off.'; Wait-TbKey; return
    }
    $def = ("$($cur.InternalMessage)" -replace '<[^>]+>', '' -replace '\s+', ' ').Trim()
    $internal = Read-TbInput -Prompt 'Message (internal senders)' -Default $def -Mandatory
    $external = $internal
    if (-not (Read-TbConfirm 'Use the same message for external senders?' -DefaultYes)) { $external = Read-TbInput -Prompt 'Message (external senders)' -Mandatory }
    $aud = Read-TbChoice -Title 'Reply to external senders?' -Choices @('All', 'Known', 'None')
    Write-TbTitle "Automatic replies: $($Mbx.Alias)"
    $p = @{ Identity = $id; InternalMessage = $internal; ExternalMessage = $external; ExternalAudience = $aud; ErrorAction = 'Stop' }
    if ($state -eq 'On') { $p.AutoReplyState = 'Enabled' }
    else {
        $p.AutoReplyState = 'Scheduled'
        $p.StartTime = Read-TbDate -Prompt 'Start date/time'
        $p.EndTime = Read-TbDate -Prompt 'End date/time'
    }
    Set-MailboxAutoReplyConfiguration @p
    Write-TbLog -Action 'Auto-reply on' -Target "$($Mbx.PrimarySmtpAddress)" -Detail "$($p.AutoReplyState) ext=$aud"
    Write-TbOk 'Automatic replies set.'; Wait-TbKey
}

function Set-TbMailboxQuota($Mbx) {
    $m = Get-Mailbox -Identity (Get-TbExId $Mbx) -ErrorAction Stop
    if (-not (Test-TbExOnline)) { Write-TbInfo "Uses database defaults: $($m.UseDatabaseQuotaDefaults)" }
    Write-TbInfo "Warning: $($m.IssueWarningQuota)   Prohibit send: $($m.ProhibitSendQuota)   Prohibit send/receive: $($m.ProhibitSendReceiveQuota)"
    $choices = @('Set a custom size')
    if (Test-TbExOnline) { Write-TbInfo 'Exchange Online cannot go above what the license allows.' }
    else { $choices += @('Use the database defaults', 'Unlimited') }
    $how = Read-TbChoice -Title "Quota for $($m.Alias)" -Choices $choices
    Write-TbTitle "Quota: $($m.Alias)"
    $id = Get-TbExId $m
    if ($how -like 'Use*') {
        Set-Mailbox -Identity $id -UseDatabaseQuotaDefaults $true -ErrorAction Stop; $detail = 'database defaults'
    }
    elseif ($how -eq 'Unlimited') {
        Set-Mailbox -Identity $id -UseDatabaseQuotaDefaults $false -IssueWarningQuota Unlimited -ProhibitSendQuota Unlimited -ProhibitSendReceiveQuota Unlimited -ErrorAction Stop
        $detail = 'unlimited'
    }
    else {
        $gb = [double](Read-TbInput -Prompt 'Mailbox size limit in GB (blocks send+receive)' -Mandatory -Validate { param($v) $v -match '^\d+(\.\d+)?$' -and [double]$v -gt 0 })
        $mb = [int]($gb * 1024)
        $p = @{ Identity = $id; IssueWarningQuota = "$([int]($mb * 0.9))MB"; ProhibitSendQuota = "$([int]($mb * 0.95))MB"; ProhibitSendReceiveQuota = "${mb}MB"; ErrorAction = 'Stop' }
        if (-not (Test-TbExOnline)) { $p.UseDatabaseQuotaDefaults = $false }
        Set-Mailbox @p
        $detail = "$gb GB (warn 90%, stop send 95%)"
    }
    Write-TbLog -Action 'Set quota' -Target "$($m.PrimarySmtpAddress)" -Detail $detail
    Write-TbOk "Quota: $detail"; Wait-TbKey
}

function Show-TbMailboxFolders($Mbx) {
    $rows = Get-MailboxFolderStatistics -Identity (Get-TbExId $Mbx) -ErrorAction Stop | ForEach-Object {
        $b = ConvertFrom-TbExSize $_.FolderAndSubfolderSize
        [pscustomobject]@{ Folder = "$($_.FolderPath)"; Items = $_.ItemsInFolder; SizeInclSubfolders = (Format-TbBytes $b); Bytes = $b }
    } | Sort-Object Bytes -Descending | Select-Object -First 40 Folder, Items, SizeInclSubfolders
    Show-TbResult -Title "Largest folders: $($Mbx.Alias)" -InputObject $rows -ExportName "folders-$($Mbx.Alias)"
}

function Show-TbMobileDevices($Mbx) {
    while ($true) {
        $devs = @(Get-TbMobileStats $Mbx)
        if ($devs.Count -eq 0) { Write-TbInfo 'No mobile devices.'; Wait-TbKey; return }
        $d = Show-TbMenu -Title "Mobile devices: $($Mbx.Alias) - Enter to remove one" -Items $devs -LabelScript {
            param($x) '{0,-22} {1,-22} last sync: {2,-17} {3}' -f (Limit-TbText "$($x.DeviceModel)" 22), (Limit-TbText "$($x.DeviceOS)" 22), (Format-TbDate $x.LastSuccessSync), $x.DeviceAccessState
        }
        if (-not $d) { return }
        Write-TbTitle 'Remove mobile device'
        Write-TbInfo 'Removing the partnership makes the phone resync from scratch. It does NOT wipe the phone.'
        if (Read-TbConfirm "Remove $($d.DeviceModel) ($($d.DeviceOS))?") {
            Invoke-TbSafely -Name 'Remove device' -ScriptBlock {
                $devId = "$($d.Guid)"
                if (-not $devId -or $devId -eq '00000000-0000-0000-0000-000000000000') { $devId = "$($d.Identity)" }
                Remove-MobileDevice -Identity $devId -Confirm:$false -ErrorAction Stop
                Write-TbLog -Action 'Remove mobile device' -Target "$($Mbx.PrimarySmtpAddress)" -Detail "$($d.DeviceModel)"
                Write-TbOk 'Removed.'; Wait-TbKey
            }
        }
    }
}

function Move-TbMailbox($Mbx) {
    Assert-TbExMode OnPrem
    $dbs = @(Get-MailboxDatabase -Status -ErrorAction Stop | Sort-Object Name)
    $db = Show-TbMenu -Title "Move $($Mbx.Alias) (now on $($Mbx.Database)) to..." -Items $dbs -LabelScript {
        param($x) '{0,-25} server: {1,-15} size: {2,-12} mounted: {3}' -f $x.Name, $x.Server, (Format-TbBytes (ConvertFrom-TbExSize $x.DatabaseSize)), $x.Mounted
    }
    if (-not $db) { return }
    Write-TbTitle 'Move mailbox'
    if ("$($db.Name)" -eq "$($Mbx.Database)") { Write-TbWarn 'That is the current database.'; Wait-TbKey; return }
    $archive = $false
    if ("$($Mbx.ArchiveDatabase)") { $archive = Read-TbConfirm 'Move the archive too?' -DefaultYes }
    if (-not (Read-TbConfirm "Queue a move of $($Mbx.Alias) to $($db.Name)?" -DefaultYes)) { return }
    $p = @{ Identity = "$($Mbx.DistinguishedName)"; TargetDatabase = "$($db.Name)"; BatchName = "Toolbox-$($Mbx.Alias)"; ErrorAction = 'Stop' }
    if ($archive) { $p.ArchiveTargetDatabase = "$($db.Name)" } else { $p.PrimaryOnly = $true }
    New-MoveRequest @p | Out-Null
    Write-TbLog -Action 'Move mailbox' -Target "$($Mbx.PrimarySmtpAddress)" -Detail "to $($db.Name)"
    Write-TbOk 'Move queued. Check progress under Exchange Org > Move requests.'; Wait-TbKey
}

function Set-TbMailboxType($Mbx) {
    $t = Read-TbChoice -Title "Convert $($Mbx.Alias) (now $($Mbx.RecipientTypeDetails)) to" -Choices @('Shared', 'Regular', 'Room', 'Equipment')
    Write-TbTitle 'Convert mailbox'
    if ($t -eq 'Shared' -and (Test-TbExOnline)) { Write-TbInfo 'Shared mailboxes under 50 GB need no license - you can remove it afterwards in the M365 admin center.' }
    if (-not (Read-TbConfirm "Convert $($Mbx.Alias) to $t?")) { return }
    Set-Mailbox -Identity (Get-TbExId $Mbx) -Type $t -ErrorAction Stop
    Write-TbLog -Action 'Convert mailbox' -Target "$($Mbx.PrimarySmtpAddress)" -Detail $t
    Write-TbOk "Converted to $t."
    Wait-TbKey
}

function Set-TbLitigationHold($Mbx) {
    $on = "$($Mbx.LitigationHoldEnabled)" -eq 'True'
    if ($on) {
        if (-not (Read-TbConfirm "Turn litigation hold OFF for $($Mbx.Alias)?")) { return }
        Set-Mailbox -Identity (Get-TbExId $Mbx) -LitigationHoldEnabled $false -ErrorAction Stop
    }
    else {
        $days = Read-TbInput -Prompt "Hold duration in days ('-' = indefinite)"
        $p = @{ Identity = (Get-TbExId $Mbx); LitigationHoldEnabled = $true; ErrorAction = 'Stop' }
        if ($days -match '^\d+$') { $p.LitigationHoldDuration = [int]$days }
        if (Test-TbExOnline) { Write-TbInfo 'Exchange Online needs an Exchange Online Plan 2 (or archiving add-on) license for litigation hold.' }
        Set-Mailbox @p
    }
    Write-TbLog -Action 'Litigation hold' -Target "$($Mbx.PrimarySmtpAddress)" -Detail "$(-not $on)"
    Write-TbOk "Litigation hold: $(-not $on)"; Wait-TbKey
}

# Offboarding checklist. $Manager = identity of a suggested delegate (e.g. the AD manager).
function Invoke-TbMailboxOffboard {
    param($Mbx, [string]$Manager)
    $steps = @('Convert to shared mailbox', 'Hide from address lists', 'Set an automatic reply', 'Give someone Full Access',
        'Forward new mail to someone', 'Remove mobile device partnerships')
    $pick = @(Show-TbMenu -Title "Offboard mailbox $($Mbx.Alias) - check the steps to run" -Items $steps -MultiSelect -PreSelectAll | Where-Object { $_ })
    if ($pick.Count -eq 0) { return }
    Write-TbTitle "Offboard mailbox: $($Mbx.Alias)"
    $id = Get-TbExId $Mbx
    $delegate = $null
    if ($pick -contains 'Give someone Full Access' -or $pick -contains 'Forward new mail to someone') {
        if ($Manager) {
            $mgr = Get-Recipient -Identity $Manager -ErrorAction SilentlyContinue
            if ($mgr -and (Read-TbConfirm "Use the manager $($mgr.DisplayName) <$($mgr.PrimarySmtpAddress)> as the delegate?" -DefaultYes)) { $delegate = $mgr }
        }
        if (-not $delegate) { $delegate = Find-TbExRecipient -Prompt 'Delegate (gets access / forwarded mail)'; Write-TbTitle "Offboard mailbox: $($Mbx.Alias)" }
    }
    $reply = ''
    if ($pick -contains 'Set an automatic reply') {
        $def = "$($Mbx.DisplayName) is no longer with $($script:Tb.Config.Organization)."
        if ($delegate) { $def += " Please contact $($delegate.DisplayName) at $($delegate.PrimarySmtpAddress)." }
        $reply = Read-TbInput -Prompt 'Automatic reply' -Default $def -Mandatory
    }
    if (-not (Read-TbConfirm "Run $($pick.Count) step(s) on $($Mbx.PrimarySmtpAddress)?" -DefaultYes)) { return }

    $log = New-Object System.Collections.ArrayList
    $run = {
        param([string]$Label, [scriptblock]$Do)
        try { & $Do; [void]$log.Add([pscustomobject]@{ Step = $Label; Result = 'Done' }) }
        catch { [void]$log.Add([pscustomobject]@{ Step = $Label; Result = "FAILED: $($_.Exception.Message)" }) }
    }
    if ($pick -contains 'Convert to shared mailbox') { & $run 'Convert to shared' { Set-Mailbox -Identity $id -Type Shared -ErrorAction Stop } }
    if ($pick -contains 'Hide from address lists') { & $run 'Hide from GAL' { Set-Mailbox -Identity $id -HiddenFromAddressListsEnabled $true -ErrorAction Stop } }
    if ($reply) { & $run 'Automatic reply' { Set-MailboxAutoReplyConfiguration -Identity $id -AutoReplyState Enabled -InternalMessage $reply -ExternalMessage $reply -ExternalAudience All -ErrorAction Stop } }
    if ($delegate -and $pick -contains 'Give someone Full Access') {
        & $run "Full Access for $($delegate.DisplayName)" { Add-MailboxPermission -Identity $id -User (Get-TbExId $delegate) -AccessRights FullAccess -InheritanceType All -AutoMapping $true -ErrorAction Stop | Out-Null }
    }
    if ($delegate -and $pick -contains 'Forward new mail to someone') {
        & $run "Forward to $($delegate.PrimarySmtpAddress)" { Set-Mailbox -Identity $id -ForwardingAddress (Get-TbExId $delegate) -DeliverToMailboxAndForward $true -ErrorAction Stop }
    }
    if ($pick -contains 'Remove mobile device partnerships') {
        & $run 'Remove mobile devices' {
            foreach ($d in @(Get-TbMobileStats $Mbx)) {
                $devId = "$($d.Guid)"
                if (-not $devId -or $devId -eq '00000000-0000-0000-0000-000000000000') { $devId = "$($d.Identity)" }
                Remove-MobileDevice -Identity $devId -Confirm:$false -ErrorAction Stop
            }
        }
    }
    $arr = $log.ToArray()
    Write-TbLog -Action 'Mailbox offboard' -Target "$($Mbx.PrimarySmtpAddress)" -Detail (($arr | ForEach-Object { "$($_.Step)=$($_.Result)" }) -join '; ')
    if ((Test-TbExOnline) -and $pick -contains 'Convert to shared mailbox') { Write-TbInfo 'Remember to remove the user''s license in the M365 admin center once it has converted.' }
    Show-TbResult -Title "Mailbox offboard: $($Mbx.Alias)" -InputObject $arr -ExportName "mbx-offboard-$($Mbx.Alias)"
}

# ================================================================ mailbox workspace

function Show-TbMailboxForADUser($User) {
    Assert-TbExchange
    $ad = Get-TbADParams
    $u = Get-ADUser @ad -Identity $User.ObjectGUID -Properties UserPrincipalName, mail
    $id = "$($u.DistinguishedName)"
    if (Test-TbExOnline) { $id = "$($u.UserPrincipalName)" }
    Show-TbMailboxWorkspace -Identity $id
}

function Show-TbMailboxWorkspace {
    param($Mbx, [string]$Identity)
    Assert-TbExchange
    if ($Identity) {
        $Mbx = Get-Mailbox -Identity $Identity -ErrorAction SilentlyContinue
        if (-not $Mbx) {
            Write-TbWarn 'This account has no mailbox here.'
            if (Test-TbExOnline) {
                Write-TbInfo 'In Exchange Online, a mailbox appears once the user has an Exchange license (and has synced, if synced from AD).'
                Wait-TbKey
            }
            elseif ($script:Tb.ADAvailable -and (Read-TbConfirm 'Create one now?')) { Enable-TbMailboxForUser -Identity $Identity }
            else { Wait-TbKey }
            return
        }
    }
    if (-not $Mbx) { $Mbx = Find-TbMailbox; if (-not $Mbx) { return } }
    $mid = Get-TbExId $Mbx
    $online = Test-TbExOnline
    while ($true) {
        $m = Get-Mailbox -Identity $mid -ErrorAction Stop
        $size = 'n/a'; $items = ''; $lastLogon = 'never'
        try {
            $st = Get-MailboxStatistics -Identity $mid -ErrorAction Stop
            $size = Format-TbBytes (ConvertFrom-TbExSize $st.TotalItemSize); $items = "$($st.ItemCount) items"; $lastLogon = Format-TbDate $st.LastLogonTime
        }
        catch { }
        $fwd = 'off'
        if ("$($m.ForwardingAddress)") { $fwd = "-> $($m.ForwardingAddress)" }
        elseif ("$($m.ForwardingSmtpAddress)") { $fwd = "-> $($m.ForwardingSmtpAddress)" }
        if ($fwd -ne 'off' -and "$($m.DeliverToMailboxAndForward)" -eq 'True') { $fwd += ' (keeps copy)' }
        $quota = "$($m.ProhibitSendReceiveQuota)" -replace ' \(.*\)', ''
        if ("$($m.UseDatabaseQuotaDefaults)" -eq 'True') { $quota = 'database default' }
        $archive = 'none'
        if ("$($m.ArchiveStatus)" -eq 'Active' -or "$($m.ArchiveDatabase)") { $archive = 'enabled' }
        $where = "Database: $($m.Database)"
        if ($online) { $where = 'Exchange Online'; if ("$($m.IsDirSynced)" -eq 'True') { $where += ' (synced from AD)' } }
        $hdr = @(
            "$($m.DisplayName) <$($m.PrimarySmtpAddress)>   [$($m.RecipientTypeDetails)]",
            "$where   Size: $size   $items   Last logon: $lastLogon",
            "Quota: $quota   Archive: $archive   Hidden from GAL: $($m.HiddenFromAddressListsEnabled)   Lit. hold: $($m.LitigationHoldEnabled)",
            "Forwarding: $fwd",
            ''
        )
        $menu = @(
            New-TbItem 'Mailbox access (Full Access / Send As / Send on Behalf)' 'access'
            New-TbItem 'Calendar permissions' 'calendar'
        )
        if ("$($m.RecipientTypeDetails)" -match 'Room|Equipment') { $menu += New-TbItem 'Booking settings (auto-accept, delegates, limits)' 'booking' }
        $menu += @(
            New-TbItem 'Email addresses' 'addresses'
            New-TbItem 'Forwarding' 'forward'
            New-TbItem 'Automatic replies (out of office)' 'oof'
            New-TbItem 'Largest folders' 'folders'
            New-TbItem 'Mobile devices' 'mobile'
            New-TbItem 'Quota' 'quota'
        )
        if ("$($m.HiddenFromAddressListsEnabled)" -eq 'True') { $menu += New-TbItem 'Show in address lists' 'unhide' }
        else { $menu += New-TbItem 'Hide from address lists' 'hide' }
        if ($archive -eq 'enabled') { $menu += New-TbItem 'Archive size' 'archive' } else { $menu += New-TbItem 'Enable archive' 'enablearchive' }
        $menu += New-TbItem 'Litigation hold on/off' 'lithold'
        $menu += New-TbItem 'Convert type (shared / regular / room / equipment)' 'convert'
        if (-not $online) { $menu += New-TbItem 'Move to another database' 'move' }
        $menu += New-TbItem 'Offboard mailbox (shared, hide, auto-reply, delegate...)' 'offboard'
        $menu += New-TbItem 'All mailbox properties' 'details'
        if ($script:Tb.ADAvailable) { $menu += New-TbItem 'Open the AD account' 'aduser' }
        if (-not $online) { $menu += New-TbItem 'Disable mailbox (removes Exchange attributes)' 'disable' }

        $c = Show-TbMenu -Title "Mailbox: $($m.Alias)" -Header $hdr -Items $menu
        if (-not $c) { return }
        Write-TbTitle "Mailbox: $($m.Alias) > $($c.Label)"
        $act = $c.Value
        Invoke-TbSafely -Name $c.Label -ScriptBlock {
            switch ($act) {
                'access' { Show-TbMailboxAccessWorkspace $m }
                'calendar' { Show-TbCalendarWorkspace $m }
                'booking' { Show-TbBookingWorkspace $m }
                'addresses' { Show-TbEmailAddressWorkspace $m }
                'forward' { Set-TbMailboxForwarding $m }
                'oof' { Set-TbMailboxAutoReply -Mbx $m }
                'folders' { Show-TbMailboxFolders $m }
                'mobile' { Show-TbMobileDevices $m }
                'quota' { Set-TbMailboxQuota $m }
                'hide' {
                    Set-Mailbox -Identity $mid -HiddenFromAddressListsEnabled $true -ErrorAction Stop
                    Write-TbLog -Action 'Hide from GAL' -Target "$($m.PrimarySmtpAddress)"; Write-TbOk 'Hidden.'; Wait-TbKey
                }
                'unhide' {
                    Set-Mailbox -Identity $mid -HiddenFromAddressListsEnabled $false -ErrorAction Stop
                    Write-TbLog -Action 'Show in GAL' -Target "$($m.PrimarySmtpAddress)"; Write-TbOk 'Visible again.'; Wait-TbKey
                }
                'archive' {
                    $a = Get-MailboxStatistics -Identity $mid -Archive -ErrorAction Stop
                    Write-TbInfo "Archive: $(Format-TbBytes (ConvertFrom-TbExSize $a.TotalItemSize))   $($a.ItemCount) items"
                    Wait-TbKey
                }
                'enablearchive' {
                    if (Read-TbConfirm "Enable an archive for $($m.Alias)?" -DefaultYes) {
                        Enable-Mailbox -Identity $mid -Archive -ErrorAction Stop | Out-Null
                        Write-TbLog -Action 'Enable archive' -Target "$($m.PrimarySmtpAddress)"; Write-TbOk 'Archive enabled.'
                    }
                    Wait-TbKey
                }
                'lithold' { Set-TbLitigationHold $m }
                'convert' { Set-TbMailboxType $m }
                'move' { Move-TbMailbox $m }
                'offboard' {
                    $mgr = ''
                    if ($script:Tb.ADAvailable) {
                        try {
                            $ad = Get-TbADParams
                            $adu = Get-ADUser @ad -LDAPFilter "(mail=$(ConvertTo-TbLdapValue "$($m.PrimarySmtpAddress)"))" -Properties Manager | Select-Object -First 1
                            if ($adu.Manager) {
                                $mgr = "$($adu.Manager)"
                                if ($online) { $mgr = "$((Get-ADUser @ad -Identity $adu.Manager -Properties UserPrincipalName).UserPrincipalName)" }
                            }
                        }
                        catch { }
                    }
                    Invoke-TbMailboxOffboard -Mbx $m -Manager $mgr
                }
                'details' { Show-TbResult -Title "Mailbox: $($m.Alias)" -InputObject $m -List }
                'aduser' {
                    $ad = Get-TbADParams
                    $adu = $null
                    if (-not $online) { $adu = Get-ADUser @ad -Identity "$($m.DistinguishedName)" -ErrorAction SilentlyContinue }
                    if (-not $adu) { $adu = Get-ADUser @ad -LDAPFilter "(|(mail=$(ConvertTo-TbLdapValue "$($m.PrimarySmtpAddress)"))(userPrincipalName=$(ConvertTo-TbLdapValue "$($m.UserPrincipalName)")))" | Select-Object -First 1 }
                    if ($adu) { Show-TbADUserWorkspace $adu } else { Write-TbWarn 'No matching AD account (cloud-only user?).'; Wait-TbKey }
                }
                'disable' {
                    Write-TbWarn 'Disable-Mailbox removes the Exchange attributes. The mailbox is disconnected and purged after the database retention period.'
                    Write-TbInfo 'For a leaver you usually want "Offboard mailbox" or "Convert type > Shared" instead.'
                    if (Read-TbTypedConfirm -Expected "$($m.Alias)" -What 'disabling this mailbox') {
                        Disable-Mailbox -Identity $mid -Confirm:$false -ErrorAction Stop
                        Write-TbLog -Action 'Disable mailbox' -Target "$($m.PrimarySmtpAddress)"
                        Write-TbOk 'Mailbox disabled.'
                        $script:TbExLeaveWorkspace = $true
                    }
                    Wait-TbKey
                }
            }
        }
        if ($script:TbExLeaveWorkspace) { $script:TbExLeaveWorkspace = $false; return }
    }
}

# ================================================================ create

function Select-TbMailboxDatabase([string]$Title = 'Mailbox database') {
    $dbs = @(Get-MailboxDatabase -Status -ErrorAction Stop | Sort-Object Name)
    $items = @([pscustomobject]@{ Label = '(automatic - let Exchange choose)'; Name = '' }) + @($dbs | ForEach-Object {
            [pscustomobject]@{ Label = ('{0,-25} server: {1,-15} size: {2,-12} free: {3}' -f $_.Name, $_.Server, (Format-TbBytes (ConvertFrom-TbExSize $_.DatabaseSize)), (Format-TbBytes (ConvertFrom-TbExSize $_.AvailableNewMailboxSpace))); Name = "$($_.Name)" }
        })
    $p = Show-TbMenu -Title $Title -Items $items
    if (-not $p) { Stop-TbCancelled }
    return $p.Name
}

function Enable-TbMailboxForUser {
    param([string]$Identity, [switch]$Quiet)
    Assert-TbExMode OnPrem
    if (-not $Identity) {
        $u = Find-TbADUser -Prompt 'Create a mailbox for which AD user?'
        if (-not $u) { return }
        $Identity = "$($u.DistinguishedName)"
    }
    $existing = Get-Recipient -Identity $Identity -ErrorAction SilentlyContinue
    if ($existing -and "$($existing.RecipientTypeDetails)" -like '*Mailbox') { Write-TbWarn "Already has a mailbox: $($existing.PrimarySmtpAddress)"; Wait-TbKey; return }
    $db = Select-TbMailboxDatabase -Title 'Create the mailbox on which database?'
    Write-TbTitle 'Create mailbox'
    $archive = Read-TbConfirm 'Also enable an archive?'
    $p = @{ Identity = $Identity; ErrorAction = 'Stop' }
    if ($db) { $p.Database = $db }
    if ($script:Tb.ADServer) { $p.DomainController = $script:Tb.ADServer }
    # A user created seconds ago may not have replicated to the DC Exchange uses yet - retry a few times.
    $mbx = $null
    for ($i = 1; $i -le 4 -and -not $mbx; $i++) {
        try { $mbx = Enable-Mailbox @p }
        catch {
            if ($i -eq 4 -or $_.Exception.Message -notmatch "couldn't be found|could not be found|wasn't found") { throw }
            Write-TbInfo "Waiting for AD replication ($i/3)..."
            Start-Sleep -Seconds 10
        }
    }
    if ($archive) { Enable-Mailbox -Identity $Identity -Archive -ErrorAction Stop | Out-Null }
    Write-TbLog -Action 'Enable mailbox' -Target "$($mbx.PrimarySmtpAddress)" -Detail "db=$($mbx.Database) archive=$archive"
    Write-TbOk "Mailbox created: $($mbx.PrimarySmtpAddress) on $($mbx.Database)."
    if (-not $Quiet) { Wait-TbKey }
}

function New-TbResourceMailbox {
    param([ValidateSet('Shared', 'Room', 'Equipment')][string]$Kind = 'Shared')
    Assert-TbExchange
    $online = Test-TbExOnline
    $example = 'Accounts Payable'
    if ($Kind -eq 'Room') { $example = 'Conf Room 2A' } elseif ($Kind -eq 'Equipment') { $example = 'Pool Car 1' }
    $name = Read-TbInput -Prompt "Display name (e.g. $example)" -Mandatory
    $alias = Read-TbInput -Prompt 'Alias' -Default (($name -replace '[^A-Za-z0-9]', '').ToLower()) -Mandatory -Validate { param($v) $v -match '^[A-Za-z0-9\.\-_]+$' }
    $smtp = Read-TbInput -Prompt "Primary address ('-' = automatic)"
    $capacity = ''
    if ($Kind -eq 'Room') { $capacity = Read-TbInput -Prompt "Capacity / seats ('-' = skip)" -Validate { param($v) $v -match '^\d+$' } }
    $ou = ''
    $db = ''
    if (-not $online) {
        $ou = "$($script:Tb.Config.Exchange.SharedMailboxOU)"
        if (-not $ou -and $script:Tb.ADAvailable) { $ou = Select-TbADOU -Title "OU for the $Kind mailbox account"; Write-TbTitle "New $Kind mailbox" }
        $db = Select-TbMailboxDatabase
        Write-TbTitle "New $Kind mailbox"
    }
    $members = @()
    if ($Kind -eq 'Shared' -and (Read-TbConfirm 'Give people Full Access + Send As now?' -DefaultYes)) {
        $members = @(Find-TbExRecipient -Prompt 'Search people to add' -Types @('UserMailbox') -Multi | Where-Object { $_ })
        Write-TbTitle "New $Kind mailbox"
    }
    if (-not (Read-TbConfirm "Create $Kind mailbox $name <$alias>?" -DefaultYes)) { return }
    $p = @{ Name = $name; DisplayName = $name; Alias = $alias; ErrorAction = 'Stop' }
    $p[$Kind] = $true
    if ($smtp) { $p.PrimarySmtpAddress = $smtp }
    if ($ou) { $p.OrganizationalUnit = $ou }
    if ($db) { $p.Database = $db }
    if (-not $online -and $script:Tb.ADServer) { $p.DomainController = $script:Tb.ADServer }
    $mbx = New-Mailbox @p
    Write-TbLog -Action "New $Kind mailbox" -Target "$($mbx.PrimarySmtpAddress)"
    Write-TbOk "Created $($mbx.PrimarySmtpAddress)."
    if ($capacity) {
        try { Set-Mailbox -Identity (Get-TbExId $mbx) -ResourceCapacity ([int]$capacity) -ErrorAction Stop } catch { Write-TbWarn "Capacity not set: $($_.Exception.Message)" }
    }
    foreach ($r in $members) {
        try {
            Add-MailboxPermission -Identity (Get-TbExId $mbx) -User (Get-TbExId $r) -AccessRights FullAccess -InheritanceType All -AutoMapping $true -ErrorAction Stop | Out-Null
            Add-TbSendAs $mbx (Get-TbExId $r)
            Write-TbLog -Action 'Grant FullAccess+SendAs' -Target "$($mbx.PrimarySmtpAddress)" -Detail "$($r.PrimarySmtpAddress)"
            Write-TbOk "$($r.DisplayName)"
        }
        catch { Write-TbErr "$($r.DisplayName): $($_.Exception.Message)" }
    }
    if ($online) { Write-TbInfo 'New mailboxes can take a minute to appear everywhere in Exchange Online.' }
    if (Read-TbConfirm 'Open the new mailbox?' -DefaultYes) { Show-TbMailboxWorkspace -Mbx $mbx }
}

# ================================================================ lookups

function Show-TbMailboxesUserCanAccess {
    Assert-TbExchange
    $who = Read-TbExPrincipal -Title 'Whose access do you want to list?'
    Write-TbTitle 'Mailboxes a user can access'
    $online = Test-TbExOnline
    $rows = New-Object System.Collections.ArrayList
    $rec = Get-Recipient -Identity $who.Id -ErrorAction SilentlyContinue

    if ($online) {
        Write-TbInfo 'Send As...'
        foreach ($p in @(Get-RecipientPermission -Trustee $who.Id -AccessRights SendAs -ResultSize Unlimited -ErrorAction SilentlyContinue)) {
            [void]$rows.Add([pscustomobject]@{ Mailbox = "$($p.Identity)"; Access = 'Send As'; Inherited = $false })
        }
        $sendAs = $false
    }
    else { $sendAs = Read-TbConfirm 'Also check Send As (much slower in big orgs)?' }

    if ($rec) {
        Write-TbInfo 'Send on Behalf...'
        $dnEsc = "$($rec.DistinguishedName)" -replace "'", "''"
        foreach ($m in @(Get-Mailbox -ResultSize Unlimited -Filter "GrantSendOnBehalfTo -eq '$dnEsc'" -ErrorAction SilentlyContinue)) {
            [void]$rows.Add([pscustomobject]@{ Mailbox = "$($m.DisplayName) <$($m.PrimarySmtpAddress)>"; Access = 'Send on Behalf'; Inherited = $false })
        }
    }

    Write-TbInfo 'Full Access - scanning every mailbox, this can take a while...'
    $all = @(Get-Mailbox -ResultSize Unlimited -ErrorAction Stop)
    $i = 0
    foreach ($m in $all) {
        $i++
        if ($i % 25 -eq 0) { Write-Progress -Activity 'Checking mailboxes' -Status "$i of $($all.Count)" -PercentComplete (100 * $i / $all.Count) }
        $id = Get-TbExId $m
        foreach ($p in @(Get-MailboxPermission -Identity $id -User $who.Id -ErrorAction SilentlyContinue)) {
            if ("$($p.AccessRights)" -match 'FullAccess' -and "$($p.Deny)" -ne 'True') {
                [void]$rows.Add([pscustomobject]@{ Mailbox = "$($m.DisplayName) <$($m.PrimarySmtpAddress)>"; Access = 'Full Access'; Inherited = $p.IsInherited })
            }
        }
        if ($sendAs) {
            foreach ($p in @(Get-ADPermission -Identity "$($m.DistinguishedName)" -User $who.Id -ErrorAction SilentlyContinue)) {
                if ("$($p.ExtendedRights)" -match 'Send-As') { [void]$rows.Add([pscustomobject]@{ Mailbox = "$($m.DisplayName) <$($m.PrimarySmtpAddress)>"; Access = 'Send As'; Inherited = $p.IsInherited }) }
            }
        }
    }
    Write-Progress -Activity 'Checking mailboxes' -Completed
    Show-TbResult -Title "Mailboxes $($who.Label) can access" -InputObject ($rows.ToArray() | Sort-Object Mailbox, Access) -ExportName 'user-mailbox-access'
}

function Show-TbSharedMailboxReport {
    Assert-TbExchange
    Write-TbInfo 'Reading shared mailboxes and who can open them...'
    $rows = foreach ($m in @(Get-Mailbox -RecipientTypeDetails SharedMailbox -ResultSize Unlimited -ErrorAction Stop | Sort-Object DisplayName)) {
        $users = @(Get-MailboxPermission -Identity (Get-TbExId $m) -ErrorAction SilentlyContinue | Where-Object {
                -not $_.IsInherited -and "$($_.AccessRights)" -match 'FullAccess' -and "$($_.User)" -notlike 'NT AUTHORITY\*' -and "$($_.User)" -notlike 'S-1-5-*'
            } | ForEach-Object { "$($_.User)" })
        $sa = @(Get-TbSendAsRows $m | ForEach-Object { $_.User })
        [pscustomobject]@{ Mailbox = "$($m.DisplayName)"; Address = "$($m.PrimarySmtpAddress)"; FullAccess = ($users -join ', '); SendAs = ($sa -join ', '); Hidden = $m.HiddenFromAddressListsEnabled }
    }
    Show-TbResult -Title 'Shared mailboxes - Full Access and Send As' -InputObject $rows -ExportName 'shared-mailboxes'
}

function Show-TbForwardingReport {
    Assert-TbExchange
    $rows = Get-Mailbox -ResultSize Unlimited -Filter "ForwardingAddress -ne `$null -or ForwardingSmtpAddress -ne `$null" -ErrorAction Stop |
        Sort-Object DisplayName |
        Select-Object DisplayName, PrimarySmtpAddress, ForwardingAddress, ForwardingSmtpAddress, DeliverToMailboxAndForward
    Show-TbResult -Title 'Mailboxes with forwarding set' -InputObject $rows -ExportName 'forwarding'
}

function Show-TbCalendarPermissionReport {
    Assert-TbExchange
    $kind = Read-TbChoice -Title 'Calendar permission report for' -Choices @('Rooms and equipment', 'Shared mailboxes', 'One mailbox')
    Write-TbTitle 'Calendar permission report'
    $mbxs = @()
    switch ($kind) {
        'Rooms and equipment' { $mbxs = @(Get-Mailbox -RecipientTypeDetails RoomMailbox, EquipmentMailbox -ResultSize Unlimited -ErrorAction Stop) }
        'Shared mailboxes' { $mbxs = @(Get-Mailbox -RecipientTypeDetails SharedMailbox -ResultSize Unlimited -ErrorAction Stop) }
        default { $one = Find-TbMailbox; if (-not $one) { return }; $mbxs = @($one) }
    }
    $rows = foreach ($m in $mbxs) {
        $f = Get-TbCalendarFolderId $m
        foreach ($p in @(Get-MailboxFolderPermission -Identity $f -ErrorAction SilentlyContinue)) {
            [pscustomobject]@{ Calendar = "$($m.DisplayName)"; User = "$($p.User)"; Access = "$($p.AccessRights)" }
        }
    }
    Show-TbResult -Title "Calendar permissions - $kind" -InputObject $rows -ExportName 'calendar-permissions'
}

# ================================================================ distribution groups

function Find-TbDistributionGroup {
    param([string]$Search)
    Assert-TbExchange
    $r = Find-TbExRecipient -Prompt 'Find distribution group (name or email; * ok)' -Types @('MailUniversalDistributionGroup', 'MailUniversalSecurityGroup', 'MailNonUniversalGroup', 'RoomList') -Search $Search
    if (-not $r) { return }
    return (Get-DistributionGroup -Identity (Get-TbExId $r) -ErrorAction Stop)
}

function Show-TbDistributionGroupWorkspace {
    param($Group)
    Assert-TbExchange
    if (-not $Group) { $Group = Find-TbDistributionGroup; if (-not $Group) { return } }
    $gid = Get-TbExId $Group
    while ($true) {
        $g = Get-DistributionGroup -Identity $gid -ErrorAction Stop
        $members = @(Get-DistributionGroupMember -Identity $gid -ResultSize Unlimited -ErrorAction Stop | Sort-Object DisplayName)
        $owners = @($g.ManagedBy | ForEach-Object { "$_".Split('/')[-1] }) -join ', '
        $hdr = @(
            "$($g.DisplayName) <$($g.PrimarySmtpAddress)>   [$($g.RecipientTypeDetails)]",
            "Members: $($members.Count)   Owners: $owners",
            "Only internal senders: $($g.RequireSenderAuthenticationEnabled)   Hidden from GAL: $($g.HiddenFromAddressListsEnabled)   Join: $($g.MemberJoinRestriction)",
            ''
        )
        if ("$($g.IsDirSynced)" -eq 'True') { $hdr = @('*** Synced from on-prem AD - change it on-premises ***') + $hdr }
        $c = Show-TbMenu -Title "Distribution group: $($g.Alias)" -Header $hdr -Items @(
            New-TbItem 'Members' 'members'
            New-TbItem 'Add members' 'add'
            New-TbItem 'Remove members' 'remove'
            New-TbItem 'Copy members from another group' 'copy'
            New-TbItem 'Owners (managed by)' 'owners'
            New-TbItem 'Who can send to this group' 'senders'
            New-TbItem 'Toggle: accept mail from external senders' 'external'
            New-TbItem 'Toggle: hidden from address lists' 'hide'
            New-TbItem 'Email addresses' 'addresses'
            New-TbItem 'Delete group' 'delete'
        )
        if (-not $c) { return }
        Write-TbTitle "Distribution group: $($g.Alias) > $($c.Label)"
        $act = $c.Value
        $script:TbDlLeave = $false
        Invoke-TbSafely -Name $c.Label -ScriptBlock {
            $addr = "$($g.PrimarySmtpAddress)"
            switch ($act) {
                'members' { Show-TbResult -Title "Members of $($g.DisplayName)" -InputObject ($members | Select-Object DisplayName, PrimarySmtpAddress, RecipientTypeDetails) -ExportName "dl-$($g.Alias)" }
                'add' {
                    $new = @(Find-TbExRecipient -Prompt 'Search recipients to add' -Multi | Where-Object { $_ })
                    if ($new.Count -eq 0) { return }
                    Write-TbTitle "Add to $($g.DisplayName)"
                    foreach ($r in $new) {
                        try {
                            Add-DistributionGroupMember -Identity $gid -Member (Get-TbExId $r) -BypassSecurityGroupManagerCheck -ErrorAction Stop
                            Write-TbLog -Action 'Add DL member' -Target $addr -Detail "$($r.PrimarySmtpAddress)"
                            Write-TbOk "$($r.DisplayName)"
                        }
                        catch { Write-TbErr "$($r.DisplayName): $($_.Exception.Message)" }
                    }
                    Wait-TbKey
                }
                'remove' {
                    $pick = @(Show-TbMenu -Title "Remove from $($g.DisplayName) (Space to check)" -Items $members -MultiSelect -LabelScript { param($x) '{0,-32} {1}' -f (Limit-TbText $x.DisplayName 32), $x.PrimarySmtpAddress } | Where-Object { $_ })
                    if ($pick.Count -eq 0) { return }
                    Write-TbTitle "Remove from $($g.DisplayName)"
                    if (-not (Read-TbConfirm "Remove $($pick.Count) member(s)?")) { return }
                    foreach ($r in $pick) {
                        try {
                            Remove-DistributionGroupMember -Identity $gid -Member (Get-TbExId $r) -BypassSecurityGroupManagerCheck -Confirm:$false -ErrorAction Stop
                            Write-TbLog -Action 'Remove DL member' -Target $addr -Detail "$($r.PrimarySmtpAddress)"
                            Write-TbOk "$($r.DisplayName)"
                        }
                        catch { Write-TbErr "$($r.DisplayName): $($_.Exception.Message)" }
                    }
                    Wait-TbKey
                }
                'copy' {
                    $src = Find-TbDistributionGroup
                    if (-not $src) { return }
                    $have = @($members | ForEach-Object { "$($_.PrimarySmtpAddress)" })
                    $missing = @(Get-DistributionGroupMember -Identity (Get-TbExId $src) -ResultSize Unlimited | Where-Object { $have -notcontains "$($_.PrimarySmtpAddress)" })
                    if ($missing.Count -eq 0) { Write-TbOk 'Nothing to copy.'; Wait-TbKey; return }
                    $pick = @(Show-TbMenu -Title "Members of $($src.DisplayName) not in $($g.DisplayName)" -Items $missing -MultiSelect -PreSelectAll -LabelScript { param($x) '{0,-32} {1}' -f (Limit-TbText $x.DisplayName 32), $x.PrimarySmtpAddress } | Where-Object { $_ })
                    if ($pick.Count -eq 0) { return }
                    Write-TbTitle 'Copy members'
                    foreach ($r in $pick) {
                        try { Add-DistributionGroupMember -Identity $gid -Member (Get-TbExId $r) -BypassSecurityGroupManagerCheck -ErrorAction Stop; Write-TbOk "$($r.DisplayName)" }
                        catch { Write-TbErr "$($r.DisplayName): $($_.Exception.Message)" }
                    }
                    Write-TbLog -Action 'Copy DL members' -Target $addr -Detail "from $($src.PrimarySmtpAddress): $($pick.Count)"
                    Wait-TbKey
                }
                'owners' {
                    $how = Read-TbChoice -Title "Owners of $($g.DisplayName): $owners" -Choices @('Add an owner', 'Remove an owner')
                    Write-TbTitle 'Owners'
                    if ($how -like 'Add*') {
                        $who = Read-TbExPrincipal -Title 'New owner' -RecipientOnly
                        Set-DistributionGroup -Identity $gid -ManagedBy @{ Add = $who.Id } -BypassSecurityGroupManagerCheck -ErrorAction Stop
                        Write-TbLog -Action 'Add DL owner' -Target $addr -Detail $who.Label
                    }
                    else {
                        $o = Show-TbMenu -Title 'Remove which owner?' -Items @($g.ManagedBy | ForEach-Object { "$_" })
                        if (-not $o) { return }
                        Set-DistributionGroup -Identity $gid -ManagedBy @{ Remove = $o } -BypassSecurityGroupManagerCheck -ErrorAction Stop
                        Write-TbLog -Action 'Remove DL owner' -Target $addr -Detail $o
                    }
                    Write-TbOk 'Saved.'; Wait-TbKey
                }
                'senders' {
                    $allowed = @($g.AcceptMessagesOnlyFromSendersOrMembers | ForEach-Object { "$_" })
                    if ($allowed.Count) { Write-TbInfo "Only these can send: $($allowed -join ', ')" } else { Write-TbInfo 'Anyone allowed by the internal/external setting can send.' }
                    $how = Read-TbChoice -Title 'Restrict senders' -Choices @('Add allowed sender(s)', 'Remove an allowed sender', 'Allow everyone again')
                    Write-TbTitle 'Who can send'
                    if ($how -like 'Add*') {
                        $s = @(Find-TbExRecipient -Prompt 'Allowed senders (people or groups)' -Multi | Where-Object { $_ })
                        foreach ($r in $s) { Set-DistributionGroup -Identity $gid -AcceptMessagesOnlyFromSendersOrMembers @{ Add = (Get-TbExId $r) } -BypassSecurityGroupManagerCheck -ErrorAction Stop }
                        Write-TbLog -Action 'DL allowed senders add' -Target $addr -Detail (($s | ForEach-Object { "$($_.PrimarySmtpAddress)" }) -join ', ')
                    }
                    elseif ($how -like 'Remove*') {
                        $o = Show-TbMenu -Title 'Remove which?' -Items $allowed
                        if (-not $o) { return }
                        Set-DistributionGroup -Identity $gid -AcceptMessagesOnlyFromSendersOrMembers @{ Remove = $o } -BypassSecurityGroupManagerCheck -ErrorAction Stop
                        Write-TbLog -Action 'DL allowed senders remove' -Target $addr -Detail $o
                    }
                    else {
                        Set-DistributionGroup -Identity $gid -AcceptMessagesOnlyFromSendersOrMembers $null -BypassSecurityGroupManagerCheck -ErrorAction Stop
                        Write-TbLog -Action 'DL allowed senders cleared' -Target $addr
                    }
                    Write-TbOk 'Saved.'; Wait-TbKey
                }
                'external' {
                    $now = "$($g.RequireSenderAuthenticationEnabled)" -eq 'True'
                    Set-DistributionGroup -Identity $gid -RequireSenderAuthenticationEnabled (-not $now) -BypassSecurityGroupManagerCheck -ErrorAction Stop
                    Write-TbLog -Action 'DL external senders' -Target $addr -Detail "requireAuth=$(-not $now)"
                    if ($now) { Write-TbOk 'External senders can now mail this group.' } else { Write-TbOk 'Only internal senders can mail this group now.' }
                    Wait-TbKey
                }
                'hide' {
                    $now = "$($g.HiddenFromAddressListsEnabled)" -eq 'True'
                    Set-DistributionGroup -Identity $gid -HiddenFromAddressListsEnabled (-not $now) -BypassSecurityGroupManagerCheck -ErrorAction Stop
                    Write-TbLog -Action 'DL hidden' -Target $addr -Detail "$(-not $now)"
                    Write-TbOk "Hidden from GAL: $(-not $now)"; Wait-TbKey
                }
                'addresses' { Show-TbResult -Title "Addresses of $($g.DisplayName)" -InputObject @($g.EmailAddresses | ForEach-Object { "$_" }) }
                'delete' {
                    Write-TbInfo "Members ($($members.Count)) are logged before deleting."
                    if (Read-TbTypedConfirm -Expected "$($g.Alias)" -What "deleting $($g.DisplayName)") {
                        Write-TbLog -Action 'DL delete snapshot' -Target $addr -Detail (($members | ForEach-Object { "$($_.PrimarySmtpAddress)" }) -join '; ')
                        Remove-DistributionGroup -Identity $gid -BypassSecurityGroupManagerCheck -Confirm:$false -ErrorAction Stop
                        Write-TbLog -Action 'Delete DL' -Target $addr
                        Write-TbOk 'Deleted.'
                        $script:TbDlLeave = $true
                    }
                    Wait-TbKey
                }
            }
        }
        if ($script:TbDlLeave) { return }
    }
}

function New-TbDistributionGroup {
    Assert-TbExchange
    $online = Test-TbExOnline
    $name = Read-TbInput -Prompt 'Group name' -Mandatory
    $alias = Read-TbInput -Prompt 'Alias' -Default (($name -replace '[^A-Za-z0-9]', '').ToLower()) -Mandatory -Validate { param($v) $v -match '^[A-Za-z0-9\.\-_]+$' }
    $smtp = Read-TbInput -Prompt "Primary address ('-' = automatic)"
    $type = Read-TbChoice -Title 'Group type' -Choices @('Distribution', 'Security (mail-enabled)', 'Room list (for room finder)')
    Write-TbTitle 'New distribution group'
    $ou = ''
    if (-not $online) {
        $ou = "$($script:Tb.Config.Exchange.DistributionGroupOU)"
        if (-not $ou -and $script:Tb.ADAvailable) { $ou = Select-TbADOU -Title 'OU for the group'; Write-TbTitle 'New distribution group' }
    }
    $external = $false
    if ($type -notlike 'Room*') { $external = Read-TbConfirm 'Allow mail from external senders?' }
    $members = @()
    $prompt = 'Search members'
    if ($type -like 'Room*') { $prompt = 'Search the rooms to include' }
    if (Read-TbConfirm 'Add members now?' -DefaultYes) { $members = @(Find-TbExRecipient -Prompt $prompt -Multi | Where-Object { $_ }); Write-TbTitle 'New distribution group' }
    if (-not (Read-TbConfirm "Create $name <$alias> with $($members.Count) member(s)?" -DefaultYes)) { return }
    $p = @{ Name = $name; DisplayName = $name; Alias = $alias; ErrorAction = 'Stop' }
    if ($type -like 'Security*') { $p.Type = 'Security' } else { $p.Type = 'Distribution' }
    if ($type -like 'Room*') { $p.RoomList = $true }
    if ($smtp) { $p.PrimarySmtpAddress = $smtp }
    if ($ou) { $p.OrganizationalUnit = $ou }
    if ($members.Count) { $p.Members = [string[]]@($members | ForEach-Object { Get-TbExId $_ }) }
    $g = New-DistributionGroup @p
    if ($external) { Set-DistributionGroup -Identity (Get-TbExId $g) -RequireSenderAuthenticationEnabled $false -ErrorAction Stop }
    Write-TbLog -Action 'New distribution group' -Target "$($g.PrimarySmtpAddress)" -Detail "type=$type members=$($members.Count) external=$external"
    Write-TbOk "Created $($g.PrimarySmtpAddress)."
    if (Read-TbConfirm 'Open it?' -DefaultYes) { Show-TbDistributionGroupWorkspace -Group $g }
}

function Show-TbRecipientGroupMembership {
    Assert-TbExchange
    $r = Find-TbExRecipient -Prompt 'Whose distribution group memberships?'
    if (-not $r) { return }
    $dnEsc = "$($r.DistinguishedName)" -replace "'", "''"
    if (Test-TbExOnline) {
        # Includes Microsoft 365 groups.
        $groups = Get-Recipient -ResultSize Unlimited -Filter "Members -eq '$dnEsc'" -ErrorAction Stop
    }
    else {
        $groups = Get-DistributionGroup -ResultSize Unlimited -Filter "Members -eq '$dnEsc'" -ErrorAction Stop
    }
    $rows = $groups | Sort-Object DisplayName | Select-Object DisplayName, PrimarySmtpAddress, RecipientTypeDetails
    Show-TbResult -Title "Groups $($r.DisplayName) is a member of" -InputObject $rows -ExportName 'recipient-groups'
}

# ================================================================ Microsoft 365 groups (online only)

function Show-TbUnifiedGroupWorkspace {
    Assert-TbExMode Online
    $r = Find-TbExRecipient -Prompt 'Find Microsoft 365 group (name or email; * ok)' -Types @('GroupMailbox')
    if (-not $r) { return }
    $gid = Get-TbExId $r
    while ($true) {
        $g = Get-UnifiedGroup -Identity $gid -ErrorAction Stop
        $members = @(Get-UnifiedGroupLinks -Identity $gid -LinkType Members -ResultSize Unlimited -ErrorAction Stop | Sort-Object DisplayName)
        $owners = @(Get-UnifiedGroupLinks -Identity $gid -LinkType Owners -ResultSize Unlimited -ErrorAction Stop | Sort-Object DisplayName)
        $hdr = @(
            "$($g.DisplayName) <$($g.PrimarySmtpAddress)>   [$($g.AccessType)]",
            "Members: $($members.Count)   Owners: $(($owners | ForEach-Object { $_.DisplayName }) -join ', ')",
            "Only internal senders: $($g.RequireSenderAuthenticationEnabled)   Hidden from GAL: $($g.HiddenFromAddressListsEnabled)   Hidden from Outlook: $($g.HiddenFromExchangeClientsEnabled)",
            ''
        )
        $c = Show-TbMenu -Title "M365 group: $($g.Alias)" -Header $hdr -Items @(
            New-TbItem 'Members' 'members'
            New-TbItem 'Add members' 'add'
            New-TbItem 'Remove members' 'remove'
            New-TbItem 'Add an owner' 'addowner'
            New-TbItem 'Remove an owner' 'removeowner'
            New-TbItem 'Toggle: accept mail from external senders' 'external'
            New-TbItem 'Toggle: hidden from address lists' 'hide'
            New-TbItem 'Privacy: Public / Private' 'privacy'
        )
        if (-not $c) { return }
        Write-TbTitle "M365 group: $($g.Alias) > $($c.Label)"
        $act = $c.Value
        Invoke-TbSafely -Name $c.Label -ScriptBlock {
            $addr = "$($g.PrimarySmtpAddress)"
            switch ($act) {
                'members' { Show-TbResult -Title "Members of $($g.DisplayName)" -InputObject ($members | Select-Object DisplayName, PrimarySmtpAddress) -ExportName "m365-$($g.Alias)" }
                'add' {
                    $new = @(Find-TbExRecipient -Prompt 'Search people to add' -Types @('UserMailbox', 'MailUser') -Multi | Where-Object { $_ })
                    if ($new.Count -eq 0) { return }
                    Add-UnifiedGroupLinks -Identity $gid -LinkType Members -Links ([string[]]@($new | ForEach-Object { "$($_.PrimarySmtpAddress)" })) -ErrorAction Stop
                    Write-TbLog -Action 'Add M365 group members' -Target $addr -Detail (($new | ForEach-Object { "$($_.PrimarySmtpAddress)" }) -join ', ')
                    Write-TbOk "Added $($new.Count)."; Wait-TbKey
                }
                'remove' {
                    $pick = @(Show-TbMenu -Title 'Remove whom? (Space to check)' -Items $members -MultiSelect -LabelScript { param($x) '{0,-32} {1}' -f (Limit-TbText $x.DisplayName 32), $x.PrimarySmtpAddress } | Where-Object { $_ })
                    if ($pick.Count -eq 0) { return }
                    $ownerAddrs = @($owners | ForEach-Object { "$($_.PrimarySmtpAddress)" })
                    $blocked = @($pick | Where-Object { $ownerAddrs -contains "$($_.PrimarySmtpAddress)" })
                    if ($blocked.Count) { Write-TbWarn ("Owners must be removed as owners first: " + (($blocked | ForEach-Object { $_.DisplayName }) -join ', ')) }
                    $pick = @($pick | Where-Object { $ownerAddrs -notcontains "$($_.PrimarySmtpAddress)" })
                    if ($pick.Count -eq 0) { Wait-TbKey; return }
                    Write-TbTitle 'Remove members'
                    if (-not (Read-TbConfirm "Remove $($pick.Count) member(s)?")) { return }
                    Remove-UnifiedGroupLinks -Identity $gid -LinkType Members -Links ([string[]]@($pick | ForEach-Object { "$($_.PrimarySmtpAddress)" })) -Confirm:$false -ErrorAction Stop
                    Write-TbLog -Action 'Remove M365 group members' -Target $addr -Detail (($pick | ForEach-Object { "$($_.PrimarySmtpAddress)" }) -join ', ')
                    Write-TbOk 'Removed.'; Wait-TbKey
                }
                'addowner' {
                    $o = Find-TbExRecipient -Prompt 'New owner' -Types @('UserMailbox')
                    if (-not $o) { return }
                    $a = "$($o.PrimarySmtpAddress)"
                    if (@($members | ForEach-Object { "$($_.PrimarySmtpAddress)" }) -notcontains $a) { Add-UnifiedGroupLinks -Identity $gid -LinkType Members -Links $a -ErrorAction Stop }
                    Add-UnifiedGroupLinks -Identity $gid -LinkType Owners -Links $a -ErrorAction Stop
                    Write-TbLog -Action 'Add M365 group owner' -Target $addr -Detail $a
                    Write-TbOk "$($o.DisplayName) is now an owner."; Wait-TbKey
                }
                'removeowner' {
                    if ($owners.Count -le 1) { Write-TbWarn 'A group needs at least one owner - add another owner first.'; Wait-TbKey; return }
                    $o = Show-TbMenu -Title 'Remove which owner?' -Items $owners -LabelScript { param($x) '{0,-32} {1}' -f $x.DisplayName, $x.PrimarySmtpAddress }
                    if (-not $o) { return }
                    Remove-UnifiedGroupLinks -Identity $gid -LinkType Owners -Links "$($o.PrimarySmtpAddress)" -Confirm:$false -ErrorAction Stop
                    Write-TbLog -Action 'Remove M365 group owner' -Target $addr -Detail "$($o.PrimarySmtpAddress)"
                    Write-TbOk 'Owner removed (still a member).'; Wait-TbKey
                }
                'external' {
                    $now = "$($g.RequireSenderAuthenticationEnabled)" -eq 'True'
                    Set-UnifiedGroup -Identity $gid -RequireSenderAuthenticationEnabled (-not $now) -ErrorAction Stop
                    Write-TbLog -Action 'M365 group external senders' -Target $addr -Detail "requireAuth=$(-not $now)"
                    Write-TbOk "Only internal senders: $(-not $now)"; Wait-TbKey
                }
                'hide' {
                    $now = "$($g.HiddenFromAddressListsEnabled)" -eq 'True'
                    Set-UnifiedGroup -Identity $gid -HiddenFromAddressListsEnabled (-not $now) -ErrorAction Stop
                    Write-TbLog -Action 'M365 group hidden' -Target $addr -Detail "$(-not $now)"
                    Write-TbOk "Hidden from GAL: $(-not $now)"; Wait-TbKey
                }
                'privacy' {
                    $v = Read-TbChoice -Title 'Privacy' -Choices @('Private', 'Public')
                    Set-UnifiedGroup -Identity $gid -AccessType $v -ErrorAction Stop
                    Write-TbLog -Action 'M365 group privacy' -Target $addr -Detail $v
                    Write-TbOk "Now $v."; Wait-TbKey
                }
            }
        }
    }
}

# ================================================================ org / health

function Get-TbTransportServerNames {
    $names = @()
    try { $names = @(Get-TransportService -ErrorAction Stop | ForEach-Object { "$($_.Name)" }) } catch { }
    if ($names.Count -eq 0) { $names = @(Get-ExchangeServer | Where-Object { "$($_.ServerRole)" -match 'Mailbox|Hub' } | ForEach-Object { "$($_.Name)" }) }
    return $names
}

function Find-TbMessage {
    Assert-TbExchange
    $online = Test-TbExOnline
    $sender = Read-TbInput -Prompt "Sender address ('-' = any)"
    $recip = Read-TbInput -Prompt "Recipient address ('-' = any)"
    $subject = Read-TbInput -Prompt "Subject contains ('-' = any)"
    $max = 720
    if ($online) { $max = 240; Write-TbInfo 'Exchange Online message trace covers up to 10 days per search.' }
    $hours = [int](Read-TbInput -Prompt 'Hours back' -Default "$($script:Tb.Config.Exchange.TrackingHours)" -Validate { param($v) $v -match '^\d+$' -and [int]$v -ge 1 -and [int]$v -le $max } -ValidateMessage "1 - $max hours.")
    $start = (Get-Date).AddHours(-$hours)
    $end = Get-Date
    $rows = New-Object System.Collections.ArrayList

    if ($online) {
        $p = @{ StartDate = $start; EndDate = $end; ErrorAction = 'Stop' }
        if ($sender) { $p.SenderAddress = $sender }
        if ($recip) { $p.RecipientAddress = $recip }
        $v2 = [bool](Get-Command Get-MessageTraceV2 -ErrorAction SilentlyContinue)
        if ($v2) {
            $p.ResultSize = 5000
            if ($subject) { $p.Subject = $subject; $p.SubjectFilterType = 'Contains' }
            $res = @(Get-MessageTraceV2 @p)
        }
        else {
            $p.PageSize = 5000
            $res = @(Get-MessageTrace @p)
            if ($subject) { $res = @($res | Where-Object { "$($_.Subject)" -like "*$subject*" }) }
        }
        foreach ($e in $res) {
            [void]$rows.Add([pscustomobject]@{ Time = $e.Received; Status = "$($e.Status)"; Sender = "$($e.SenderAddress)"; Recipient = "$($e.RecipientAddress)"; Subject = "$($e.Subject)"; FromIP = "$($e.FromIP)"; Size = $e.Size; MessageTraceId = "$($e.MessageTraceId)" })
        }
        Show-TbResult -Title "Message trace ($($rows.Count))" -InputObject ($rows.ToArray() | Sort-Object Time) -ExportName 'message-trace'
        return
    }

    $p = @{ Start = $start; End = $end; ResultSize = 2000; ErrorAction = 'Stop' }
    if ($sender) { $p.Sender = $sender }
    if ($recip) { $p.Recipients = $recip }
    if ($subject) { $p.MessageSubject = $subject }
    foreach ($s in Get-TbTransportServerNames) {
        Write-TbInfo "Searching $s..."
        try {
            foreach ($e in @(Get-MessageTrackingLog -Server $s @p)) {
                [void]$rows.Add([pscustomobject]@{
                        Time = $e.Timestamp; Event = "$($e.EventId)"; Source = "$($e.Source)"; Sender = "$($e.Sender)"
                        Recipients = (@($e.Recipients) -join '; '); Subject = "$($e.MessageSubject)"; Server = $s
                        Status = (@($e.RecipientStatus) -join '; '); MessageId = "$($e.MessageId)"
                    })
            }
        }
        catch { Write-TbWarn "$s : $($_.Exception.Message)" }
    }
    Show-TbResult -Title "Message tracking ($($rows.Count) events)" -InputObject ($rows.ToArray() | Sort-Object Time) -Property Time, Event, Source, Sender, Recipients, Subject, Server, Status -ExportName 'message-tracking'
}

function Show-TbQuarantine {
    Assert-TbExMode Online
    $recip = Read-TbInput -Prompt "Recipient address ('-' = any)"
    $sender = Read-TbInput -Prompt "Sender address ('-' = any)"
    $days = [int](Read-TbInput -Prompt 'Days back' -Default '7' -Validate { param($v) $v -match '^\d+$' -and [int]$v -le 30 })
    $p = @{ StartReceivedDate = (Get-Date).AddDays(-$days); EndReceivedDate = (Get-Date); PageSize = 1000; ErrorAction = 'Stop' }
    if ($recip) { $p.RecipientAddress = $recip }
    if ($sender) { $p.SenderAddress = $sender }
    $msgs = @(Get-QuarantineMessage @p | Sort-Object ReceivedTime -Descending)
    if ($msgs.Count -eq 0) { Write-TbInfo 'Nothing in quarantine for that search.'; Wait-TbKey; return }
    $pick = @(Show-TbMenu -Title "Quarantine ($($msgs.Count)) - Space to check messages to release" -Items $msgs -MultiSelect -LabelScript {
            param($x) '{0,-17} {1,-12} {2,-28} {3}' -f (Format-TbDate $x.ReceivedTime), "$($x.QuarantineTypes)", (Limit-TbText "$($x.SenderAddress)" 28), "$($x.Subject)"
        } | Where-Object { $_ })
    if ($pick.Count -eq 0) { return }
    Write-TbTitle 'Release from quarantine'
    $pick | ForEach-Object { Write-Host "   $($_.SenderAddress)  |  $($_.Subject)" }
    Write-TbWarn 'Only release mail you are sure is safe (phishing / malware verdicts can be real).'
    if (-not (Read-TbConfirm "Release $($pick.Count) message(s) to all original recipients?")) { return }
    foreach ($q in $pick) {
        try {
            Release-QuarantineMessage -Identity "$($q.Identity)" -ReleaseToAll -ErrorAction Stop
            Write-TbLog -Action 'Release quarantine' -Target "$($q.SenderAddress)" -Detail "$($q.Subject)"
            Write-TbOk "$($q.Subject)"
        }
        catch { Write-TbErr "$($q.Subject): $($_.Exception.Message)" }
    }
    Wait-TbKey
}

function Show-TbExQueues {
    Assert-TbExMode OnPrem
    $rows = foreach ($s in Get-TbTransportServerNames) {
        try {
            Get-Queue -Server $s -ErrorAction Stop | ForEach-Object {
                [pscustomobject]@{ Server = $s; Queue = "$($_.Identity)"; Type = "$($_.DeliveryType)"; Status = "$($_.Status)"; Messages = [int]$_.MessageCount; NextHop = "$($_.NextHopDomain)"; LastError = "$($_.LastError)" }
            }
        }
        catch { [pscustomobject]@{ Server = $s; Queue = 'ERROR'; Status = $_.Exception.Message; Messages = 0 } }
    }
    Show-TbResult -Title 'Transport queues' -InputObject ($rows | Sort-Object Messages -Descending) -ExportName 'queues'
}

function Show-TbExDatabases {
    Assert-TbExMode OnPrem
    $rows = Get-MailboxDatabase -Status -ErrorAction Stop | Sort-Object Name | ForEach-Object {
        [pscustomobject]@{
            Database = "$($_.Name)"; Server = "$($_.Server)"; Mounted = $_.Mounted
            Size = Format-TbBytes (ConvertFrom-TbExSize $_.DatabaseSize)
            Whitespace = Format-TbBytes (ConvertFrom-TbExSize $_.AvailableNewMailboxSpace)
            LastFullBackup = Format-TbDate $_.LastFullBackup; LastIncremental = Format-TbDate $_.LastIncrementalBackup
            CircularLogging = $_.CircularLoggingEnabled
        }
    }
    Show-TbResult -Title 'Mailbox databases' -InputObject $rows -ExportName 'databases'
}

function Show-TbExDagStatus {
    Assert-TbExMode OnPrem
    $rows = @()
    foreach ($s in @(Get-ExchangeServer | Where-Object { "$($_.ServerRole)" -match 'Mailbox' })) {
        try {
            $rows += @(Get-MailboxDatabaseCopyStatus -Server "$($s.Name)" -ErrorAction Stop | ForEach-Object {
                    [pscustomobject]@{ Copy = "$($_.Name)"; Status = "$($_.Status)"; CopyQueue = $_.CopyQueueLength; ReplayQueue = $_.ReplayQueueLength; ContentIndex = "$($_.ContentIndexState)"; LastInspected = Format-TbDate $_.LastInspectedLogTime }
                })
        }
        catch { $rows += [pscustomobject]@{ Copy = "$($s.Name)"; Status = "ERROR: $($_.Exception.Message)" } }
    }
    Show-TbResult -Title 'Database copy status (DAG)' -InputObject $rows -ExportName 'dag-status'
}

function Show-TbExServerHealth {
    Assert-TbExMode OnPrem
    $rows = New-Object System.Collections.ArrayList
    foreach ($s in @(Get-ExchangeServer -ErrorAction Stop | Sort-Object Name)) {
        $name = "$($s.Name)"
        $inactive = '-'
        try {
            $inactive = (@(Get-ServerComponentState -Identity $name -ErrorAction Stop | Where-Object { "$($_.State)" -ne 'Active' -and "$($_.Component)" -notmatch 'ForwardSyncDaemon|ProvisioningRps' } | ForEach-Object { "$($_.Component)" }) -join ', ')
            if (-not $inactive) { $inactive = 'none (not in maintenance)' }
        }
        catch { }
        $stopped = '-'
        try {
            $stopped = (@(Test-ServiceHealth -Server $name -ErrorAction Stop | ForEach-Object { @($_.ServicesNotRunning) } | Where-Object { $_ } | ForEach-Object { "$_" } | Sort-Object -Unique) -join ', ')
            if (-not $stopped) { $stopped = 'all running' }
        }
        catch { }
        [void]$rows.Add([pscustomobject]@{ Server = $name; Version = "$($s.AdminDisplayVersion)"; Roles = "$($s.ServerRole)"; Edition = "$($s.Edition)"; InactiveComponents = $inactive; RequiredServicesStopped = $stopped })
    }
    Show-TbResult -Title 'Exchange servers' -InputObject $rows.ToArray() -List -ExportName 'exchange-servers'
}

function Show-TbExCertificates {
    Assert-TbExMode OnPrem
    $rows = foreach ($s in @(Get-ExchangeServer -ErrorAction Stop | Sort-Object Name)) {
        try {
            Get-ExchangeCertificate -Server "$($s.Name)" -ErrorAction Stop | ForEach-Object {
                $days = [int](([datetime]$_.NotAfter) - (Get-Date)).TotalDays
                [pscustomobject]@{ Server = "$($s.Name)"; Subject = "$($_.Subject)"; Services = "$($_.Services)"; Expires = Format-TbDate $_.NotAfter; DaysLeft = $days; Thumbprint = "$($_.Thumbprint)" }
            }
        }
        catch { [pscustomobject]@{ Server = "$($s.Name)"; Subject = "ERROR: $($_.Exception.Message)"; DaysLeft = 99999 } }
    }
    Show-TbResult -Title 'Exchange certificates (watch DaysLeft)' -InputObject ($rows | Sort-Object DaysLeft) -ExportName 'exchange-certs'
}

function Show-TbLargestMailboxes {
    Assert-TbExchange
    $top = [int](Read-TbInput -Prompt 'How many' -Default '50' -Validate { param($v) $v -match '^\d+$' })
    $rows = New-Object System.Collections.ArrayList
    if (Test-TbExOnline) {
        Write-TbInfo 'Reading every mailbox (can take a while in large tenants)...'
        $all = @(Get-Mailbox -ResultSize Unlimited -ErrorAction Stop)
        $i = 0
        foreach ($m in $all) {
            $i++
            if ($i % 25 -eq 0) { Write-Progress -Activity 'Mailbox sizes' -Status "$i of $($all.Count)" -PercentComplete (100 * $i / $all.Count) }
            try {
                $st = Get-MailboxStatistics -Identity (Get-TbExId $m) -ErrorAction Stop
                $b = ConvertFrom-TbExSize $st.TotalItemSize
                [void]$rows.Add([pscustomobject]@{ Mailbox = "$($m.DisplayName)"; Type = "$($m.RecipientTypeDetails)"; Size = (Format-TbBytes $b); Items = $st.ItemCount; LastLogon = (Format-TbDate $st.LastLogonTime); Bytes = $b })
            }
            catch { }
        }
        Write-Progress -Activity 'Mailbox sizes' -Completed
    }
    else {
        foreach ($db in @(Get-MailboxDatabase -ErrorAction Stop)) {
            Write-TbInfo "Reading $($db.Name)..."
            foreach ($st in @(Get-MailboxStatistics -Database "$($db.Name)" -ErrorAction SilentlyContinue)) {
                if ("$($st.DisconnectReason)") { continue }
                $b = ConvertFrom-TbExSize $st.TotalItemSize
                [void]$rows.Add([pscustomobject]@{ Mailbox = "$($st.DisplayName)"; Type = "$($db.Name)"; Size = (Format-TbBytes $b); Items = $st.ItemCount; LastLogon = (Format-TbDate $st.LastLogonTime); Bytes = $b })
            }
        }
    }
    $out = $rows.ToArray() | Sort-Object Bytes -Descending | Select-Object -First $top Mailbox, Type, Size, Items, LastLogon
    Show-TbResult -Title "Largest $top mailboxes" -InputObject $out -ExportName 'largest-mailboxes'
}

function Show-TbMoveRequests {
    Assert-TbExchange
    $rows = @(Get-MoveRequest -ResultSize Unlimited -ErrorAction Stop | ForEach-Object {
            $st = Get-MoveRequestStatistics -Identity "$($_.Identity)" -ErrorAction SilentlyContinue
            [pscustomobject]@{ Mailbox = "$($_.DisplayName)"; Status = "$($_.Status)"; Percent = $st.PercentComplete; Target = "$($_.TargetDatabase)"; Batch = "$($_.BatchName)"; Size = "$($st.TotalMailboxSize)" -replace ' \(.*\)', ''; Identity = "$($_.Identity)" }
        })
    Show-TbResult -Title 'Move requests' -InputObject ($rows | Select-Object Mailbox, Status, Percent, Target, Batch, Size) -ExportName 'move-requests'
    $done = @($rows | Where-Object { $_.Status -eq 'Completed' })
    if ($done.Count -eq 0) { return }
    Write-TbTitle 'Move requests'
    if (Read-TbConfirm "Clear $($done.Count) completed move request(s)?" -DefaultYes) {
        foreach ($r in $done) { Remove-MoveRequest -Identity $r.Identity -Confirm:$false -ErrorAction SilentlyContinue }
        Write-TbOk 'Cleared.'; Wait-TbKey
    }
}

# ================================================================ registration

$c = 'Exchange'
Register-TbAction -Category $c -Order 10 -Requires Exchange -Name 'Find mailbox' -Description 'Access, calendar, addresses, forwarding, OOF, devices...' -Action { Show-TbMailboxWorkspace }
Register-TbAction -Category $c -Order 15 -Requires Exchange -Name 'Find distribution group' -Description 'Members, owners, senders, external mail' -Action { Show-TbDistributionGroupWorkspace }
Register-TbAction -Category $c -Order 17 -Requires Exchange -Name 'Find Microsoft 365 group' -Description 'Members / owners / privacy (Exchange Online)' -Action { Show-TbUnifiedGroupWorkspace }
Register-TbAction -Category $c -Order 20 -Requires Exchange -Name 'New shared mailbox' -Description 'Create + grant Full Access / Send As' -Action { New-TbResourceMailbox -Kind Shared }
Register-TbAction -Category $c -Order 22 -Requires Exchange -Name 'New room mailbox' -Description 'Meeting room with capacity' -Action { New-TbResourceMailbox -Kind Room }
Register-TbAction -Category $c -Order 24 -Requires Exchange -Name 'New equipment mailbox' -Description 'Bookable equipment' -Action { New-TbResourceMailbox -Kind Equipment }
Register-TbAction -Category $c -Order 26 -Requires Exchange -Name 'New distribution group' -Description 'DL, mail-enabled security group or room list' -Action { New-TbDistributionGroup }
Register-TbAction -Category $c -Order 28 -Requires Exchange -Name 'Create mailbox for AD user' -Description 'Enable-Mailbox (on-premises)' -Action { Enable-TbMailboxForUser }
Register-TbAction -Category $c -Order 40 -Requires Exchange -Name 'Grant calendar access on many calendars' -Description 'One person, several calendars / rooms' -Action { Grant-TbCalendarAccessToMany }
Register-TbAction -Category $c -Order 50 -Requires Exchange -Name 'Mailboxes a user can access' -Description 'Full Access / Send As / Send on Behalf (slow)' -Action { Show-TbMailboxesUserCanAccess }
Register-TbAction -Category $c -Order 52 -Requires Exchange -Name 'Groups a recipient is in' -Description 'Distribution group memberships' -Action { Show-TbRecipientGroupMembership }
Register-TbAction -Category $c -Order 60 -Requires Exchange -Name 'Shared mailbox report' -Description 'Every shared mailbox, Full Access + Send As' -Action { Show-TbSharedMailboxReport }
Register-TbAction -Category $c -Order 62 -Requires Exchange -Name 'Calendar permission report' -Description 'Rooms / shared / one mailbox' -Action { Show-TbCalendarPermissionReport }
Register-TbAction -Category $c -Order 64 -Requires Exchange -Name 'Forwarding report' -Description 'Mailboxes forwarding mail elsewhere' -Action { Show-TbForwardingReport }
Register-TbAction -Category $c -Order 66 -Requires Exchange -Name 'Largest mailboxes' -Description 'Top N by size' -Action { Show-TbLargestMailboxes }

$c = 'Exchange Org'
Register-TbAction -Category $c -Order 5 -Name 'Connect / switch Exchange' -Description 'On-premises server or Exchange Online' -Action { Connect-TbExchange -Pick }
Register-TbAction -Category $c -Order 10 -Requires Exchange -Name 'Message trace / tracking' -Description 'Sender / recipient / subject (both)' -Action { Find-TbMessage }
Register-TbAction -Category $c -Order 15 -Requires Exchange -Name 'Quarantine: find and release' -Description 'Exchange Online' -Action { Show-TbQuarantine }
Register-TbAction -Category $c -Order 20 -Requires Exchange -Name 'Queues' -Description 'Transport queues (on-prem)' -Action { Show-TbExQueues }
Register-TbAction -Category $c -Order 30 -Requires Exchange -Name 'Databases' -Description 'Mounted, size, whitespace, backup (on-prem)' -Action { Show-TbExDatabases }
Register-TbAction -Category $c -Order 40 -Requires Exchange -Name 'DAG copy status' -Description 'Copy / replay queues (on-prem)' -Action { Show-TbExDagStatus }
Register-TbAction -Category $c -Order 50 -Requires Exchange -Name 'Server health' -Description 'Versions, maintenance mode, services (on-prem)' -Action { Show-TbExServerHealth }
Register-TbAction -Category $c -Order 60 -Requires Exchange -Name 'Certificates' -Description 'Expiry per server (on-prem)' -Action { Show-TbExCertificates }
Register-TbAction -Category $c -Order 70 -Requires Exchange -Name 'Move requests' -Description 'Progress; clear completed' -Action { Show-TbMoveRequests }
Register-TbAction -Category $c -Order 90 -Name 'Disconnect Exchange' -Description 'Close the session and remove its temp module' -Action { Disconnect-TbExchange; Write-TbOk 'Disconnected.'; Wait-TbKey }
