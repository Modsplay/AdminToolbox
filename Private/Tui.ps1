# Text UI: arrow-key menus, multi-select pickers, a scrolling result pager and prompt helpers.
# Falls back to numbered menus when raw key input isn't available (e.g. Enter-PSSession, ISE).

$script:TbRawKeyCache = $null

function Test-TbRawKeys {
    if ($script:Tb -and $script:Tb.SimpleMenus) { return $false }
    if ($null -ne $script:TbRawKeyCache) { return $script:TbRawKeyCache }
    $ok = $false
    try {
        if (@('ConsoleHost', 'Visual Studio Code Host') -contains $Host.Name -and -not [Console]::IsInputRedirected) {
            $null = [Console]::WindowWidth
            $ok = $true
        }
    }
    catch { $ok = $false }
    $script:TbRawKeyCache = $ok
    return $ok
}

function Get-TbAccent {
    try { return [ConsoleColor]$script:Tb.Config.UI.Accent } catch { return [ConsoleColor]::Cyan }
}

function Get-TbWidth {
    try { return [Math]::Max(40, $Host.UI.RawUI.WindowSize.Width - 1) } catch { return 119 }
}

function Get-TbHeight {
    try { return [Math]::Max(12, $Host.UI.RawUI.WindowSize.Height) } catch { return 30 }
}

function Limit-TbText {
    param([AllowNull()][object]$Text, [int]$Width)
    $s = ''
    if ($null -ne $Text) { $s = [string]$Text }
    $s = $s -replace "[`r`n`t]", ' '
    if ($Width -le 0) { return '' }
    if ($s.Length -gt $Width) {
        if ($Width -gt 3) { return $s.Substring(0, $Width - 3) + '...' }
        return $s.Substring(0, $Width)
    }
    return $s
}

function Format-TbPad([string]$Text, [int]$Width) {
    return (Limit-TbText $Text $Width).PadRight($Width)
}

function New-TbItem([string]$Label, $Value) {
    return [pscustomobject]@{ Label = $Label; Value = $Value }
}

function Get-TbStatusText {
    $t = $script:Tb
    $adText = 'AD: unavailable'
    if ($t.ADAvailable) {
        $adText = "AD: $($t.ADDomain)"
        if ($t.ADServer) { $adText += " @ $($t.ADServer)" }
        if ($t.ADCred) { $adText += " as $($t.ADCred.UserName)" }
        if ($t.ADMode -eq 'Proxy') { $adText += ' (proxy)' }
    }
    if ($t.ExConnected) {
        if ($t.ExMode -eq 'Online') { $adText += " | EXO: $($t.ExServer)" } else { $adText += " | EX: $($t.ExServer.Split('.')[0])" }
    }
    $tgt = "Target: $(Get-TbTargetName)"
    if ($t.TargetCred) { $tgt += " as $($t.TargetCred.UserName)" }
    $elev = 'not elevated'
    if (Test-TbElevated) { $elev = 'elevated' }
    return " AdminToolbox $($t.Version) | $env:USERDOMAIN\$env:USERNAME ($elev) | $tgt | $adText"
}

function Write-TbStatusBar {
    $w = Get-TbWidth
    Write-Host (Format-TbPad (Get-TbStatusText) $w) -ForegroundColor Black -BackgroundColor (Get-TbAccent)
}

function Write-TbTitle([string]$Title) {
    Clear-Host
    Write-TbStatusBar
    Write-Host " $Title" -ForegroundColor (Get-TbAccent)
    Write-Host (' ' + ('-' * ((Get-TbWidth) - 2))) -ForegroundColor DarkGray
    Write-Host ' (type ! at any prompt to cancel)' -ForegroundColor DarkGray
}

function Write-TbInfo([string]$Message) { Write-Host "  $Message" -ForegroundColor Gray }
function Write-TbOk([string]$Message) { Write-Host "  [OK] $Message" -ForegroundColor Green }
function Write-TbWarn([string]$Message) { Write-Host "  [!] $Message" -ForegroundColor Yellow }
function Write-TbErr([string]$Message) { Write-Host "  [X] $Message" -ForegroundColor Red }

