# Stale Office lock files (~$Name.xlsx etc.) on a file server.
# Office creates a hidden "owner" file while a document is open; if it is left behind, everyone who opens
# the document later is told it is "locked for editing by <someone>".
#
# Scans a folder (local path on the current target, or \\server\share\path), shows each lock file with who
# owns it, the name written inside it, and whether it or its document is open over SMB right now.
# Then: delete (or rename to .stale) all stale ones, or pick individual files.
# The scan and the delete both run ON the file server (Get-SmbOpenFile only works there, elevated).
# Based on Find-StaleOfficeLocks.ps1.

# ---------------------------------------------------------------- remote scriptblocks (self-contained)

$script:TbSbOfficeLockScan = {
    param([string]$Root, [int]$OlderThanDays)
    $officeExt = '\.(xls|xlsx|xlsm|xlsb|xltx|xltm|doc|docx|docm|dotx|dotm|ppt|pptx|pptm|potx|vsd|vsdx|mpp)$'
    $cutoff = (Get-Date).AddDays(-$OlderThanDays)

    # Open files on this server: path -> "user (computer); ..."
    $openMap = @{}
    $smbOk = $true
    try {
        foreach ($f in @(Get-SmbOpenFile -ErrorAction Stop)) {
            $k = "$($f.Path)".ToUpperInvariant()
            $u = "$($f.ClientUserName) ($($f.ClientComputerName))"
            if (-not $openMap.ContainsKey($k)) { $openMap[$k] = $u }
            elseif ($openMap[$k] -notlike "*$u*") { $openMap[$k] = $openMap[$k] + '; ' + $u }
        }
    }
    catch { $smbOk = $false }

    $getOpen = { param([string]$p) if ($p -and $openMap.ContainsKey($p.ToUpperInvariant())) { $openMap[$p.ToUpperInvariant()] } else { '' } }

    $getLockName = {
        param([string]$p)
        try {
            $fs = [IO.File]::Open($p, 'Open', 'Read', 'ReadWrite, Delete')
            try {
                $len = [Math]::Min([int]$fs.Length, 512)
                $buf = New-Object byte[] $len
                [void]$fs.Read($buf, 0, $len)
            }
            finally { $fs.Close() }
            $m = [regex]::Match([Text.Encoding]::ASCII.GetString($buf), '[\x20-\x7E]{2,}')
            if ($m.Success) { return $m.Value.Trim() }
        }
        catch { return "<unreadable: $($_.Exception.Message)>" }
        return ''
    }

    # Excel: ~$Name.xlsx. Word / PowerPoint may drop the first 1-2 characters of long names.
    $findParent = {
        param($lock)
        $rest = $lock.Name.Substring(2)
        $exact = Join-Path $lock.DirectoryName $rest
        if (Test-Path -LiteralPath $exact) { return $exact }
        $match = Get-ChildItem -LiteralPath $lock.DirectoryName -File -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -notlike '~$*' -and $_.Name.Length -gt $rest.Length -and
                $_.Name.EndsWith($rest, [StringComparison]::OrdinalIgnoreCase) -and
                ($_.Name.Length - $rest.Length) -le 2 } |
            Select-Object -First 1
        if ($match) { return $match.FullName }
        return ''
    }

    foreach ($lock in @(Get-ChildItem -LiteralPath $Root -Recurse -Force -File -Filter '~$*' -ErrorAction SilentlyContinue)) {
        $age = [int]((Get-Date) - $lock.LastWriteTime).TotalDays

        # Leftovers renamed by an earlier clean-up (~$Name.xlsx.stale)
        if ($lock.Name -like '*.stale') {
            [pscustomobject]@{ Status = 'Renamed (.stale)'; AgeDays = $age; NameInLock = ''; LockOwner = ''; OpenBy = ''; DocExists = $null
                LastWrite = $lock.LastWriteTime; LockFile = $lock.FullName; Document = ''; SmbChecked = $smbOk }
            continue
        }
        if ($lock.Name -notmatch $officeExt -or $lock.Length -ge 1024) { continue }

        $owner = '<unknown>'
        try { $owner = (Get-Acl -LiteralPath $lock.FullName).Owner } catch { }
        $name = & $getLockName $lock.FullName
        $parent = & $findParent $lock
        $lockOpenBy = & $getOpen $lock.FullName
        $parentOpenBy = & $getOpen $parent
        $inUse = [bool]($lockOpenBy -or $parentOpenBy)
        $old = $lock.LastWriteTime -lt $cutoff

        # The lock is old and belongs to someone other than whoever has the document open now
        $mismatch = $false
        if ($inUse -and $name -and $owner -ne '<unknown>') {
            $ownerSam = ($owner -split '\\')[-1]
            if ("$lockOpenBy $parentOpenBy" -notmatch [regex]::Escape($ownerSam)) { $mismatch = $true }
        }

        $status = 'In use'
        if (-not $inUse -and $old) { $status = 'STALE' }
        elseif ($inUse -and $mismatch -and $old) { $status = 'STALE-REUSED' }
        elseif (-not $inUse) { $status = 'Orphan-Recent' }

        $openBy = (@($lockOpenBy, $parentOpenBy) | Where-Object { $_ } | Select-Object -Unique) -join '; '
        [pscustomobject]@{
            Status = $status; AgeDays = $age; NameInLock = $name; LockOwner = $owner; OpenBy = $openBy; DocExists = [bool]$parent
            LastWrite = $lock.LastWriteTime; LockFile = $lock.FullName; Document = $parent; SmbChecked = $smbOk
        }
    }
}

