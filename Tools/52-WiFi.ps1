# Wi-Fi on the target computer (local or remote): add a network profile, see nearby networks,
# connect to / remove saved networks. Uses netsh wlan, which needs the WLAN AutoConfig service and a
# wireless adapter. Profiles are added for ALL users on the machine. netsh output is parsed for
# English Windows; on other languages the raw output is still shown.

# ---------------------------------------------------------------- remote scriptblocks (self-contained)

$script:TbSbWifiStatus = {
    $out = (& netsh.exe wlan show interfaces 2>&1 | Out-String)
    $svc = Get-Service -Name WlanSvc -ErrorAction SilentlyContinue
    [pscustomobject]@{ Computer = $env:COMPUTERNAME; Service = "$($svc.Status)"; Raw = $out }
}

$script:TbSbWifiProfiles = {
    $out = @(& netsh.exe wlan show profiles 2>&1)
    foreach ($l in $out) {
        if ("$l" -match '^\s*(All User Profile|User Profile)\s*:\s*(.+?)\s*$') {
            [pscustomobject]@{ Name = $Matches[2]; Scope = $Matches[1] }
        }
    }
}

$script:TbSbWifiNearby = {
    $out = @(& netsh.exe wlan show networks mode=bssid 2>&1)
    $cur = $null
    foreach ($l in $out) {
        $s = "$l"
        if ($s -match '^SSID \d+\s*:\s*(.*)$') {
            if ($cur) { $cur }
            $cur = [pscustomobject]@{ SSID = $Matches[1].Trim(); Authentication = ''; Encryption = ''; Signal = 0; Band = ''; BSSIDs = 0 }
        }
        elseif ($cur -and $s -match '^\s*Authentication\s*:\s*(.+)$') { $cur.Authentication = $Matches[1].Trim() }
        elseif ($cur -and $s -match '^\s*Encryption\s*:\s*(.+)$') { $cur.Encryption = $Matches[1].Trim() }
        elseif ($cur -and $s -match '^\s*BSSID \d+') { $cur.BSSIDs++ }
        elseif ($cur -and $s -match '^\s*Signal\s*:\s*(\d+)%') { if ([int]$Matches[1] -gt $cur.Signal) { $cur.Signal = [int]$Matches[1] } }
        elseif ($cur -and $s -match '^\s*Band\s*:\s*(.+)$') { if ($cur.Band -notlike "*$($Matches[1].Trim())*") { $cur.Band = (($cur.Band, $Matches[1].Trim()) | Where-Object { $_ }) -join ', ' } }
    }
    if ($cur) { $cur }
}

