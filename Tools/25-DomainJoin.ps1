# Offline domain join (djoin):
#   Provision - run on a domain machine: creates/reuses the computer account and produces the ODJ blob.
#   Apply     - run on the PC being joined (elevated): consumes the blob, then reboot to finish.
# The blob contains the new machine account's password. It is never written anywhere except a
# short-lived file in the session temp folder (deleted right after djoin reads/writes it), and the
# clipboard is cleared when you quit the toolbox.

function Get-TbCurrentDomainName {
    if ($script:Tb.ADDomain) { return $script:Tb.ADDomain }
    try { return [DirectoryServices.ActiveDirectory.Domain]::GetCurrentDomain().Name } catch { return '' }
}

function Test-TbComputerExists([string]$Name) {
    if ($script:Tb.ADAvailable) {
        $ad = Get-TbADParams
        return (Get-ADComputer @ad -LDAPFilter "(name=$(ConvertTo-TbLdapValue $Name))" -Properties CanonicalName, Enabled, LastLogonDate)
    }
    $r = ([adsisearcher]"(&(objectCategory=computer)(name=$(ConvertTo-TbLdapValue $Name)))").FindOne()
    if ($r) { return [pscustomobject]@{ Name = $Name; CanonicalName = "$($r.Properties['distinguishedname'])"; Enabled = '?'; LastLogonDate = '?' } }
    return $null
}

function New-TbSessionTempFile([string]$Name) {
    $dir = $script:Tb.SessionDir
    if (-not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }
    return (Join-Path $dir $Name)
}

function New-TbOdjBlob {
    $domain = Get-TbCurrentDomainName
    if (-not $domain) { throw 'This machine is not in a domain (or the domain is unreachable). Run Provision from a domain-joined PC.' }

    $m = Read-TbInput -Prompt 'New PC hostname' -Mandatory `
        -Validate { param($v) $v.Length -le 15 -and $v -match '^[A-Za-z0-9][A-Za-z0-9\-]*$' -and $v -notmatch '^\d+$' } `
        -ValidateMessage 'Max 15 characters, letters/digits/hyphens only, not all digits.'
    $m = $m.ToUpper()

    $djArgs = @('/provision', '/domain', $domain, '/machine', $m)
    $reuse = $false
    $existing = Test-TbComputerExists $m
    if ($existing) {
        Write-TbWarn "$m already exists in AD: $($existing.CanonicalName)   enabled: $($existing.Enabled)   last logon: $(Format-TbDate $existing.LastLogonDate)"
        if (-not (Read-TbConfirm "Reuse it? (its password is reset - if that PC is in use it will drop off the domain)")) { return }
        $djArgs += '/reuse'
        $reuse = $true
    }
    else {
        $ou = $script:Tb.Config.DomainJoin.DefaultOU
        if ($script:Tb.ADAvailable) {
            if (-not $ou -or -not (Read-TbConfirm "Create in $ou ?" -DefaultYes)) {
                if (Read-TbConfirm 'Pick an OU? (No = default Computers container)' -DefaultYes) {
                    $ou = Select-TbADOU -Title "OU for $m"
                    Write-TbTitle 'Provision offline domain join'
                }
                else { $ou = '' }
            }
        }
        if ($ou) { $djArgs += @('/machineou', $ou) }
    }
    if ($script:Tb.ADServer) { $djArgs += @('/dcname', $script:Tb.ADServer) }

    $f = New-TbSessionTempFile "$m.odj"
    Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
    $djArgs += @('/savefile', $f)

    Write-TbInfo "Running djoin for $m in $domain..."
    $out = (& djoin.exe @djArgs 2>&1 | Out-String).Trim()
    $code = $LASTEXITCODE
    $blob = ''
    if (Test-Path -LiteralPath $f) {
        $blob = (Get-Content -LiteralPath $f -Raw).Trim([char]0, ' ', "`r", "`n")
        Remove-Item -LiteralPath $f -Force
    }
    if ($code -ne 0 -or -not $blob) {
        Write-TbErr "Provisioning failed (exit $code). You need rights to create/reset computer accounts in that OU."
        if ($out) { $out -split "\r?\n" | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray } }
        Write-TbLog -Level Error -Action 'ODJ provision' -Target $m -Detail "exit $code"
        Wait-TbKey
        return
    }

    $where = '(default Computers container)'
    if ($reuse) { $where = '(existing account reused)' } elseif ($ou) { $where = $ou }
    Write-TbLog -Action 'ODJ provision' -Target $m -Detail "$domain $where"

    Set-TbClipboard $blob
    Write-Host ''
    Write-Host "  Domain: $domain  |  PC: $m  |  $where" -ForegroundColor Cyan
    Write-TbOk 'Blob copied to clipboard (cleared when you quit the toolbox).'
    Write-Host ''
    Write-Host $blob -ForegroundColor Yellow
    Write-Host ''
    Write-TbInfo "On $m : run the toolbox > Domain Join > Apply offline domain join blob, then reboot."
    $save = Read-TbInput -Prompt "Also save the blob to a file? Enter a full path ('-' / Enter = no)"
    if ($save) {
        [IO.File]::WriteAllText($save, $blob, [Text.Encoding]::Unicode)
        Write-TbWarn "Saved to $save - it contains the machine account password; delete it after use."
    }
    Wait-TbKey
}