function Wait-TbKey {
    if (Test-TbRawKeys) {
        Write-Host '  Press any key to continue...' -ForegroundColor DarkGray
        [void][Console]::ReadKey($true)
    }
    else {
        [void](Read-Host '  Press Enter to continue')
    }
}

function Stop-TbCancelled {
    throw (New-Object System.OperationCanceledException 'Cancelled by user')
}

function Invoke-TbSafely {
    # Parameter variables use unusual names on purpose: the scriptblock runs in a child scope of this
    # function, so a param called $Name would shadow a $name the caller's scriptblock relies on.
    param(
        [Parameter(Mandatory)][Alias('ScriptBlock')][scriptblock]$TbSafeBlock,
        [Alias('Name')][string]$TbSafeName = 'Action'
    )
    try {
        $null = & $TbSafeBlock
    }
    catch {
        $ex = $_.Exception
        if ($ex -is [System.OperationCanceledException] -or $ex.InnerException -is [System.OperationCanceledException]) {
            Write-TbWarn 'Cancelled.'
            Start-Sleep -Milliseconds 700
            return
        }
        Write-TbErr "$TbSafeName failed: $($ex.Message)"
        Write-TbLog -Level Error -Action $TbSafeName -Detail $ex.Message
        Wait-TbKey
    }
}

# ---------------------------------------------------------------- prompts

function Read-TbInput {
    param(
        [Parameter(Mandatory)][string]$Prompt,
        [string]$Default,
        [switch]$Mandatory,
        [switch]$AsSecure,
        [scriptblock]$Validate,
        [string]$ValidateMessage = 'Invalid value.'
    )
    while ($true) {
        $p = "  $Prompt"
        if ($Default) { $p += " [$Default]" }
        if ($AsSecure) {
            $sec = Read-Host -Prompt $p -AsSecureString
            if ($sec.Length -eq 0 -and $Mandatory) { Write-TbWarn 'A value is required.'; continue }
            return $sec
        }
        $v = Read-Host -Prompt $p
        if ($null -ne $v) { $v = $v.Trim() }
        if ($v -eq '!') { Stop-TbCancelled }
        if ($v -eq '-') { $v = '' }
        elseif ([string]::IsNullOrEmpty($v)) { $v = $Default }
        if ($Mandatory -and [string]::IsNullOrWhiteSpace($v)) { Write-TbWarn 'A value is required (! to cancel).'; continue }
        if ($v -and $Validate -and -not (& $Validate $v)) { Write-TbWarn $ValidateMessage; continue }
        return $v
    }
}

function Read-TbConfirm {
    param([Parameter(Mandatory)][string]$Prompt, [switch]$DefaultYes)
    $suffix = '(y/N)'
    if ($DefaultYes) { $suffix = '(Y/n)' }
    while ($true) {
        $v = Read-Host "  $Prompt $suffix"
        if ($null -ne $v) { $v = $v.Trim() }
        if ($v -eq '!') { Stop-TbCancelled }
        if ([string]::IsNullOrEmpty($v)) { return [bool]$DefaultYes }
        if ($v -match '^(y|yes)$') { return $true }
        if ($v -match '^(n|no)$') { return $false }
    }
}

# Typed confirmation for destructive actions.
function Read-TbTypedConfirm {
    param([Parameter(Mandatory)][string]$Expected, [string]$What = 'this')
    $v = Read-Host "  Type '$Expected' to confirm $What"
    if ($v -ne $Expected) { Write-TbWarn 'Confirmation did not match - nothing changed.'; return $false }
    return $true
}

function Read-TbChoice {
    param([Parameter(Mandatory)][string]$Title, [Parameter(Mandatory)][string[]]$Choices, [string[]]$Header = @())
    $c = Show-TbMenu -Title $Title -Items $Choices -Header $Header
    if ($null -eq $c) { Stop-TbCancelled }
    return [string]$c
}

