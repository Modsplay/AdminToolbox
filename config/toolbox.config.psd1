# Shared defaults for everyone who runs the toolbox.
# Personal overrides go in %APPDATA%\AdminToolbox\config.local.psd1 (same layout,
# only the keys you want to change). That file is never touched by updates.
@{
    Organization = 'Contoso'

    AD = @{
        # Domain controller to use. Blank = let the AD module pick the nearest DC.
        Server       = ''
        # When RSAT isn't installed on the box you're on, the AD cmdlets are imported
        # from this server via implicit remoting. Use a domain controller here
        # (a member server will hit the Kerberos double-hop unless you set an AD credential).
        ProxyServer  = ''
        # Limit searches to an OU. Blank = whole domain.
        SearchBase   = ''
        ResultLimit  = 500
        # Groups that the clone/copy tools never copy and that get a warning when added.
        ProtectedGroups = @('Domain Admins', 'Enterprise Admins', 'Schema Admins', 'Administrators',
                            'Account Operators', 'Server Operators', 'Backup Operators', 'Print Operators',
                            'Group Policy Creator Owners', 'DnsAdmins')
    }

    NewUser = @{
        DefaultOU             = ''                   # e.g. 'OU=Users,OU=Corp,DC=contoso,DC=com'. Blank = pick each time.
        UpnSuffix             = ''                   # Blank = domain DNS name.
        SamFormat             = '{first}.{last}'     # Tokens: {first} {last} {f} {l}
        DisplayNameFormat     = '{first} {last}'
        EmailFormat           = ''                   # e.g. '{sam}@contoso.com'. Blank = don't set mail.
        HomeDirectory         = ''                   # e.g. '\\fs01\home$\{sam}'. Blank = none.
        HomeDrive             = 'H:'
        CreateHomeFolder      = $true                # Create the folder and grant the user Modify.
        DefaultGroups         = @()                  # Group names every new user gets.
        ChangePasswordAtLogon = $true
        PasswordLength        = 16
    }

    Clone = @{
        # Attributes copied from the source user (must be New-ADUser parameter names).
        CopyAttributes = @('Department', 'Title', 'Company', 'Office', 'Manager', 'StreetAddress',
                           'City', 'State', 'PostalCode', 'Country', 'Organization', 'Division', 'ScriptPath')
        CopyGroups     = $true
        SameOU         = $true
    }

    Exchange = @{
        Server              = ''       # Exchange server FQDN. Blank = find the servers in AD and pick one.
        UseSSL              = $false   # $true = https://server/PowerShell/ (needs a cert the client trusts)
        AutoConnect         = $false   # Connect when the toolbox starts (otherwise on first Exchange tool)
        SharedMailboxOU     = ''       # OU for new shared mailboxes. Blank = pick.
        DistributionGroupOU = ''       # OU for new distribution groups. Blank = pick.
        TrackingHours       = 24       # Default look-back for message tracking / message trace
        # Which Exchange to use when a mail tool needs a connection: 'OnPrem', 'Online', or '' to ask.
        Prefer              = ''
        # Exchange Online (Microsoft 365)
        OnlineAdminUPN      = ''       # Pre-fills the sign-in, e.g. 'admin@contoso.onmicrosoft.com'
        DisableWAM          = $true    # Sign in through the browser instead of the Windows account broker (leaves less behind on the box)
    }

    DomainJoin = @{
        DefaultOU = ''               # OU for new computer accounts, e.g. 'OU=Workstations,DC=contoso,DC=com'. Blank = pick / default container.
    }

    Offboard = @{
        DisabledOU       = ''        # e.g. 'OU=Disabled Users,DC=contoso,DC=com'. Blank = don't move.
        ResetPassword    = $true
        RemoveGroups     = $true
        StampDescription = $true
    }

    Reports = @{
        StaleDays          = 90
        PasswordExpiryDays = 14
        RecentDays         = 7
    }

    # The toolbox is meant to leave nothing behind on the machine you run it on.
    # Logs: only written to CentralPath (a share). LocalPath is off by default.
    Logging = @{
        CentralPath = ''               # e.g. '\\fs01\it$\ToolboxLogs' - every change is appended here (one CSV per month).
        LocalPath   = ''               # Leave blank to keep the local machine clean.
    }

    # Exports (CSV) are written to the session's temp folder. When you quit, you're asked
    # to move them to CentralExportPath (if set) or they are deleted with everything else.
    CentralExportPath = ''             # e.g. '\\fs01\it$\ToolboxExports'

    UI = @{
        SimpleMenus   = $false         # $true = numbered menus instead of arrow keys.
        Accent        = 'Cyan'         # Any [ConsoleColor] name.
        CategoryOrder = @('AD Users', 'AD Groups', 'Exchange', 'Exchange Org', 'Domain Join', 'Permissions & Access', 'File Server', 'Local Accounts',
                          'Network & Sessions', 'System', 'Toolbox')
    }
}