# Writes the profile XML to a temp file on the target, imports it for all users, deletes the file.
$script:TbSbWifiAdd = {
    param([string]$Xml, [string]$Name, [bool]$ConnectNow)
    # Windows\Temp: admin-writable and never contains spaces (netsh splits a quoted path badly)
    $f = Join-Path "$env:SystemRoot\Temp" ('tbwifi-' + [guid]::NewGuid().ToString('N') + '.xml')
    try {
        [IO.File]::WriteAllText($f, $Xml, (New-Object Text.UTF8Encoding($false)))
        $out = (& netsh.exe wlan add profile filename="$f" user=all 2>&1 | Out-String).Trim()
        $ok = ($LASTEXITCODE -eq 0)
    }
    finally { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    $conn = ''
    if ($ok -and $ConnectNow) { $conn = (& netsh.exe wlan connect name="$Name" 2>&1 | Out-String).Trim() }
    [pscustomobject]@{ Computer = $env:COMPUTERNAME; Added = $ok; Output = $out; Connect = $conn }
}

$script:TbSbWifiAction = {
    param([string]$Action, [string]$Name)
    if ($Action -eq 'connect') { $o = & netsh.exe wlan connect name="$Name" 2>&1 }
    elseif ($Action -eq 'remove') { $o = & netsh.exe wlan delete profile name="$Name" 2>&1 }
    elseif ($Action -eq 'auto') { $o = & netsh.exe wlan set profileparameter name="$Name" connectionmode=auto 2>&1 }
    elseif ($Action -eq 'manual') { $o = & netsh.exe wlan set profileparameter name="$Name" connectionmode=manual 2>&1 }
    else { $o = & netsh.exe wlan show profile name="$Name" 2>&1 }
    [pscustomobject]@{ Ok = ($LASTEXITCODE -eq 0); Output = ($o | Out-String).Trim() }
}

# ---------------------------------------------------------------- profile XML

function ConvertTo-TbXmlText([string]$s) { return [Security.SecurityElement]::Escape($s) }

function New-TbWifiProfileXml {
    param(
        [string]$Ssid,
        [ValidateSet('WPA2-Personal', 'WPA3-Personal', 'WPA2/WPA3-Personal', 'Open', 'WPA2-Enterprise')][string]$Security,
        [string]$Key,
        [bool]$Hidden,
        [bool]$Auto,
        [string]$RadiusServers
    )
    $hex = -join ([Text.Encoding]::UTF8.GetBytes($Ssid) | ForEach-Object { $_.ToString('X2') })
    $name = ConvertTo-TbXmlText $Ssid
    $mode = 'manual'
    if ($Auto) { $mode = 'auto' }
    $nonBroadcast = 'false'
    if ($Hidden) { $nonBroadcast = 'true' }

    switch ($Security) {
        'Open' {
            $sec = '<authEncryption><authentication>open</authentication><encryption>none</encryption><useOneX>false</useOneX></authEncryption>'
        }
        'WPA2-Enterprise' {
            $validate = 'false'; $servers = ''; $accept = 'false'
            if ($RadiusServers) { $validate = 'true'; $servers = ConvertTo-TbXmlText $RadiusServers; $accept = 'true' }
            $sec = @"
<authEncryption><authentication>WPA2</authentication><encryption>AES</encryption><useOneX>true</useOneX></authEncryption>
<PMKCacheMode>enabled</PMKCacheMode><PMKCacheTTL>720</PMKCacheTTL><PMKCacheSize>128</PMKCacheSize><preAuthMode>disabled</preAuthMode>
<OneX xmlns="http://www.microsoft.com/networking/OneX/v1">
<authMode>machineOrUser</authMode>
<EAPConfig><EapHostConfig xmlns="http://www.microsoft.com/provisioning/EapHostConfig">
<EapMethod><Type xmlns="http://www.microsoft.com/provisioning/EapCommon">25</Type><VendorId xmlns="http://www.microsoft.com/provisioning/EapCommon">0</VendorId><VendorType xmlns="http://www.microsoft.com/provisioning/EapCommon">0</VendorType><AuthorId xmlns="http://www.microsoft.com/provisioning/EapCommon">0</AuthorId></EapMethod>
<Config xmlns="http://www.microsoft.com/provisioning/EapHostConfig"><Eap xmlns="http://www.microsoft.com/provisioning/BaseEapConnectionPropertiesV1"><Type>25</Type>
<EapType xmlns="http://www.microsoft.com/provisioning/MsPeapConnectionPropertiesV1">
<ServerValidation><DisableUserPromptForServerValidation>false</DisableUserPromptForServerValidation><ServerNames>$servers</ServerNames></ServerValidation>
<FastReconnect>true</FastReconnect><InnerEapOptional>false</InnerEapOptional>
<Eap xmlns="http://www.microsoft.com/provisioning/BaseEapConnectionPropertiesV1"><Type>26</Type><EapType xmlns="http://www.microsoft.com/provisioning/MsChapV2ConnectionPropertiesV1"><UseWinLogonCredentials>true</UseWinLogonCredentials></EapType></Eap>
<EnableQuarantineChecks>false</EnableQuarantineChecks><RequireCryptoBinding>false</RequireCryptoBinding>
<PeapExtensions><PerformServerValidation xmlns="http://www.microsoft.com/provisioning/MsPeapConnectionPropertiesV2">$validate</PerformServerValidation><AcceptServerName xmlns="http://www.microsoft.com/provisioning/MsPeapConnectionPropertiesV2">$accept</AcceptServerName></PeapExtensions>
</EapType></Eap></Config></EapHostConfig></EAPConfig>
</OneX>
"@
        }
        default {
            $auth = 'WPA2PSK'
            $transition = ''
            if ($Security -eq 'WPA3-Personal') { $auth = 'WPA3SAE' }
            if ($Security -eq 'WPA2/WPA3-Personal') {
                $auth = 'WPA3SAE'
                $transition = '<transitionMode xmlns="http://www.microsoft.com/networking/WLAN/profile/v4">true</transitionMode>'
            }
            $k = ConvertTo-TbXmlText $Key
            $sec = "<authEncryption><authentication>$auth</authentication><encryption>AES</encryption><useOneX>false</useOneX>$transition</authEncryption>" +
            "<sharedKey><keyType>passPhrase</keyType><protected>false</protected><keyMaterial>$k</keyMaterial></sharedKey>"
        }
    }
    return @"
<?xml version="1.0"?>
<WLANProfile xmlns="http://www.microsoft.com/networking/WLAN/profile/v1">
<name>$name</name>
<SSIDConfig><SSID><hex>$hex</hex><name>$name</name></SSID><nonBroadcast>$nonBroadcast</nonBroadcast></SSIDConfig>
<connectionType>ESS</connectionType>
<connectionMode>$mode</connectionMode>
<MSM><security>
$sec
</security></MSM>
</WLANProfile>
"@
}

# ---------------------------------------------------------------- actions

function Add-TbWifiNetwork {
    param([string]$Ssid, [string]$NetAuth)
    if (-not $Ssid) { $Ssid = Read-TbInput -Prompt 'Network name (SSID, exact case)' -Mandatory -Validate { param($v) [Text.Encoding]::UTF8.GetByteCount($v) -le 32 } -ValidateMessage 'An SSID is at most 32 bytes.' }
    $choices = @('WPA2-Personal', 'WPA2/WPA3-Personal', 'WPA3-Personal', 'WPA2-Enterprise', 'Open')
    $suggest = ''
    if ($NetAuth -match 'WPA3' -and $NetAuth -match 'WPA2') { $suggest = 'WPA2/WPA3-Personal' }
    elseif ($NetAuth -match 'WPA3') { $suggest = 'WPA3-Personal' }
    elseif ($NetAuth -match 'Enterprise') { $suggest = 'WPA2-Enterprise' }
    elseif ($NetAuth -match 'WPA2') { $suggest = 'WPA2-Personal' }
    elseif ($NetAuth -match 'Open') { $suggest = 'Open' }
    $hdr = @()
    if ($NetAuth) { $hdr = @("The network reports: $NetAuth", '') }
    if ($suggest) { $choices = @($suggest) + @($choices | Where-Object { $_ -ne $suggest }) }
    $security = Read-TbChoice -Title "Security for '$Ssid'" -Choices $choices -Header $hdr
    Write-TbTitle "Add Wi-Fi network: $Ssid"
    $key = ''
    $radius = ''
    if ($security -like '*Personal') {
        while ($true) {
            $sec = Read-TbInput -Prompt 'Wi-Fi password' -AsSecure -Mandatory
            $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
            try { $key = [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
            if ($key.Length -ge 8 -and $key.Length -le 63) { break }
            Write-TbWarn 'A WPA password is 8 to 63 characters.'
        }
    }
    elseif ($security -eq 'WPA2-Enterprise') {
        Write-TbInfo 'PEAP-MSCHAPv2 with the Windows sign-in (computer when nobody is logged on, then the user).'
        $radius = Read-TbInput -Prompt "RADIUS / NPS server name(s) to validate, ';' separated ('-' = do not validate)"
        if (-not $radius) { Write-TbWarn 'Without server validation the PC trusts any server claiming this SSID. Fine for testing; set server names for production.' }
    }
    elseif ($security -eq 'Open') { Write-TbWarn 'Open network - traffic is not encrypted.' }
    $hidden = Read-TbConfirm 'Hidden network (SSID not broadcast)?'
    $auto = Read-TbConfirm 'Connect automatically when in range?' -DefaultYes
    $now = Read-TbConfirm 'Try to connect now?' -DefaultYes
    $computers = @(Read-TbComputerList)
    if ($computers.Count -eq 0) { return }

    $xml = New-TbWifiProfileXml -Ssid $Ssid -Security $security -Key $key -Hidden $hidden -Auto $auto -RadiusServers $radius
    $key = $null
    Write-TbTitle "Add Wi-Fi network: $Ssid"
    Write-Host "   SSID:       $Ssid"
    Write-Host "   Security:   $security"
    Write-Host "   Hidden:     $hidden   Auto-connect: $auto   Connect now: $now"
    Write-Host "   Computers:  $($computers -join ', ')"
    Write-TbInfo 'The profile is added for all users. Adding a network that already exists replaces it.'
    if (-not (Read-TbConfirm "Add '$Ssid' to $($computers.Count) computer(s)?" -DefaultYes)) { return }

    $rows = foreach ($pc in $computers) {
        Write-TbInfo "$pc ..."
        try {
            $r = Invoke-TbOn -Computer $pc -ScriptBlock $script:TbSbWifiAdd -ArgumentList @($xml, $Ssid, [bool]$now)
            $res = 'Added'
            if (-not $r.Added) { $res = "FAILED: $(($r.Output -split "`n")[0])" }
            Write-TbLog -Action 'Add Wi-Fi profile' -Target $pc -Detail "$Ssid ($security) $res"
            [pscustomobject]@{ Computer = $pc; Result = $res; Connect = (($r.Connect -split "`n")[0]) }
        }
        catch { [pscustomobject]@{ Computer = $pc; Result = "FAILED: $($_.Exception.Message)"; Connect = '' } }
    }
    $xml = $null
    Show-TbResult -Title "Add Wi-Fi network '$Ssid'" -InputObject $rows -ExportName 'wifi-add'
}

function Show-TbWifiWorkspace {
    while ($true) {
        $name = Get-TbTargetName
        Write-TbTitle "Wi-Fi on $name"
        Write-TbInfo 'Reading Wi-Fi status...'
        $st = Invoke-TbTarget -ScriptBlock $script:TbSbWifiStatus
        $hdr = @("Computer: $name   WLAN AutoConfig service: $($st.Service)")
        foreach ($l in @("$($st.Raw)" -split "\r?\n")) {
            if ($l -match '^\s*(Name|State|SSID|Signal|Radio type|Authentication|Band|Channel|Receive rate|There is no wireless interface)') { $hdr += "  $($l.Trim())" }
        }
        if ("$($st.Service)" -ne 'Running') { $hdr += '  *** WLAN AutoConfig is not running - no wireless adapter, or Wi-Fi is not available on this machine ***' }
        $hdr += ''
        $c = Show-TbMenu -Title "Wi-Fi: $name" -Header $hdr -Items @(
            New-TbItem 'Add a Wi-Fi network (this PC or several)' 'add'
            New-TbItem 'Nearby networks (pick one to add)' 'nearby'
            New-TbItem 'Saved networks (connect / remove / auto-connect)' 'saved'
            New-TbItem 'Refresh' 'refresh'
        )
        if (-not $c) { return }
        Write-TbTitle "Wi-Fi: $name > $($c.Label)"
        $act = $c.Value
        Invoke-TbSafely -Name $c.Label -ScriptBlock {
            switch ($act) {
                'add' { Add-TbWifiNetwork }
                'nearby' {
                    Write-TbInfo 'Networks Windows has seen in its last scan (it rescans every minute or so)...'
                    $nets = @(Invoke-TbTarget -ScriptBlock $script:TbSbWifiNearby | Where-Object { $_.SSID } | Sort-Object Signal -Descending)
                    if ($nets.Count -eq 0) { Write-TbWarn 'No networks seen (or the output was not in English).'; Wait-TbKey; return }
                    $n = Show-TbMenu -Title "Nearby networks ($($nets.Count)) - Enter to add one" -Items $nets -LabelScript {
                        param($x) '{0,-32} {1,4}%  {2,-22} {3,-6} {4}' -f (Limit-TbText $x.SSID 32), $x.Signal, $x.Authentication, $x.Encryption, $x.Band
                    }
                    if ($n) { Write-TbTitle 'Add Wi-Fi network'; Add-TbWifiNetwork -Ssid $n.SSID -NetAuth $n.Authentication }
                }
                'saved' {
                    $profiles = @(Invoke-TbTarget -ScriptBlock $script:TbSbWifiProfiles)
                    if ($profiles.Count -eq 0) { Write-TbInfo 'No saved Wi-Fi networks.'; Wait-TbKey; return }
                    $p = Show-TbMenu -Title "Saved networks on $name" -Items $profiles -LabelScript { param($x) '{0,-36} {1}' -f $x.Name, $x.Scope }
                    if (-not $p) { return }
                    $what = Read-TbChoice -Title "Saved network: $($p.Name)" -Choices @('Connect now', 'Details (without the password)', 'Auto-connect ON', 'Auto-connect OFF', 'Remove')
                    Write-TbTitle "Saved network: $($p.Name)"
                    $map = @{ 'Connect now' = 'connect'; 'Details (without the password)' = 'show'; 'Auto-connect ON' = 'auto'; 'Auto-connect OFF' = 'manual'; 'Remove' = 'remove' }
                    if ($what -eq 'Remove' -and -not (Read-TbConfirm "Remove '$($p.Name)' from $name?")) { return }
                    $r = Invoke-TbTarget -ScriptBlock $script:TbSbWifiAction -ArgumentList @($map[$what], $p.Name)
                    if ($what -ne 'Details (without the password)') { Write-TbLog -Action "Wi-Fi $($map[$what])" -Target $name -Detail $p.Name }
                    Show-TbPager -Title "$what - $($p.Name)" -Lines (@("$($r.Output)" -split "\r?\n"))
                }
            }
        }
    }
}

$c = 'Network & Sessions'
Register-TbAction -Category $c -Order 35 -Name 'Wi-Fi' -Description 'Add a network, nearby networks, saved networks' -Action { Show-TbWifiWorkspace }
Register-TbAction -Category $c -Order 36 -Name 'Add Wi-Fi network' -Description 'Straight to adding a network (one or many PCs)' -Action { Add-TbWifiNetwork }