function Read-TbDate {
    param([string]$Prompt = 'Date (yyyy-MM-dd)', [switch]$AllowNever)
    while ($true) {
        $hint = ''
        if ($AllowNever) { $hint = " or 'never'" }
        $v = Read-TbInput -Prompt "$Prompt$hint" -Mandatory
        if ($AllowNever -and $v -eq 'never') { return }
        $d = [datetime]::MinValue
        if ([datetime]::TryParse($v, [ref]$d)) { return $d }
        Write-TbWarn 'Could not parse that date.'
    }
}

function Expand-TbNumberList([string]$Text) {
    $out = New-Object System.Collections.Generic.List[int]
    foreach ($tok in ($Text -split ',')) {
        $tok = $tok.Trim()
        if ($tok -match '^(\d+)\s*-\s*(\d+)$') {
            $a = [int]$Matches[1]; $b = [int]$Matches[2]
            if ($a -gt $b) { $tmp = $a; $a = $b; $b = $tmp }
            for ($i = $a; $i -le $b; $i++) { $out.Add($i) }
        }
        elseif ($tok -match '^\d+$') { $out.Add([int]$tok) }
    }
    return $out
}

# ---------------------------------------------------------------- menu / picker

<#
 Show-TbMenu returns the selected item (or, with -MultiSelect, the checked items - or the
 highlighted item if nothing is checked). Returns $null when the user backs out with Esc.
 Callers using -MultiSelect should wrap the call in @().
