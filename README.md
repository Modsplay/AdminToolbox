# AdminToolbox

A keyboard-driven PowerShell toolbox for everyday Windows and Active Directory admin work: users, groups, permissions, local accounts, mapped drives, sessions and system checks, all from one menu. Keep it in one central repo, start it on any machine with a one-liner, and it deletes itself from that machine when you quit.

```
 AdminToolbox 1.0.0 | CONTOSO\jdoe (elevated) | Target: PC042 | AD: contoso.com
 User: asmith
   Anna Smith  <asmith>  asmith@contoso.com
   Title: Accountant   Dept: Finance   Office: HQ   Mgr: Bob Jones
   Status: Enabled, LOCKED OUT   Bad pwd count: 5
   Last logon: 2026-11-29 08:12   Pwd set: 2026-10-02 09:40   Pwd expires: 2026-12-31 09:40
  (type to filter)
 > Unlock account
   Reset password
   Group memberships (direct)
   ...
```

## The one-liner

**From GitHub or an internal web server.** Paste this into any PowerShell window:

```powershell
& ([scriptblock]::Create((irm 'https://raw.githubusercontent.com/Modsplay/AdminToolbox/main/Launch.ps1')))
```

**From a file share:**

```powershell
& '\\fs01\it$\AdminToolbox\Launch.ps1'
```

Both forms accept options:

```powershell
& ([scriptblock]::Create((irm '<url>/Launch.ps1'))) -Target PC042 -ADServer DC01
```

| Option | What it does |
|---|---|
| `-Target PC042` | Run the local-account, network and system tools against a remote PC over WinRM |
| `-ADServer DC01` | Send all AD work to one DC |
| `-SimpleMenus` | Use numbered menus (for consoles without arrow-key support) |
| `-SkipAD` | Don't load the AD module |
| `-Source Zip\|Git\|Share` | Force a download method (default: share if run from one, otherwise zip) |
| `-Token <pat>` | GitHub token for a **private** repo (used for the zip download only) |
| `-RequireSignature` | Refuse to run unless every script has a valid Authenticode signature |
| `-KeepHistory` | Leave your PSReadLine history alone |
| `-Keep` | Debug: don't delete the temp folder |

### What "no trace" covers

| Removed on quit | How |
|---|---|
| Toolbox files | Copied to `%TEMP%\AdminToolbox-xxxxxxxx`, deleted on exit |
| Leftovers from a window closed with the X button | Swept the next time you launch (a lock file prevents deleting another running session) |
| Exported CSVs | You're asked to move them to `CentralExportPath` or another path first; otherwise they're deleted |
| Passwords copied to the clipboard | Clipboard is cleared if the toolbox used it |
| Execution policy | Only set for the current process |
| The launch command in your history | Lines matching `AdminToolbox` or `Launch.ps1` are removed from the PSReadLine history file |
| Credentials you enter | Kept in memory only |

**What stays, by design:** Windows event logs (PowerShell script block logging, process creation, WinRM) and AD/DC audit events for the changes you make. The toolbox doesn't touch those. Its own change log goes **only** to `Logging.CentralPath` on a share, if you set one, so there's an audit trail off the box.

## Setup

1. Put this folder in a repo (GitHub, Azure DevOps or GitLab) or on a share that only admins can **write** to. Anyone who can change these files can run code as whoever launches the toolbox. Treat write access like Domain Admin.
2. Edit `Launch.ps1` and set `$ZipUrl` / `$RepoUrl` to your repo.
3. Edit `config/toolbox.config.psd1`. Common settings:
   - `NewUser.DefaultOU`, `SamFormat`, `EmailFormat`, `HomeDirectory`, `DefaultGroups`
   - `Offboard.DisabledOU`
   - `Logging.CentralPath` and `CentralExportPath` (shares)
   - `AD.ProxyServer`: a DC whose AD cmdlets are used when RSAT isn't installed on the box you're on
4. **Private GitHub repo:** create a fine-grained, read-only token and run:
   ```powershell
   $t = Read-Host 'token'; & ([scriptblock]::Create((irm -Headers @{Authorization="token $t"} 'https://raw.githubusercontent.com/Modsplay/AdminToolbox/main/Launch.ps1'))) -Token $t
   ```
   An internal share or an internal web server is simpler if you don't want tokens involved.
5. Optional: sign the scripts with your code-signing cert and launch with `-RequireSignature`.

## Requirements