function Install-TbOdjBlob {
    if (-not (Test-TbTargetIsLocal)) {
        Write-TbWarn "Target is set to $($script:Tb.Target), but applying a blob always runs on THIS machine ($env:COMPUTERNAME)."
        if (-not (Read-TbConfirm 'Continue on this machine?')) { return }
    }
    if (-not (Test-TbElevated)) { throw 'Applying a domain join needs an elevated PowerShell (Run as administrator).' }

    $cs = Get-CimInstance Win32_ComputerSystem
    if ($cs.PartOfDomain) {
        Write-TbWarn "$env:COMPUTERNAME is already joined to $($cs.Domain)."
        if (-not (Read-TbConfirm 'Apply the blob anyway?')) { return }
    }

    $src = Read-TbChoice -Title 'Where is the ODJ blob?' -Choices @('Clipboard', 'Paste it', 'File')
    Write-TbTitle 'Apply offline domain join'
    $blob = ''
    switch ($src) {
        'Clipboard' { $blob = (@(Get-Clipboard) -join '') }
        'Paste it' { $blob = Read-TbInput -Prompt 'Paste ODJ blob' -Mandatory }
        'File' {
            $p = Read-TbInput -Prompt 'Path to blob file' -Mandatory -Validate { param($v) Test-Path -LiteralPath $v } -ValidateMessage 'File not found.'
            $blob = Get-Content -LiteralPath $p -Raw
        }
    }
    $blob = ("$blob" -replace '\s', '').Trim([char]0)
    if ($blob.Length -lt 200 -or $blob -notmatch '^[A-Za-z0-9+/=]+$') {
        throw "That doesn't look like an ODJ blob (expected a long base64 string, got $($blob.Length) characters)."
    }

    $osInfo = Get-CimInstance Win32_OperatingSystem
    Write-TbInfo "This PC: $env:COMPUTERNAME  ($($osInfo.Caption))"
    Write-TbInfo 'The PC takes the name that is inside the blob after the reboot.'
    if (-not (Read-TbConfirm 'Apply the domain join now?' -DefaultYes)) { return }

    $f = New-TbSessionTempFile 'odj-apply.txt'
    [IO.File]::WriteAllText($f, $blob, [Text.Encoding]::Unicode)
    try {
        $out = (& djoin.exe /requestODJ /loadfile $f /windowspath $env:SystemRoot /localos 2>&1 | Out-String).Trim()
        $code = $LASTEXITCODE
    }
    finally {
        Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
    }

    if ($code -ne 0) {
        Write-TbErr "Join failed (exit $code)."
        if ($out) { $out -split "\r?\n" | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray } }
        Write-TbLog -Level Error -Action 'ODJ apply' -Target $env:COMPUTERNAME -Detail "exit $code"
        Write-TbInfo 'Common causes: blob copied incompletely, blob for a different Windows edition (Home cannot join), or already used on another PC.'
        Wait-TbKey
        return
    }

    Write-TbLog -Action 'ODJ apply' -Target $env:COMPUTERNAME -Detail 'joined (pending reboot)'
    Write-TbOk 'Join staged. It completes on the next reboot.'
    if ($src -eq 'Clipboard') { Set-TbClipboard ' ' }
    if (Read-TbConfirm 'Reboot now? (the toolbox cleans up first)' -DefaultYes) {
        $script:TbRebootOnExit = $true
        Write-TbInfo 'Closing the toolbox and cleaning up - the PC restarts about 15 seconds later.'
        Start-Sleep -Seconds 2
        return
    }
    Wait-TbKey
}

$c = 'Domain Join'
Register-TbAction -Category $c -Order 10 -Name 'Provision offline domain join blob' -Description 'Run on a domain PC: create/reuse account, copy blob' -Action { New-TbOdjBlob }
Register-TbAction -Category $c -Order 20 -Name 'Apply offline domain join blob' -Description 'Run on the new PC (elevated): join, then reboot' -Action { Install-TbOdjBlob }