#>
function Show-TbMenu {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Title,
        [AllowNull()][AllowEmptyCollection()][object[]]$Items = @(),
        [scriptblock]$LabelScript,
        [string[]]$Header = @(),
        [switch]$MultiSelect,
        [switch]$PreSelectAll
    )
    if ($null -eq $Items) { $Items = @() }
    if ($null -eq $Header) { $Header = @() }
    if ($Items.Count -eq 0) {
        Write-TbWarn "$Title - nothing to show."
        Wait-TbKey
        return
    }
    if (-not $LabelScript) {
        $LabelScript = {
            param($i)
            if ($i -is [string]) { $i }
            elseif ($null -ne $i.PSObject.Properties['Label']) { [string]$i.Label }
            else { [string]$i }
        }
    }
    $entries = New-Object System.Collections.Generic.List[object]
    foreach ($it in $Items) {
        $entries.Add([pscustomobject]@{ Item = $it; Text = [string](& $LabelScript $it); Checked = [bool]$PreSelectAll })
    }

    if (-not (Test-TbRawKeys)) {
        return (Show-TbMenuSimple -Title $Title -Entries $entries -Header $Header -MultiSelect:$MultiSelect)
    }

    $filter = ''
    $pos = 0
    $top = 0
    $lastW = -1
    $lastH = -1
    $origin = 0
    $cursorWas = $true
    try { $cursorWas = [Console]::CursorVisible } catch { }
    try { [Console]::CursorVisible = $false } catch { }
    try {
        while ($true) {
            $w = Get-TbWidth
            $h = Get-TbHeight
            if ($w -ne $lastW -or $h -ne $lastH) {
                Clear-Host
                $origin = [Console]::CursorTop
                $lastW = $w; $lastH = $h
            }
            if ($filter) {
                $view = @($entries | Where-Object { $_.Text.IndexOf($filter, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
            }
            else { $view = $entries.ToArray() }   # not @($entries): @() around a List[object] here throws 'Argument types do not match' in Windows PowerShell

            $rows = [Math]::Max(3, $h - 5 - $Header.Count)
            if ($pos -ge $view.Count) { $pos = $view.Count - 1 }
            if ($pos -lt 0) { $pos = 0 }
            if ($pos -lt $top) { $top = $pos }
            if ($pos -ge ($top + $rows)) { $top = $pos - $rows + 1 }
            if ($top -lt 0) { $top = 0 }

            [Console]::SetCursorPosition(0, $origin)
            Write-TbStatusBar
            Write-Host (Format-TbPad " $Title" $w) -ForegroundColor (Get-TbAccent)
            foreach ($line in $Header) { Write-Host (Format-TbPad "  $line" $w) -ForegroundColor Gray }
            if ($filter) { $ft = "  Filter: $filter   ($($view.Count) of $($entries.Count))" } else { $ft = '  (type to filter)' }
            Write-Host (Format-TbPad $ft $w) -ForegroundColor DarkGray

            for ($r = 0; $r -lt $rows; $r++) {
                $idx = $top + $r
                if ($idx -lt $view.Count) {
                    $e = $view[$idx]
                    $mark = ''
                    if ($MultiSelect) { if ($e.Checked) { $mark = '[x] ' } else { $mark = '[ ] ' } }
                    if ($idx -eq $pos) {
                        Write-Host (Format-TbPad (" > $mark" + $e.Text) $w) -ForegroundColor Black -BackgroundColor (Get-TbAccent)
                    }
                    else {
                        Write-Host (Format-TbPad ("   $mark" + $e.Text) $w)
                    }
                }
                else { Write-Host (' ' * $w) }
            }
            if ($MultiSelect) {
                $nChecked = @($entries | Where-Object { $_.Checked }).Count
                $keys = "Space=toggle  Ctrl+A=all/none  Enter=confirm  Esc=cancel  | checked: $nChecked"
            }
            else { $keys = 'Up/Down PgUp/PgDn Home/End  Enter=select  Esc=back' }
            if ($view.Count) { $pt = "[$($pos + 1)/$($view.Count)]" } else { $pt = '[0/0]' }
            Write-Host (Format-TbPad " $keys  $pt" $w) -ForegroundColor DarkGray -NoNewline

            $k = [Console]::ReadKey($true)
            switch ($k.Key) {
                'UpArrow' { if ($pos -gt 0) { $pos-- } else { $pos = $view.Count - 1 } }
                'DownArrow' { if ($pos -lt $view.Count - 1) { $pos++ } else { $pos = 0 } }
                'PageUp' { $pos -= $rows }
                'PageDown' { $pos = [Math]::Min($view.Count - 1, $pos + $rows) }
                'Home' { $pos = 0 }
                'End' { $pos = $view.Count - 1 }
                'Enter' {
                    if ($view.Count -gt 0) {
                        if ($MultiSelect) {
                            $checked = @($entries | Where-Object { $_.Checked })
                            if ($checked.Count -eq 0) { $checked = @($view[$pos]) }
                            return ($checked | ForEach-Object { $_.Item })
                        }
                        return $view[$pos].Item
                    }
                }
                'Escape' { if ($filter) { $filter = ''; $pos = 0 } else { return } }
                'Backspace' { if ($filter.Length -gt 0) { $filter = $filter.Substring(0, $filter.Length - 1); $pos = 0 } }
                'Spacebar' {
                    if ($MultiSelect) {
                        if ($view.Count -gt 0) {
                            $view[$pos].Checked = -not $view[$pos].Checked
                            if ($pos -lt $view.Count - 1) { $pos++ }
                        }
                    }
                    else { $filter += ' '; $pos = 0 }
                }
                default {
                    if ($MultiSelect -and $k.Key -eq [ConsoleKey]::A -and ($k.Modifiers -band [ConsoleModifiers]::Control)) {
                        $any = @($view | Where-Object { -not $_.Checked }).Count -gt 0
                        foreach ($e in $view) { $e.Checked = $any }
                    }
                    elseif ($k.KeyChar -and -not [char]::IsControl($k.KeyChar)) {
                        $filter += $k.KeyChar
                        $pos = 0
                    }
                }
            }
        }
    }
    finally {
        try { [Console]::CursorVisible = $cursorWas } catch { }
        Clear-Host
    }
}

function Show-TbMenuSimple {
    param(
        [string]$Title,
        [System.Collections.Generic.List[object]]$Entries,
        [string[]]$Header = @(),
        [switch]$MultiSelect
    )
    $filter = ''
    while ($true) {
        Write-Host ''
        Write-Host (Get-TbStatusText) -ForegroundColor (Get-TbAccent)
        Write-Host "== $Title ==" -ForegroundColor (Get-TbAccent)
        foreach ($l in $Header) { Write-Host "  $l" }
        if ($filter) {
            $view = @($Entries | Where-Object { $_.Text.IndexOf($filter, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
            Write-Host "  Filter: '$filter' ($($view.Count) of $($Entries.Count))" -ForegroundColor DarkGray
        }
        else { $view = $Entries.ToArray() }
        $max = [Math]::Min($view.Count, 60)
        for ($i = 0; $i -lt $max; $i++) {
            $m = ''
            if ($MultiSelect) { if ($view[$i].Checked) { $m = '[x] ' } else { $m = '[ ] ' } }
            Write-Host ('{0,4}. {1}{2}' -f ($i + 1), $m, $view[$i].Text)
        }
        if ($view.Count -gt $max) { Write-Host "  ... $($view.Count - $max) more - type text to filter" -ForegroundColor DarkGray }
        if ($MultiSelect) { $hint = '  Numbers (1,3,5-7), all, ok=accept checked, text=filter, Enter=back' }
        else { $hint = '  Number, text=filter, Enter=back' }
        $in = Read-Host $hint
        if ([string]::IsNullOrWhiteSpace($in)) {
            if ($filter) { $filter = ''; continue }
            return
        }
        $in = $in.Trim()
        if ($in -eq '!') { return }
        if ($MultiSelect -and $in -eq 'all') { return ($view | ForEach-Object { $_.Item }) }
        if ($MultiSelect -and $in -eq 'ok') {
            $c = @($Entries | Where-Object { $_.Checked })
            if ($c.Count -eq 0) { Write-TbWarn 'Nothing is checked.'; continue }
            return ($c | ForEach-Object { $_.Item })
        }
        if ($in -match '^[\d\s,\-]+$') {
            $picked = @(Expand-TbNumberList $in | Where-Object { $_ -ge 1 -and $_ -le $view.Count } | ForEach-Object { $view[$_ - 1] })
            if ($picked.Count -eq 0) { Write-TbWarn 'No valid selection.'; continue }
            if ($MultiSelect) { return ($picked | ForEach-Object { $_.Item }) }
            return $picked[0].Item
        }
        $filter = $in
    }
}

# ---------------------------------------------------------------- result viewer

function Show-TbResult {
    [CmdletBinding()]
    param(
        [string]$Title = 'Results',
        [Parameter(ValueFromPipeline)][object[]]$InputObject,
        [string[]]$Property,
        [switch]$List,
        [string]$ExportName = 'export'
    )
    begin { $data = New-Object System.Collections.Generic.List[object] }
    process { foreach ($o in $InputObject) { if ($null -ne $o) { $data.Add($o) } } }
    end {
        $clean = @($data | ForEach-Object {
                if ($_ -isnot [string] -and $null -ne $_.PSObject.Properties['RunspaceId']) {
                    $_ | Select-Object -Property * -ExcludeProperty PSComputerName, RunspaceId, PSShowComputerName
                }
                else { $_ }
            })
        if ($Property) { $clean = @($clean | Select-Object -Property $Property) }
        if ($clean.Count -eq 0) {
            $lines = @('', '  (no results)')
        }
        else {
            if ($List) { $text = $clean | Format-List | Out-String -Width 4096 }
            else { $text = $clean | Format-Table -AutoSize | Out-String -Width 4096 }
            $lines = @(($text -split "\r?\n") | ForEach-Object { $_.TrimEnd() })
            while ($lines.Count -gt 0 -and $lines[0] -eq '') { $lines = @($lines | Select-Object -Skip 1) }
            while ($lines.Count -gt 0 -and $lines[-1] -eq '') { $lines = @($lines[0..($lines.Count - 2)]) }
        }
        $exportData = $null
        if ($clean.Count -gt 0 -and $clean[0] -isnot [string]) { $exportData = $clean }
        Show-TbPager -Title "$Title ($($clean.Count))" -Lines $lines -Data $exportData -ExportName $ExportName
    }
}

function Show-TbPager {
    param([string]$Title, [string[]]$Lines = @(), [object[]]$Data, [string]$ExportName = 'export')
    if (-not (Test-TbRawKeys)) {
        Write-Host ''
        Write-Host "== $Title ==" -ForegroundColor (Get-TbAccent)
        $Lines | ForEach-Object { Write-Host $_ }
        $a = Read-Host '  E=export CSV, C=copy to clipboard, Enter=continue'
        if ($a -match '^e' -and $Data) { Write-TbOk "Saved: $(Export-TbData -Data $Data -Name $ExportName)" }
        elseif ($a -match '^c') { Copy-TbPagerContent -Lines $Lines -Data $Data; Write-TbOk 'Copied.' }
        return
    }
    $top = 0
    $left = 0
    $msg = ''
    $lastW = -1; $lastH = -1; $origin = 0
    $cursorWas = $true
    try { $cursorWas = [Console]::CursorVisible } catch { }
    try { [Console]::CursorVisible = $false } catch { }
    try {
        while ($true) {
            $w = Get-TbWidth
            $h = Get-TbHeight
            if ($w -ne $lastW -or $h -ne $lastH) { Clear-Host; $origin = [Console]::CursorTop; $lastW = $w; $lastH = $h }
            $rows = [Math]::Max(3, $h - 4)
            $maxTop = [Math]::Max(0, $Lines.Count - $rows)
            if ($top -gt $maxTop) { $top = $maxTop }
            if ($top -lt 0) { $top = 0 }
            if ($left -lt 0) { $left = 0 }

            [Console]::SetCursorPosition(0, $origin)
            Write-TbStatusBar
            $last = [Math]::Min($Lines.Count, $top + $rows)
            Write-Host (Format-TbPad (" $Title   lines $($top + 1)-$last of $($Lines.Count)") $w) -ForegroundColor (Get-TbAccent)
            for ($r = 0; $r -lt $rows; $r++) {
                $idx = $top + $r
                $seg = ''
                if ($idx -lt $Lines.Count) {
                    $line = [string]$Lines[$idx]
                    if ($line.Length -gt $left) { $seg = $line.Substring($left) }
                }
                Write-Host (Format-TbPad $seg $w)
            }
            $keys = ' Up/Down PgUp/PgDn Left/Right  C=copy'
            if ($Data) { $keys += '  E=export CSV' }
            $keys += '  Esc=back'
            Write-Host (Format-TbPad "$keys   $msg" $w) -ForegroundColor DarkGray -NoNewline
            $msg = ''

            $k = [Console]::ReadKey($true)
            switch ($k.Key) {
                'UpArrow' { $top-- }
                'DownArrow' { $top++ }
                'PageUp' { $top -= $rows }
                'PageDown' { $top += $rows }
                'Home' { $top = 0; $left = 0 }
                'End' { $top = $maxTop }
                'LeftArrow' { $left -= 20 }
                'RightArrow' { $left += 20 }
                'E' { if ($Data) { $msg = "Saved: $(Export-TbData -Data $Data -Name $ExportName)" } }
                'C' { Copy-TbPagerContent -Lines $Lines -Data $Data; $msg = 'Copied to clipboard.' }
                'Escape' { return }
                'Enter' { return }
                'Q' { return }
                'Backspace' { return }
            }
        }
    }
    finally {
        try { [Console]::CursorVisible = $cursorWas } catch { }
        Clear-Host
    }
}

function Copy-TbPagerContent {
    param([string[]]$Lines, [object[]]$Data)
    if ($Data) {
        # Tab-separated so it pastes straight into Excel / Teams tables.
        $text = ($Data | ConvertTo-Csv -Delimiter "`t" -NoTypeInformation) -join "`r`n"
    }
    else { $text = $Lines -join "`r`n" }
    Set-TbClipboard $text
}

function Show-TbSecret([string]$Label, [string]$Secret) {
    Write-Host ''
    Write-Host "  $Label : " -NoNewline
    Write-Host $Secret -ForegroundColor Yellow
    if (Read-TbConfirm 'Copy to clipboard? (cleared when you quit)' -DefaultYes) {
        Set-TbClipboard $Secret
        Write-TbOk 'Copied.'
    }
}