# Re-checks SMB opens for each lock AND its document right before acting.
$script:TbSbOfficeLockRemove = {
    param([string[]]$Locks, [string[]]$Docs, [string]$Mode)
    $open = @{}
    try { foreach ($f in @(Get-SmbOpenFile -ErrorAction Stop)) { $open["$($f.Path)".ToUpperInvariant()] = "$($f.ClientUserName)" } } catch { }
    for ($i = 0; $i -lt $Locks.Count; $i++) {
        $p = $Locks[$i]
        $d = ''
        if ($i -lt $Docs.Count) { $d = $Docs[$i] }
        $by = ''
        if ($open.ContainsKey($p.ToUpperInvariant())) { $by = $open[$p.ToUpperInvariant()] }
        elseif ($d -and $open.ContainsKey($d.ToUpperInvariant())) { $by = $open[$d.ToUpperInvariant()] + ' (document)' }
        if ($by) { [pscustomobject]@{ LockFile = $p; Result = "SKIPPED - open now by $by" }; continue }
        if (-not (Test-Path -LiteralPath $p)) { [pscustomobject]@{ LockFile = $p; Result = 'Already gone' }; continue }
        try {
            if ($Mode -eq 'Rename' -and $p -notlike '*.stale') {
                Rename-Item -LiteralPath $p -NewName ((Split-Path -Path $p -Leaf) + '.stale') -Force -ErrorAction Stop
                [pscustomobject]@{ LockFile = $p; Result = 'Renamed to .stale' }
            }
            else {
                Remove-Item -LiteralPath $p -Force -ErrorAction Stop
                [pscustomobject]@{ LockFile = $p; Result = 'Deleted' }
            }
        }
        catch { [pscustomobject]@{ LockFile = $p; Result = "FAILED: $($_.Exception.Message)" } }
    }
}

# ---------------------------------------------------------------- helpers

# Runs a self-contained scriptblock on a named computer (local if it's this machine).
function Invoke-TbOn {
    param([string]$Computer, [Parameter(Mandatory)][scriptblock]$ScriptBlock, [object[]]$ArgumentList = @())
    $isLocal = (-not $Computer) -or (@('localhost', '.', '127.0.0.1', $env:COMPUTERNAME) -contains $Computer) -or ($Computer -like "$env:COMPUTERNAME.*")
    if ($isLocal) { return (& $ScriptBlock @ArgumentList) }
    $p = @{ ComputerName = $Computer; ScriptBlock = $ScriptBlock; ArgumentList = $ArgumentList; ErrorAction = 'Stop' }
    if ($script:Tb.TargetCred) { $p.Credential = $script:Tb.TargetCred }
    return (Invoke-Command @p | Select-Object -Property * -ExcludeProperty PSComputerName, RunspaceId, PSShowComputerName)
}

