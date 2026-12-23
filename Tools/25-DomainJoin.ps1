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

# Checks a blob before djoin sees it, and reads which PC / domain / DC it is for.
# A blob is base64 of an NDR-serialized ODJ_PROVISION_DATA: it starts with 01 10 08 00 CC CC CC CC
# ("ARAIAMzMzM..." in base64) followed by a 4-byte length of the rest, so a missing start or end is detectable.
function Get-TbOdjBlobInfo([string]$Text) {
    # Drop the ----- BEGIN / END ----- marker lines the Provision step prints, then every line break / space.
    $clean = (("$Text" -replace '(?m)^\s*-{3,}.*$', '') -replace '\s', '').Trim([char]0)
    $r = [pscustomobject]@{ Valid = $false; Reason = ''; Blob = $clean; Domain = ''; Machine = ''; DC = ''; Length = $clean.Length }
    if (-not $clean) { $r.Reason = 'Nothing was pasted.'; return $r }
    if ($clean -notmatch '^[A-Za-z0-9+/]+={0,2}$') { $r.Reason = 'It contains characters that are not part of a blob (only letters, digits, + / and = at the end).'; return $r }
    $bytes = $null
    try { $bytes = [Convert]::FromBase64String($clean) }
    catch {
        $r.Reason = "It is cut off - $($clean.Length) characters is not a whole blob (a complete one is usually 2,000 to 4,000 characters and starts with ARAIAMzMzM)."
        return $r
    }
    $magic = [byte[]](0x01, 0x10, 0x08, 0x00, 0xCC, 0xCC, 0xCC, 0xCC)
    $startOk = $bytes.Length -ge 16
    for ($i = 0; $startOk -and $i -lt 8; $i++) { if ($bytes[$i] -ne $magic[$i]) { $startOk = $false } }
    if (-not $startOk) {
        $r.Reason = "The START is missing - a blob begins with ARAIAMzMzM, this one begins with '$($clean.Substring(0, [Math]::Min(10, $clean.Length)))'. Copy it again from the very first character."
        return $r
    }
    $declared = [int64][BitConverter]::ToUInt32($bytes, 8)
    if ($bytes.Length -lt (16 + $declared)) {
        $r.Reason = "The END is missing - got $($bytes.Length) of $(16 + $declared) bytes. Copy it again through the very last character."
        return $r
    }
    # Names inside the blob are UTF-16 strings; order is domain, machine name, (password), NetBIOS name, ...
    $tokens = @([regex]::Matches([Text.Encoding]::Unicode.GetString($bytes), '[\x20-\x7E]{3,}') | ForEach-Object { $_.Value })
    for ($i = 0; $i -lt $tokens.Count; $i++) {
        if ($tokens[$i] -match '^[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)+$') {
            $r.Domain = $tokens[$i]
            for ($j = $i + 1; $j -lt $tokens.Count; $j++) {
                if ($tokens[$j] -match '^[A-Za-z0-9\-]{1,15}$') { $r.Machine = $tokens[$j]; break }
            }
            break
        }
    }
    $dc = $tokens | Where-Object { $_ -match '^\\\\[A-Za-z]' } | Select-Object -First 1
    if ($dc) { $r.DC = $dc.TrimStart('\') }
    $r.Valid = $true
    return $r
}

# Reads a pasted blob that may span many lines (terminal wrap, BEGIN/END markers, e-mail / chat line breaks).
# Read-Host only takes one line at a time, and the rest of a multi-line paste waits in the input buffer, so keep
# reading until: the END marker, an empty line once something was pasted, or (without markers) the blob is complete.
function Read-TbOdjBlobPaste {
    Write-TbInfo 'Paste the blob now - one long line or many lines, BEGIN/END markers included or not.'
    Write-TbInfo 'It is read until it is complete; if it seems stuck, press Enter on an empty line.'
    $sb = New-Object System.Text.StringBuilder
    $sawBegin = $false
    for ($n = 0; $n -lt 500; $n++) {
        $line = Read-Host ' '
        if ($null -eq $line) { break }
        $t = $line.Trim()
        if ($t -eq '!') { Stop-TbCancelled }
        if ($t -match '^-{3,}\s*BEGIN') { $sawBegin = $true; continue }
        if ($t -match '^-{3,}\s*END') { break }
        if (-not $t) { if ($sb.Length -gt 0) { break } else { continue } }
        [void]$sb.AppendLine($t)
        if (-not $sawBegin -and (Get-TbOdjBlobInfo $sb.ToString()).Valid) { break }
    }
    # Throw away anything left over from the paste (e.g. a trailing line break), so it can't answer the next
    # question ("Apply the domain join now?") by accident.
    Start-Sleep -Milliseconds 300
    try { while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) } } catch { }
    return $sb.ToString()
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

    $check = Get-TbOdjBlobInfo $blob
    if (-not $check.Valid) { Write-TbWarn "djoin produced a blob that does not check out: $($check.Reason)" }
    Set-TbClipboard $blob
    Write-Host ''
    Write-Host "  Domain: $domain  |  PC: $m  |  $where" -ForegroundColor Cyan
    Write-TbOk 'Blob copied to clipboard (cleared when you quit the toolbox).'
    Write-Host ''
    # Short fixed-width lines, so the terminal never word-wraps it. Copy from BEGIN to END (markers included is
    # fine): the Apply step joins the lines back together and ignores the markers.
    Write-Host "----- BEGIN ODJ BLOB ($m / $domain) -----" -ForegroundColor DarkGray
    for ($i = 0; $i -lt $blob.Length; $i += 64) {
        Write-Host $blob.Substring($i, [Math]::Min(64, $blob.Length - $i)) -ForegroundColor Yellow
    }
    Write-Host '----- END ODJ BLOB -----' -ForegroundColor DarkGray
    Write-Host ''
    Write-TbInfo "If you copy it by hand: select from BEGIN to END - the line breaks are fine. $($blob.Length) characters,"
    Write-TbInfo "starting '$($blob.Substring(0, 10))' and ending '$($blob.Substring($blob.Length - 10))'. The Apply step joins the lines and checks it is complete."
    Write-TbInfo "On $m : run the toolbox > Domain Join > Apply offline domain join blob, then reboot."
    $save = Read-TbInput -Prompt "Also save the blob to a file (one clean line)? Enter a full path ('-' / Enter = no)"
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

    # A valid blob already on the clipboard (e.g. copied from the Provision step over RDP) -> offer it straight away.
    $info = $null
    $src = ''
    try {
        $clip = Get-TbOdjBlobInfo (@(Get-Clipboard -ErrorAction Stop) -join "`n")
        if ($clip.Valid) {
            Write-TbInfo "Found a domain join blob on the clipboard: $($clip.Machine) -> $($clip.Domain)"
            if (Read-TbConfirm 'Use it?' -DefaultYes) { $info = $clip; $src = 'Clipboard' }
        }
    }
    catch { }

    while (-not $info) {
        $src = Read-TbChoice -Title 'Where is the ODJ blob?' -Choices @('Paste it', 'Clipboard', 'File')
        Write-TbTitle 'Apply offline domain join'
        $raw = ''
        switch ($src) {
            'Clipboard' { $raw = (@(Get-Clipboard) -join "`n") }
            'Paste it' { $raw = Read-TbOdjBlobPaste }
            'File' {
                $p = Read-TbInput -Prompt 'Path to blob file' -Mandatory -Validate { param($v) Test-Path -LiteralPath $v } -ValidateMessage 'File not found.'
                $raw = Get-Content -LiteralPath $p -Raw
            }
        }
        $check = Get-TbOdjBlobInfo $raw
        if ($check.Valid) { $info = $check; break }
        Write-TbErr "That is not a complete blob: $($check.Reason)"
        Write-TbInfo 'Nothing was changed. Tip: copy it on the provisioning PC with the clipboard, or save it to a file.'
        if (-not (Read-TbConfirm 'Try again?' -DefaultYes)) { return }
        Write-TbTitle 'Apply offline domain join'
    }
    $blob = $info.Blob

    $osInfo = Get-CimInstance Win32_OperatingSystem
    Write-Host ''
    Write-TbOk "Blob checks out ($($info.Length) characters)."
    Write-TbInfo "Joins as:   $($info.Machine)"
    Write-TbInfo "Domain:     $($info.Domain)"
    if ($info.DC) { Write-TbInfo "Via DC:     $($info.DC)" }
    Write-TbInfo "This PC:    $env:COMPUTERNAME  ($($osInfo.Caption))"
    if ($info.Machine -and $info.Machine -ne $env:COMPUTERNAME) {
        Write-TbWarn "After the reboot this PC is renamed from $env:COMPUTERNAME to $($info.Machine)."
    }
    if ($osInfo.Caption -match 'Home') { Write-TbWarn 'Windows Home editions cannot join a domain - djoin will fail.' }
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
        Write-TbInfo 'Common causes: the blob was already used on another PC, the computer account was reset or deleted since it was provisioned, or this PC cannot reach the DC.'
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
