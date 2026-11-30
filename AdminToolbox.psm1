# AdminToolbox module loader.
# Private\*.ps1  - framework (state, logging, TUI)
# Tools\*.ps1    - tool files; each one calls Register-TbAction to add menu entries.
# A per-technician folder (%APPDATA%\AdminToolbox\Tools) is also loaded, so people
# can test new tools locally before committing them to the central repo.

$script:TbRoot = $PSScriptRoot

foreach ($file in Get-ChildItem -Path (Join-Path $PSScriptRoot 'Private') -Filter '*.ps1' | Sort-Object Name) {
    . $file.FullName
}

Initialize-TbState

$toolFolders = @(Join-Path $PSScriptRoot 'Tools')
if ($env:APPDATA) { $toolFolders += (Join-Path $env:APPDATA 'AdminToolbox\Tools') }

foreach ($folder in $toolFolders) {
    if (-not (Test-Path -LiteralPath $folder)) { continue }
    foreach ($file in Get-ChildItem -Path $folder -Filter '*.ps1' | Sort-Object Name) {
        try {
            . $file.FullName
        }
        catch {
            Write-Warning "AdminToolbox: failed to load tool file '$($file.FullName)': $($_.Exception.Message)"
        }
    }
}

Set-Alias -Name toolbox -Value Start-AdminToolbox
Export-ModuleMember -Function Start-AdminToolbox, Register-TbAction -Alias toolbox