- Windows PowerShell 5.1 or PowerShell 7+.
- AD tools need RSAT on the machine you're on, **or** `AD.ProxyServer` set to a DC (WinRM enabled).
- Remote targets need WinRM (`Enable-PSRemoting`) and admin rights on the target.
- Finding a lockout source needs permission to read the PDC's Security log.

## Keys

| Key | Action |
|---|---|
| Up/Down, PgUp/PgDn, Home/End | Move |
| Type letters | Filter the list live |
| Enter | Select |
| Esc | Clear filter, then go back |
| Space / Ctrl+A | Check one item / check or uncheck all (multi-select lists) |
| `!` at any text prompt | Cancel the current action |
| In result views: C / E / Left-Right | Copy as a tab-separated table (pastes into Excel/Teams) / export CSV / scroll sideways |

In an `Enter-PSSession` or ISE window, menus automatically switch to numbered mode. For full arrow-key menus, RDP in and run it there, or use `-Target` from your own PC.

## What's in it

**AD Users**
- **Find user** opens a page for that user. From there you can unlock the account, reset the password (random or typed), view direct and nested groups, add or remove groups, copy or compare groups with another user, edit attributes, disable/offboard, enable, set an expiry date, move OU, find the lockout source, or clone the user.
- **New user** builds the account from the config template. **Clone user** copies the OU, attributes, groups (privileged groups are skipped) and home-folder pattern. **Bulk create from CSV** creates many users at once.
- **Schedule account disable**, for one or many users at a future date and time (also on each user's page). There are two ways:
  - **Account expiration** (recommended): AD itself blocks logons from that exact moment, and nothing has to keep running.
  - **Scheduled task on a DC**: runs as SYSTEM and truly disables the account, with an optional description stamp and a random password reset. If the DC was down at that time, it runs as soon as the DC is back. The task removes itself after 30 days.
  - **Scheduled disables** lists both kinds across every writable DC, with each task's result, and can cancel them.
- Reports: locked-out (bulk unlock), passwords expiring, stale accounts (bulk disable), disabled users, recently created users, password never expires.

**Browse AD** (main menu, plus *AD Users* / *AD Groups*): walks the OU tree like ADUC. OUs and containers come first, then users, groups and computers, with disabled accounts flagged. Type to filter.
- Enter opens a container or object: a user or group opens its normal page.
- A **computer** opens its own page: use it as the toolbox target, show its **LAPS** password (Windows LAPS or legacy), groups, description, move, enable/disable, all properties.
- **Actions for this OU:** new user / group / OU here, move objects to another OU, list everything below here (users, computers, groups or everything), export this level, OU properties (description, accidental-deletion protection, linked GPOs and block-inheritance).

**AD Groups**
- Group page: members (direct or recursive with enabled/last logon), add or remove users/groups/computers, copy members from another group, parent groups, edit description and managed-by.
- Privileged group audit and empty groups.

**Exchange** (on-premises Exchange **or** Exchange Online / Microsoft 365, using the same menus)
- **Connecting:** the toolbox connects the first time you open an Exchange tool. It asks which side you want unless `Exchange.Prefer` is set; you can switch under *Exchange Org*. Only one side is connected at a time.
  - **On-prem:** connects over Kerberos remoting to `http://<server>/PowerShell/`, using a server it finds in AD or `Exchange.Server`. It runs as you, or as the AD credential if you set one (needed when you're running as SYSTEM).
  - **Exchange Online:** uses the ExchangeOnlineManagement module, version 3.7 or later. If that isn't installed, it's downloaded from the PowerShell Gallery into the session folder rather than installed, and deleted on exit. You sign in in the browser, or with a device code when you're in an RMM or SYSTEM shell. Its temp module also goes in the session folder (`-EXOModuleBasePath`). Because PowerShell keeps the module's DLLs locked, the files are removed when that PowerShell window closes.
- **Find mailbox** opens a page for that mailbox:
  - **Mailbox access:** Full Access with or without auto-mapping, Send As (`Add-ADPermission` on-prem, `Add-RecipientPermission` online), Send on Behalf.
  - **Calendar:** grant or change one person or several, the Default level, removals. The calendar folder name is looked up, so non-English mailboxes work.
  - **Room and equipment booking settings:** auto-accept, approval by delegates, conflicts, subject and organizer, recurring meetings, booking window, maximum length, capacity.
  - **Mail settings:** email addresses (add/remove aliases, change the primary address, email address policy), forwarding (internal or external, keep a copy), automatic replies (on, scheduled, off).
  - **Mailbox maintenance:** largest folders, mobile devices (remove the partnership; it doesn't wipe the phone), quota, hide from or show in the GAL, archive, litigation hold, convert to shared/regular/room/equipment, move to another database (on-prem).
  - **Offboard checklist:** convert to shared, hide, automatic reply, Full Access and/or forwarding to the manager or anyone else, remove mobile devices.
  - **Disable mailbox:** on-prem only; you type the alias to confirm.
- **Distribution groups:** members, add/remove/copy members, owners, who can send to the group, external senders on/off, hide from GAL, addresses, delete (members are logged first). **New** creates a distribution group, a mail-enabled security group or a **room list**.
- **Microsoft 365 groups** (online): members, owners (it won't remove the last owner), external senders, hide from GAL, Public/Private.
- **New** shared / room / equipment mailboxes (a new shared mailbox can grant Full Access and Send As straight away), and **Create mailbox for AD user** (on-prem; retries while AD replicates).
- **Reports:** mailboxes a user can access, groups a recipient is in, shared mailboxes with Full Access and Send As, calendar permissions (rooms / shared / one mailbox), forwarding, largest mailboxes.
- **Exchange Org:**
  - **Both sides:** message trace / tracking. Online uses `Get-MessageTraceV2` (falls back to `Get-MessageTrace` on older modules); on-prem uses `Get-MessageTrackingLog` on every transport server.
  - **Online:** quarantine search and release.
  - **On-prem:** queues, databases (size, whitespace, last backup), DAG copy status, server health (maintenance mode, stopped services), certificate expiry, move requests.
- **Linked to the user tools:** a user's page has an *Exchange mailbox* item. New/Clone user offers to create the on-prem mailbox. Disable/offboard user offers the mailbox offboard checklist.

**Domain Join** (offline domain join with `djoin`)
- **Provision blob**: run this on a domain-joined PC. It checks whether the name already exists in AD and offers to reuse the account (the password gets reset), or creates the account in `DomainJoin.DefaultOU` or an OU you pick. It honors the DC you've chosen, copies the blob to the clipboard, and can optionally save it to a file.
- The Provision step prints the blob in short 64-character lines between `----- BEGIN / END ODJ BLOB -----` markers, so the terminal never word-wraps it. Copy from BEGIN to END; line breaks and markers are fine.
- **Apply blob**: run this elevated on the new PC. If there's a valid blob on the clipboard it offers that straight away; otherwise it takes a paste or a file. Before running djoin it **checks the blob is complete**. A copy missing its start, its end, or a few characters in the middle is caught, with a plain message saying which part is missing, and it asks again instead of failing. It then shows the PC name, domain and DC inside the blob, and warns if the PC will be renamed or is a Windows Home edition. If djoin itself fails, it shows djoin's real error. If you choose to reboot, it closes the toolbox, cleans up, then restarts after 15 seconds (`shutdown /a` cancels).
- The blob contains the machine account password. It only touches disk in the session temp folder, is deleted as soon as djoin is done with it, and the clipboard is cleared when you quit.

**Permissions & Access**
- NTFS page for a folder: view entries, see who has access (domain groups expanded to users), check one user's effective access, grant or remove access, browse into subfolders, and scan for broken inheritance.
- Shares on the target: share permissions and NTFS permissions, plus grant/revoke share access.

**File Server**
- **Stale Office lock files (`~$`)**: clears up "locked for editing by <someone who isn't editing it>". Point it at a folder: either a path on the current target (`D:\Shares`) or `\\server\share\folder`, which runs the scan *on* that server. For each lock file it shows the NTFS owner, the name Office wrote inside it, whether the lock or its document is open over SMB and by whom, and whether the document still exists.
  - Statuses: **STALE** (not open and older than N days), **STALE-REUSED** (the document is open now, but the lock is old and names someone else), **Orphan-Recent** (not open but recent; usually a crash), **In use**, and **Renamed (.stale)** leftovers from earlier clean-ups.
  - Choose **Delete ALL stale** or **Pick lock files** from a checklist (in-use files aren't listed). Either way you can delete or rename to `.stale` to keep it reversible. Each file is checked again just before it's touched, and anything opened since the scan is skipped. Every action is logged.
  - Needs admin on the file server, because detecting open files (`Get-SmbOpenFile`) only works there and only elevated.
- Shortcuts to **Open files** and **Shares on target**.

**Local Accounts** (on the target)
- Manage local users: reset password, enable/disable, groups, delete (you type the name to confirm).
- Local Administrators and Remote Desktop Users, any local group, a report of every membership, and creating a local user.

**Network & Sessions** (on the target)
- Mapped drives and printers for **every** profile, read from the registry. This includes users who aren't logged on (their hive is loaded temporarily, and only if you choose to).
- `net use` for your own session.
- Logged-on users, with log off or send a message.
- IP config, port test, DNS lookup, DNS flush, SMB sessions, and open files (with force-close).
- **Wi-Fi** (on the target, or a list or OU of PCs when adding):
  - **Add a network:** WPA2-Personal, WPA2/WPA3 mixed, WPA3-Personal, open, or **WPA2-Enterprise** (PEAP-MSCHAPv2 with the Windows sign-in, optional RADIUS server validation). It can be hidden, auto-connect, and connect now. The profile is added for all users. The password is only in a temp file in `C:\Windows\Temp` for the moment it takes `netsh` to import it.
  - **Nearby networks:** shows signal, security and band. Pick one to add it, with the security type filled in for you.
  - **Saved networks:** connect, details (without the password), auto-connect on/off, remove.
  - Needs a wireless adapter and the WLAN AutoConfig service. The `netsh` output is parsed for English Windows.

**System** (on the target)
- Summary (OS, uptime, pending reboot, hardware, disks), installed software, services (start/stop/restart and startup type), recent errors, reboot history, `gpupdate /force`, `gpresult`, and restart (you type the name to confirm).
- **Schedule shutdown / restart** (from the Datto RMM component): on the target PC, a list of PCs, or every computer in an AD OU. You choose: in N minutes, today at a time, or a specific date and time, in each device's local time. It also takes a warning countdown with a message for logged-on users, and whether to force-close apps. If the warning should start soon, it starts the countdown now. Otherwise it creates a one-time SYSTEM task, *AdminToolbox - Scheduled Shutdown*. That task won't run late if the PC is off at the time, and it deletes itself a day later. Scheduling again replaces the earlier schedule.
- **Show / Cancel scheduled shutdowns** cover both that task and the Datto RMM *Datto - Scheduled Shutdown* task. Cancel also aborts a countdown that's already running.

**Toolbox**
- Set the target computer and its credential, the AD credential and DC, reconnect AD, session info, view the change log, and switch between arrow-key and numbered menus.

Every change is logged with time, tech, machine, object and detail. Anything risky asks for confirmation, and deleting or restarting asks you to type the name.

## Adding your own tool

Add a file to `Tools/` (files load in name order) and commit it. Every launch picks it up. You can test it first in `%APPDATA%\AdminToolbox\Tools\` on your own machine, which loads the same way.

```powershell
function Show-TbBitLockerStatus {
    $rows = Invoke-TbTarget -ScriptBlock {          # runs on the target; must be self-contained
        Get-BitLockerVolume | Select-Object MountPoint, VolumeStatus, ProtectionStatus, EncryptionPercentage
    }
    Show-TbResult -Title "BitLocker on $(Get-TbTargetName)" -InputObject $rows -ExportName 'bitlocker'
}

Register-TbAction -Category 'System' -Name 'BitLocker status' -Description 'Volumes and protection' -Order 70 -Action { Show-TbBitLockerStatus }
```

Building blocks:

| Function | Use |
|---|---|
| `Show-TbMenu -Items -LabelScript [-MultiSelect] [-Header]` | Pick list (with `-MultiSelect`, wrap the call in `@()`) |
| `Read-TbInput`, `Read-TbConfirm`, `Read-TbChoice`, `Read-TbTypedConfirm` | Prompts |
| `Show-TbResult -InputObject [-List]` | Scrolling results with copy/export |
| `Invoke-TbTarget -ScriptBlock -ArgumentList` | Run on the current target (local or WinRM) |
| `Get-TbADParams` | Splat into every AD cmdlet so the chosen DC and credential are used |
| `Find-TbADUser`, `Find-TbADGroup`, `Select-TbADOU` | AD pickers |
| `Write-TbLog -Action -Target -Detail` | Audit log entry |
| `Write-TbOk/Warn/Err/Info`, `Wait-TbKey`, `Write-TbTitle` | Output |

Personal config overrides go in `%APPDATA%\AdminToolbox\config.local.psd1`, using the same layout as the shared config and only the keys you want to change. These are never needed on machines you remote into.

## Layout

```
Launch.ps1                  one-liner target: fetch -> temp -> run -> clean up
Toolbox.cmd                 double-click launcher for the share copy
AdminToolbox.psd1/.psm1     module
config/toolbox.config.psd1  shared settings
Private/Core.ps1            state, config, logging, remoting, AD plumbing, main loop
Private/Tui.ps1             menus, pickers, pager, prompts
Tools/*.ps1                 the tools (one file per category)
```