# \\server\share\sub -> server + local path on that server; a plain path -> current target.
function Resolve-TbServerPath([string]$Path) {
    $Path = $Path.Trim().TrimEnd('\')
    if ($Path -match '^\\\\([^\\]+)\\([^\\]+)(\\.*)?$') {
        $server = $Matches[1]; $share = $Matches[2]; $rest = $Matches[3]
        $local = Invoke-TbOn -Computer $server -ArgumentList $share -ScriptBlock { param($s) "$((Get-SmbShare -Name $s -ErrorAction Stop).Path)" }
        if (-not $local) { throw "Could not find share '$share' on $server." }
        return [pscustomobject]@{ Computer = $server; LocalPath = ($local.TrimEnd('\') + $rest); Display = $Path }
    }
    $computer = ''
    if (-not (Test-TbTargetIsLocal)) { $computer = $script:Tb.Target }
    return [pscustomobject]@{ Computer = $computer; LocalPath = $Path; Display = "$Path on $(Get-TbTargetName)" }
}

function Format-TbLockLabel($x) {
    $who = $x.NameInLock
    if (-not $who) { $who = ($x.LockOwner -split '\\')[-1] }
    $extra = ''
    if ($x.OpenBy) { $extra = "  open: $($x.OpenBy)" }
    elseif ($x.DocExists -eq $false) { $extra = '  (document gone)' }
    return ('{0,-14} {1,4}d  {2,-18} {3}{4}' -f $x.Status, $x.AgeDays, (Limit-TbText $who 18), $x.LockFile, $extra)
}

function Invoke-TbOfficeLockRemove {
    param($Where, [object[]]$Items, [string]$What)
    $Items = @($Items | Where-Object { $_ })
    if ($Items.Count -eq 0) { Write-TbInfo 'Nothing selected.'; Wait-TbKey; return $false }
    $mode = 'Delete'
    if (@($Items | Where-Object { $_.Status -ne 'Renamed (.stale)' }).Count -gt 0) {
        $m = Read-TbChoice -Title "$What - $($Items.Count) lock file(s)" -Choices @('Delete them', 'Rename to .stale (Office ignores them; undo by renaming back)')
        if ($m -like 'Rename*') { $mode = 'Rename' }
    }
    Write-TbTitle "Office locks: $What"
    $Items | Select-Object -First 25 | ForEach-Object { Write-Host "   $(Format-TbLockLabel $_)" }
    if ($Items.Count -gt 25) { Write-Host "   ... and $($Items.Count - 25) more" -ForegroundColor DarkGray }
    Write-TbInfo 'Each file is re-checked right before it is touched; anything opened since the scan is skipped.'
    $verb = 'Delete'; if ($mode -eq 'Rename') { $verb = 'Rename' }
    if (-not (Read-TbConfirm "$verb $($Items.Count) lock file(s) on $($Where.Display)?")) { return $false }
    $locks = [string[]]@($Items | ForEach-Object { "$($_.LockFile)" })
    $docs = [string[]]@($Items | ForEach-Object { "$($_.Document)" })
    $res = @(Invoke-TbOn -Computer $Where.Computer -ScriptBlock $script:TbSbOfficeLockRemove -ArgumentList $locks, $docs, $mode)
    $done = @($res | Where-Object { $_.Result -eq 'Deleted' -or $_.Result -like 'Renamed*' })
    Write-TbLog -Action "Office lock $($mode.ToLower())" -Target $Where.Display -Detail "$($done.Count) of $($Items.Count): $((@($done | ForEach-Object { Split-Path -Path $_.LockFile -Leaf }) -join '; '))"
    Show-TbResult -Title "Office locks - $verb ($($done.Count) of $($Items.Count) done)" -InputObject $res -ExportName 'office-lock-cleanup'
    return $true
}

# ---------------------------------------------------------------- workspace

function Show-TbOfficeLockWorkspace {
    $last = "$($script:TbOfficeLockLastPath)"
    $path = Read-TbInput -Prompt 'Folder to scan (D:\Shares on the target, or \\server\share\folder)' -Default $last -Mandatory
    $days = [int](Read-TbInput -Prompt 'Treat lock files older than how many days as stale' -Default '7' -Validate { param($v) $v -match '^\d+$' })
    $where = Resolve-TbServerPath $path
    $script:TbOfficeLockLastPath = $path
    if (-not $where.Computer -and -not (Test-TbElevated)) {
        Write-TbWarn 'This PowerShell is not elevated - open-file detection (Get-SmbOpenFile) needs admin, so in-use files cannot be detected.'
    }
    $rescan = $true
    $all = @()
    $rankOf = @{ 'STALE' = 0; 'STALE-REUSED' = 1; 'Orphan-Recent' = 2; 'Renamed (.stale)' = 3 }
    $lockRank = { $r = $rankOf["$($_.Status)"]; if ($null -eq $r) { 4 } else { $r } }
    while ($true) {
        if ($rescan) {
            Write-TbTitle 'Office lock files'
            Write-TbInfo "Scanning $($where.Display) (lock files and their documents, plus who has them open)..."
            $all = @(Invoke-TbOn -Computer $where.Computer -ScriptBlock $script:TbSbOfficeLockScan -ArgumentList $where.LocalPath, $days |
                    Sort-Object -Property @(@{ Expression = $lockRank }, @{ Expression = { $_.AgeDays }; Descending = $true }))
            $rescan = $false
        }
        $stale = @($all | Where-Object { $_.Status -eq 'STALE' })
        $reused = @($all | Where-Object { $_.Status -eq 'STALE-REUSED' })
        $orphan = @($all | Where-Object { $_.Status -eq 'Orphan-Recent' })
        $renamed = @($all | Where-Object { $_.Status -eq 'Renamed (.stale)' })
        $inuse = @($all | Where-Object { $_.Status -eq 'In use' })
        $hdr = @(
            "Folder: $($where.Display)   Stale after: $days days   Lock files found: $($all.Count)",
            "STALE: $($stale.Count)   STALE-REUSED: $($reused.Count)   Orphan-Recent: $($orphan.Count)   In use: $($inuse.Count)   Old .stale leftovers: $($renamed.Count)",
            ''
        )
        if ($all.Count -gt 0 -and -not $all[0].SmbChecked) { $hdr = @('*** Could not read open files (needs admin on the file server) - "in use" cannot be detected ***') + $hdr }
        $items = @(
            New-TbItem "Delete ALL stale lock files ($($stale.Count) - not open, older than $days days)" 'all'
            New-TbItem 'Pick lock files to delete (list)' 'pick'
            New-TbItem 'View the full report' 'report'
        )
        if ($renamed.Count) { $items += New-TbItem "Delete old .stale leftovers ($($renamed.Count))" 'leftovers' }
        $items += @(
            New-TbItem 'What do the statuses mean?' 'help'
            New-TbItem 'Rescan' 'rescan'
        )
        $c = Show-TbMenu -Title 'Office lock files (~$)' -Header $hdr -Items $items
        if (-not $c) { return }
        Write-TbTitle "Office lock files > $($c.Label)"
        $act = $c.Value
        $script:TbLockChanged = $false
        Invoke-TbSafely -Name $c.Label -ScriptBlock {
            switch ($act) {
                'all' { $script:TbLockChanged = Invoke-TbOfficeLockRemove -Where $where -Items $stale -What 'all stale' }
                'pick' {
                    $choices = @($all | Where-Object { $_.Status -ne 'In use' })
                    if ($choices.Count -eq 0) { Write-TbInfo 'Every lock file found is in use right now.'; Wait-TbKey; return }
                    $pick = @(Show-TbMenu -Title 'Space to check, Enter to continue (in-use files are not listed)' -Items $choices -MultiSelect -LabelScript { param($x) Format-TbLockLabel $x })
                    if (@($pick | Where-Object { $_.Status -eq 'STALE-REUSED' }).Count) {
                        Write-TbTitle 'Office lock files'
                        Write-TbWarn 'STALE-REUSED files belong to a document someone has open now - they are skipped unless that person closes it first.'
                        Start-Sleep -Seconds 2
                    }
                    $script:TbLockChanged = Invoke-TbOfficeLockRemove -Where $where -Items $pick -What 'selected'
                }
                'report' {
                    Show-TbResult -Title "Office lock files - $($where.Display)" -ExportName 'office-locks' -InputObject ($all | Select-Object Status, AgeDays, NameInLock, LockOwner, OpenBy, DocExists, LastWrite, LockFile)
                }
                'leftovers' { $script:TbLockChanged = Invoke-TbOfficeLockRemove -Where $where -Items $renamed -What 'old .stale leftovers' }
                'help' {
                    Write-Host ''
                    Write-Host '   STALE             Not open and older than the cut-off. Safe to delete - this is what clears'
                    Write-Host '                     "locked for editing by <someone>" when nobody really has the file open.'
                    Write-Host '   STALE-REUSED      Document is open now, but the lock is old and names someone else (users see'
                    Write-Host '                     the wrong name). Have the current user close it, rescan, then delete.'
                    Write-Host '   Orphan-Recent     Not open but recent - usually Office crashed or was killed. Fine to delete if'
                    Write-Host '                     you know the user is not editing it; otherwise wait and rescan.'
                    Write-Host '   In use            Someone has it open right now. Never touched.'
                    Write-Host '   Renamed (.stale)  Left over from an earlier rename clean-up. Office ignores these; safe to delete.'
                    Write-Host ''
                    Write-Host '   Delete and rename both re-check SMB open files immediately before touching each file.'
                    Wait-TbKey
                }
                'rescan' { $script:TbLockChanged = $true }
            }
        }
        if ($script:TbLockChanged) { $rescan = $true }
    }
}

$c = 'File Server'
Register-TbAction -Category $c -Order 10 -Name 'Stale Office lock files (~$)' -Description 'Find "locked for editing by..." leftovers; delete all or pick' -Action { Show-TbOfficeLockWorkspace }
Register-TbAction -Category $c -Order 20 -Name 'Open files' -Description 'Find and force-close locked files (same as Network & Sessions)' -Action { Show-TbOpenFiles }
Register-TbAction -Category $c -Order 30 -Name 'Shares on target' -Description 'Share + NTFS permissions (same as Permissions & Access)' -Action { Show-TbShareWorkspace }
