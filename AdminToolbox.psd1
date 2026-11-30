@{
    RootModule        = 'AdminToolbox.psm1'
    ModuleVersion     = '1.0.0'
    GUID              = '6b1f6a8e-3c1e-4d7b-9a51-2f0f6a3c9d11'
    Author            = 'IT Operations'
    CompanyName       = 'IT Operations'
    Description       = 'Keyboard-driven TUI toolbox for day-to-day Windows / Active Directory administration.'
    PowerShellVersion = '5.1'
    FunctionsToExport = @('Start-AdminToolbox', 'Register-TbAction')
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @('toolbox')
    PrivateData       = @{ PSData = @{ Tags = @('ActiveDirectory', 'SysAdmin', 'TUI') } }
}
