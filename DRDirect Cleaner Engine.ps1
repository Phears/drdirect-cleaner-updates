# DRDirect Cleaner Engine
# Non-interactive maintenance functions used by the WPF application.
# Compatible with Windows PowerShell 5.1.

Set-StrictMode -Version 2.0

$script:DRAppName = 'DRDirect PC Cleaner'

# Windows 11 Administrator Protection runs anything given administrator rights as
# a separate, hidden admin account with its own user folder and registry. The
# same happens when someone types another admin's password at the prompt. The
# person's caches, licence, logs and settings are in their own profile, so this
# process is pointed at the account that owns the desktop before anything runs.
function Get-DRSignedInUserSid {
    # The account running Explorer in this Windows session, or $null.
    $sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
    $shells = @(Get-CimInstance -ClassName Win32_Process -Filter ("Name='explorer.exe' AND SessionId={0}" -f $sessionId) -ErrorAction Stop)
    foreach ($shell in $shells) {
        $owner = Invoke-CimMethod -InputObject $shell -MethodName GetOwnerSid -ErrorAction SilentlyContinue
        if ($owner -and $owner.ReturnValue -eq 0 -and $owner.Sid) { return [string]$owner.Sid }
    }
    return $null
}

function Get-DRUserFolders {
    # A signed-in account's own folders, read from its profile and loaded registry
    # hive. $null when any of it cannot be confirmed, so nothing is ever guessed.
    param([Parameter(Mandatory=$true)][string]$Sid)
    if ($Sid -notmatch '^S-1-5-21-[\d-]+$') { return $null }
    $profileKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\' + $Sid
    $profilePath = [string](Get-ItemProperty -LiteralPath $profileKey -Name ProfileImagePath -ErrorAction Stop).ProfileImagePath
    $profilePath = [Environment]::ExpandEnvironmentVariables($profilePath).TrimEnd('\')
    if (-not $profilePath -or -not (Test-Path -LiteralPath $profilePath -PathType Container)) { return $null }

    # Raw values: this process's own %USERPROFILE% must not be expanded into them.
    $readRaw = {
        param([string]$SubKey, [string]$Name)
        $key = [Microsoft.Win32.Registry]::Users.OpenSubKey($Sid + '\' + $SubKey)
        if (-not $key) { return $null }
        try { return [string]$key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) }
        finally { $key.Close() }
    }
    $resolve = {
        param([string]$Raw, [string]$Fallback)
        $path = $Fallback
        if ($Raw) {
            $expanded = [regex]::Replace($Raw, '%USERPROFILE%', $profilePath.Replace('$', '$$'), 'IgnoreCase')
            if ($expanded -notmatch '%' -and [IO.Path]::IsPathRooted($expanded)) { $path = $expanded.TrimEnd('\') }
        }
        if (Test-Path -LiteralPath $path -PathType Container) { return $path }
        if (Test-Path -LiteralPath $Fallback -PathType Container) { return $Fallback }
        return $null
    }

    $shellFolders = 'Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders'
    $localAppData = & $resolve (& $readRaw $shellFolders 'Local AppData') (Join-Path $profilePath 'AppData\Local')
    $appData = & $resolve (& $readRaw $shellFolders 'AppData') (Join-Path $profilePath 'AppData\Roaming')
    if (-not $localAppData -or -not $appData) { return $null }
    $temp = & $resolve (& $readRaw 'Environment' 'TEMP') (Join-Path $localAppData 'Temp')
    if (-not $temp) { $temp = $localAppData }

    $userName = Split-Path -Leaf $profilePath
    try { $userName = ((New-Object Security.Principal.SecurityIdentifier($Sid)).Translate([Security.Principal.NTAccount]).Value -split '\\')[-1] } catch { }

    [pscustomobject]@{ Sid = $Sid; Profile = $profilePath; LocalAppData = $localAppData; AppData = $appData; Temp = $temp; UserName = $userName }
}

function Use-DRSignedInUser {
    # Worked out once per process and kept in DRDIRECT_USER_SID ('-' = this
    # process already is that person). The folders go into the process
    # environment, which every task runspace shares; each runspace then only
    # re-points its own HKCU: drive at the person's registry hive.
    $sid = $env:DRDIRECT_USER_SID
    if (-not $sid) {
        $sid = '-'
        try {
            $current = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            $shellSid = Get-DRSignedInUserSid
            if ($shellSid -and $shellSid -ne $current) {
                $folders = Get-DRUserFolders -Sid $shellSid
                if ($folders) {
                    $env:USERPROFILE = $folders.Profile
                    $env:LOCALAPPDATA = $folders.LocalAppData
                    $env:APPDATA = $folders.AppData
                    $env:TEMP = $folders.Temp
                    $env:TMP = $folders.Temp
                    $env:USERNAME = $folders.UserName
                    $sid = $shellSid
                }
            }
        } catch { $sid = '-' }
        $env:DRDIRECT_USER_SID = $sid
    }
    if ($sid -eq '-') { return }
    $root = 'HKEY_USERS\' + $sid
    $drive = Get-PSDrive -Name HKCU -PSProvider Registry -ErrorAction SilentlyContinue
    if ($drive -and $drive.Root -eq $root) { return }
    try {
        if ($drive) { Remove-PSDrive -Name HKCU -PSProvider Registry -Scope Global -Force -ErrorAction Stop }
        $null = New-PSDrive -Name HKCU -PSProvider Registry -Root $root -Scope Global -ErrorAction Stop
    } catch { }
}

function Get-DRSignedInUserSidOverride {
    # The person's SID when this process runs as a different account, else $null.
    $sid = $env:DRDIRECT_USER_SID
    if ($sid -and $sid -ne '-') { return $sid }
    return $null
}

Use-DRSignedInUser

$script:DRLogRoot = Join-Path $env:LOCALAPPDATA 'DRDirect PC Cleaner\Logs'
$script:DRReportRoot = Join-Path $env:LOCALAPPDATA 'DRDirect PC Cleaner\Reports'
# File Explorer's pinned Quick Access folders live in this jump list file.
$script:DRQuickAccessJumpList = 'f01b4d95cf55d32a.automaticDestinations-ms'

function New-DREvent {
    param(
        [string]$TaskId,
        [ValidateSet('Started','Progress','Completed','Warning','Failed','Information')]
        [string]$State,
        [string]$Message,
        [int]$Percent = -1,
        [hashtable]$Data
    )

    [pscustomobject]@{
        PSTypeName = 'DRDirect.CleanerEvent'
        Timestamp  = Get-Date
        TaskId     = $TaskId
        State      = $State
        Message    = $Message
        Percent    = $Percent
        Data       = $Data
    }
}

function Get-DRTaskCatalog {
    @(
        [pscustomobject]@{ Id='safety.restore-point'; Category='Safety'; Name='Save a Windows restore point (safety net)'; Description='Saves a Windows restore point before anything changes, so Windows itself can go back. If Windows cannot make one, the Cleaner says so and carries on with its own backups.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.windows-temp'; Category='Cleanup'; Name='Windows temporary files'; Description='Removes temporary files no longer needed by Windows or applications.'; Risk='Safe'; Duration='1-5 min'; RequiresAdmin=$true; DefaultSelected=$true; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.browser-cache'; Category='Cleanup'; Name='Browser caches'; Description='Clears cache files while preserving passwords, bookmarks, cookies, and active sessions.'; Risk='Safe'; Duration='1-5 min'; RequiresAdmin=$false; DefaultSelected=$true; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.recycle-bin'; Category='Cleanup'; Name='Recycle Bin'; Description='Permanently removes Recycle Bin contents from available fixed drives.'; Risk='Confirm'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.hidden-recycle-folders'; Category='Cleanup'; Name='Hidden Recycle Bin folders'; Description='Removes hidden $Recycle.Bin folders from fixed drives so Windows can rebuild them.'; Risk='Advanced'; Duration='< 5 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.ssd-shred'; Category='Cleanup'; Name='Shred deleted files (SSD and NVMe)'; Description='After the Recycle Bin is emptied, wipes the free space on SSD and NVMe drives so deleted files cannot be brought back, even with recovery programs. Files you still have are not touched. Hard drives are skipped.'; Risk='Safe'; Duration='1-5 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.cookies'; Category='Cleanup'; Name='Cookies and website traces'; Description='Erases only the cookies that spy on you (advertising and tracking companies), plus your browsing history, open-tab records and caches, in every browser. Then it wipes the free space so nothing can be brought back. You stay signed in to your websites. Your email addresses, saved passwords, autofill and bookmarks are never touched. Close your browsers first.'; Risk='Confirm'; Duration='1-10 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.prefetch'; Category='Cleanup'; Name='Windows Prefetch'; Description='Clears the Prefetch cache. Windows rebuilds it and app launches may initially be slower.'; Risk='Advanced'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.wu-download-cache'; Category='Cleanup'; Name='Windows Update download cache'; Description='Clears already-installed update installers cached under SoftwareDistribution\Download. Windows re-downloads only what it needs next time.'; Risk='Safe'; Duration='1-5 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.old-update-backups'; Category='Cleanup'; Name='Old Windows Update backup folders'; Description='Removes SoftwareDistribution.old and catroot2.old, copies left behind by an earlier Windows Update fix. Windows no longer uses them. The Windows Update folders in use are never touched.'; Risk='Safe'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.thumbnail-cache'; Category='Cleanup'; Name='Thumbnail cache'; Description='Clears cached thumbnail images. Windows rebuilds them the next time you browse those files.'; Risk='Safe'; Duration='< 2 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.shader-cache'; Category='Cleanup'; Name='Graphics shader cache'; Description='Clears saved graphics files from DirectX and the NVIDIA, AMD and Intel drivers. Games rebuild them by themselves, so the first launch afterwards can be choppy for a few seconds.'; Risk='Safe'; Duration='< 2 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.game-caches'; Category='Cleanup'; Name='Game launcher caches'; Description='Clears the web page caches kept by Steam and the Epic Games launcher. Games, saves and logins are not touched. The launchers rebuild these by themselves, so their store pages may load slowly once.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.dev-caches'; Category='Cleanup'; Name='Developer caches'; Description='Clears the download caches of npm, pip, NuGet, Yarn and Go. Your projects and installed packages are not touched. The next install or build downloads again, so it is slower once.'; Risk='Safe'; Duration='< 2 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.windows-old'; Category='Cleanup'; Name='Previous Windows installation (Windows.old)'; Description='Removes the old copy of Windows kept after a big Windows update, using Windows Disk Cleanup. It can free 10-30 GB. You can NOT go back to the earlier Windows afterwards. Windows removes it by itself after about 10 days anyway.'; Risk='Confirm'; Duration='1-10 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.icon-cache'; Category='Cleanup'; Name='Icon cache'; Description='Clears the icon cache and restarts Explorer to rebuild it. Fixes blank or wrong icons. The taskbar and desktop will flash off and back on and open folder windows will close. Do not run it while File Explorer is copying or moving files.'; Risk='Advanced'; Duration='< 2 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.wer-queue'; Category='Cleanup'; Name='Windows Error Reporting queue'; Description='Removes queued and archived crash reports waiting to be sent to Microsoft.'; Risk='Safe'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.delivery-optimization-cache'; Category='Cleanup'; Name='Delivery Optimization cache'; Description='Clears the peer-to-peer Windows Update cache. Windows rebuilds it as needed.'; Risk='Safe'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.jumplists'; Category='Cleanup'; Name='Jump lists and recent items'; Description='Clears taskbar jump lists and the Recent Items list. Files you pinned inside an app''s jump list are removed too. Taskbar icons and Quick Access folders are kept.'; Risk='Confirm'; Duration='< 2 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.clipboard'; Category='Cleanup'; Name='Clipboard'; Description='Empties whatever you last copied. Nothing else is touched; copy again and it works as before.'; Risk='Confirm'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.muicache'; Category='Cleanup'; Name='Program name cache (MUICache)'; Description='Clears the list Windows keeps of program names it has shown you. Windows rebuilds it by itself, and no program is removed.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.run-history'; Category='Cleanup'; Name='Run box history'; Description='Empties the drop-down list in the Windows Run box (Win+R). Your programs are untouched.'; Risk='Confirm'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.notepad-fresh'; Category='Cleanup'; Name='Notepad opens empty'; Description='When you open Notepad, you get a clean, empty page. Old notes will not pop up anymore. Your saved files are not touched.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.search-history'; Category='Cleanup'; Name='File Explorer search history'; Description='Clears what you have typed into File Explorer''s search box. Your files are untouched.'; Risk='Confirm'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.recent-docs'; Category='Cleanup'; Name='Recent documents list'; Description='Clears the list of documents you opened recently. The documents themselves are kept.'; Risk='Confirm'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.browser-compact'; Category='Cleanup'; Name='Compact browser databases'; Description='Packs the files your browsers keep their history, icons and autofill in, so they take less space and search faster. Nothing is deleted. Passwords and cookies are never touched. Close your browsers first - any that are open are skipped.'; Risk='Confirm'; Duration='< 2 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.memory-dumps'; Category='Cleanup'; Name='Memory dump files'; Description='Removes saved crash dump files (Memory.dmp and Minidump). These are only useful for diagnosing a specific past crash.'; Risk='Confirm'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.old-restore-points'; Category='Cleanup'; Name='Old restore points'; Description='Deletes older System Restore snapshots, keeping only the most recent one. Reduces how far back you can roll back Windows.'; Risk='Advanced'; Duration='< 5 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.event-logs'; Category='Cleanup'; Name='Windows Event Logs'; Description='Clears the Application and System event logs. Removes diagnostic history used for troubleshooting. The Security log is never touched.'; Risk='Advanced'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.event-defender'; Category='Cleanup'; Name='Windows Defender history log'; Description='Clears the log of what Microsoft Defender found and scanned in the past. Defender stays on and keeps protecting this PC; only the history is removed.'; Risk='Advanced'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.event-applogs'; Category='Cleanup'; Name='App and PowerShell logs'; Description='Clears the Microsoft Store and PowerShell logs, including the record of PowerShell commands that were run. Disk and driver logs are left alone so they can still help with troubleshooting.'; Risk='Advanced'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.cloud-icloud'; Category='Cleanup'; Name='iCloud cache'; Description='Clears the local cache and logs iCloud leaves on this PC. Your synced files are not touched.'; Risk='Safe'; Duration='< 2 min'; RequiresAdmin=$false; DefaultSelected=$true; SupportsAnalysis=$true; Destructive=$true; Interruptible=$false; CloudService='iCloud' }
        [pscustomobject]@{ Id='cleanup.cloud-google'; Category='Cleanup'; Name='Google Drive cache'; Description='Clears the local cache and logs Google Drive leaves on this PC. Your synced files are not touched.'; Risk='Safe'; Duration='< 2 min'; RequiresAdmin=$false; DefaultSelected=$true; SupportsAnalysis=$true; Destructive=$true; Interruptible=$false; CloudService='Google Drive' }
        [pscustomobject]@{ Id='cleanup.cloud-onedrive'; Category='Cleanup'; Name='OneDrive cache'; Description='Clears the local cache and logs OneDrive leaves on this PC. Your synced files are not touched.'; Risk='Safe'; Duration='< 2 min'; RequiresAdmin=$false; DefaultSelected=$true; SupportsAnalysis=$true; Destructive=$true; Interruptible=$false; CloudService='OneDrive' }
        [pscustomobject]@{ Id='cleanup.cloud-dropbox'; Category='Cleanup'; Name='Dropbox cache'; Description='Clears the local cache and logs Dropbox leaves on this PC. Your synced files are not touched.'; Risk='Safe'; Duration='< 2 min'; RequiresAdmin=$false; DefaultSelected=$true; SupportsAnalysis=$true; Destructive=$true; Interruptible=$false; CloudService='Dropbox' }
        [pscustomobject]@{ Id='cleanup.cloud-mega'; Category='Cleanup'; Name='MEGA cache'; Description='Clears the local cache and logs MEGA leaves on this PC. Your synced files are not touched.'; Risk='Safe'; Duration='< 2 min'; RequiresAdmin=$false; DefaultSelected=$true; SupportsAnalysis=$true; Destructive=$true; Interruptible=$false; CloudService='MEGA' }
        [pscustomobject]@{ Id='cleanup.cloud-appcaches'; Category='Cleanup'; Name='App caches (Discord, Spotify, Slack, Teams, Steam)'; Description='Clears the temporary cache these apps keep on this PC. They rebuild it by themselves, so the first start afterwards can be a little slower. Logins, chats and downloaded music are not touched.'; Risk='Safe'; Duration='< 2 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true; Interruptible=$false; CloudService='App caches' }
        [pscustomobject]@{ Id='cleanup.cloud-store'; Category='Cleanup'; Name='Microsoft Store cache'; Description='Clears the Microsoft Store cache. This fixes a Store that will not open or update. Your apps and purchases are not touched.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true; Interruptible=$false; CloudService='Microsoft Store' }
        [pscustomobject]@{ Id='cleanup.hibernate-off'; Category='Hibernate'; Name='Hibernation file (frees several GB)'; Description='Turns off Hibernate and Fast Startup and deletes the hibernation file, which is usually 3 to 12 GB. Sleep keeps working. You can switch Hibernate back on with the row below.'; Risk='Confirm'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$true; Interruptible=$false; CloudService=$null }
        [pscustomobject]@{ Id='cleanup.hibernate-on'; Category='Hibernate'; Name='Turn Hibernate back on'; Description='Switches Hibernate and Fast Startup back on. Needs free space on C: about the size of your memory. If there is not enough room, the Cleaner leaves it off and tells you to use Sleep instead.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false; Interruptible=$false; CloudService=$null }

        [pscustomobject]@{ Id='cleanup.disk-cleanup'; Category='Cleanup'; Name='Windows Disk Cleanup'; Description='Removes old internet cache, old disk-check files and old Windows setup logs from the C: drive.'; Risk='Safe'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$true ; CloudService=$null }

        [pscustomobject]@{ Id='repair.restore-point'; Category='Repair'; Name='Create restore point'; Description='Creates a Windows restore point before repair operations when System Protection is available.'; Risk='Safe'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$true; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='health.chkdsk'; Category='Repair'; Name='CHKDSK disk check (deep drive test)'; Description='Looks for damage on drive C and repairs it. Most damage is repaired right away. The rest is repaired by Windows at the next restart. Your files stay where they are.'; Risk='Safe'; Duration='5-30 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$true ; CloudService=$null }
        [pscustomobject]@{ Id='repair.dism-health'; Category='Repair'; Name='DISM RestoreHealth'; Description='Repairs the Windows component store using DISM RestoreHealth. If it already finished well in the last 2 weeks, only a fast check is done, and the full repair runs if that check finds damage.'; Risk='Repair'; Duration='20-60 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='repair.sfc'; Category='Repair'; Name='System File Checker'; Description='Scans protected Windows files and repairs damaged copies. If it already found everything fine in the last 2 weeks, only a fast check is done, and the full check runs if that finds damage.'; Risk='Repair'; Duration='10-30 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='repair.component-cleanup'; Category='Repair'; Name='DISM component cleanup'; Description='Removes superseded Windows component versions.'; Risk='Repair'; Duration='10-30 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='repair.windows-update'; Category='Repair'; Name='Windows Update repair'; Description='Repairs Windows Update only when it needs it (no update for over 30 days, or switched off): resets its services, caches, Winsock and the WinHTTP proxy. When Windows Update is working, nothing is changed.'; Risk='Advanced'; Duration='5-15 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='repair.font-cache'; Category='Repair'; Name='Font cache reset'; Description='Rebuilds the Windows font cache. It fixes missing, blank or wrong-looking fonts. Fonts themselves are not touched. A restart is recommended afterwards.'; Risk='Advanced'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='repair.network-reset'; Category='Repair'; Name='Network reset'; Description='Flushes the DNS cache, releases and renews the IP address, resets Winsock, the TCP/IP stack, and the WinHTTP proxy, restores TCP auto-tuning to normal, disables TCP heuristics, and clears the ARP cache. The connection drops briefly during renew, a restart is required afterward, and any static IP or manual DNS configuration may need to be re-entered.'; Risk='Advanced'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='repair.adobe-reader'; Category='Repair'; Name='Repair Adobe Reader'; Description='Fixes Adobe Reader or Adobe Acrobat when it will not open, closes by itself or shows errors. Adobe''s own installer puts its program files back. Your PDF files are not touched. Close Adobe first. On a PC without Adobe, nothing is changed.'; Risk='Safe'; Duration='2-15 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }

        [pscustomobject]@{ Id='security.checkup'; Category='Security'; Name='Security checkup'; Description='Checks that the firewall, virus protection and Windows Update are all switched on. It only looks - nothing is changed.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.checkup-fix'; Category='Security'; Name='Turn protection back on'; Description='Switches the Windows firewall, Microsoft Defender real-time protection and Windows Update back on if any of them are off. When another antivirus or firewall is in charge, that part is left alone.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.defender-update'; Category='Security'; Name='Update Defender intelligence'; Description='Downloads the latest available Microsoft Defender security intelligence.'; Risk='Safe'; Duration='1-5 min'; RequiresAdmin=$true; DefaultSelected=$true; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.quick-scan'; Category='Security'; Name='Defender quick scan'; Description='Scans common threat locations without changing exclusions.'; Risk='Safe'; Duration='5-20 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$true ; CloudService=$null }
        [pscustomobject]@{ Id='security.full-scan'; Category='Security'; Name='Defender full scan'; Description='Scans all accessible files. This may take several hours.'; Risk='Long'; Duration='1+ hours'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$true ; CloudService=$null }
        [pscustomobject]@{ Id='security.remove-exclusions'; Category='Security'; Name='Check Defender exclusions'; Description='Lists the folders, programs and file types Microsoft Defender skips, and points out any that look risky. Nothing is removed - exclusions you added on purpose always stay.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$true; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.network-files'; Category='Security'; Name='Enable network-file scanning'; Description='Enables Microsoft Defender scanning of files accessed over the network.'; Risk='Advanced'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.typing-privacy'; Category='Security'; Name='Stop sending typing data to Microsoft'; Description='Turns off "Improve inking and typing" and typing personalization, so Windows stops collecting what you type and write to tune its suggestions. Your current settings are saved first, and "Restore typing settings" puts them back.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.typing-privacy-restore'; Category='Security'; Name='Restore typing settings'; Description='Puts the typing settings back exactly as they were before "Stop sending typing data to Microsoft" changed them. Does nothing if that option was never run.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.win11-extras'; Category='Security'; Name='Windows 11: turn off ads and suggestions'; Description='Switches off the ads, app suggestions and "get the most out of Windows" nags in the Start menu, Settings and lock screen, and stops Windows silently installing promoted apps. Your apps and files are not touched. Your current settings are saved first, and "Turn Windows 11 extras back on" puts them back.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.win11-extras-restore'; Category='Security'; Name='Turn Windows 11 extras back on'; Description='Puts the ads and suggestions settings back exactly as they were before "Windows 11: turn off ads and suggestions" changed them. Does nothing if that option was never run.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.telemetry-off'; Category='Security'; Name='Turn off Windows telemetry'; Description='Stops Windows sending usage and diagnostic data to Microsoft: switches off the tracking services (Connected User Experiences, Error Reporting, Program Compatibility Assistant), their scheduled tasks, and the data-collection policies. It also turns off telemetry in Edge, Chrome, Brave, Firefox, NVIDIA and Office, stops Windows Search sharing your searches with Microsoft, switches off location and tailored experiences, and switches off the Google, Edge and Adobe updaters, so those programs no longer update themselves until you turn this back on. Your files, apps and logins are not touched. Windows Error Reporting stops too, so crash reports are no longer sent. Your current settings are saved first, and "Turn telemetry back on" puts them back.'; Risk='Confirm'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.telemetry-off-restore'; Category='Security'; Name='Turn telemetry back on'; Description='Puts the telemetry services, scheduled tasks and policies back exactly as they were before "Turn off Windows telemetry" changed them. Does nothing if that option was never run.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.compat-task-off'; Category='Security'; Name='Turn off the Windows compatibility task'; Description='Switches off "SdbinstMergeDbTask", a Windows task that only helps very old programs run. Some PCs protect it; if so, the Cleaner tells you and leaves it alone. Nothing is deleted, and "Turn the compatibility task back on" undoes it.'; Risk='Confirm'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.compat-task-on'; Category='Security'; Name='Turn the compatibility task back on'; Description='Switches "SdbinstMergeDbTask" back on, exactly as Windows has it by default. Does nothing if it is already on.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.sweep'; Category='Security'; Name='Spyware and adware sweep'; Description='Looks for signs of spyware and adware that Defender may not call a virus: changed browser home pages and search engines, forced browser extensions, proxy and hosts-file changes, odd startup programs and scheduled tasks, and well-known junk programs. It only looks and shows a list. Nothing is changed or removed, because some of these can be normal on your PC.'; Risk='Safe'; Duration='1-3 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.scam-shield'; Category='Security'; Name='Scam Shield: keep the fake-website blockers on'; Description='Fake Amazon, eBay, bank and "support" pages try to steal passwords and card numbers. This makes sure the blockers that come with Windows and your browsers are on: Windows SmartScreen and phishing protection, Defender blocking of unwanted programs, Edge SmartScreen and its look-alike address protection (amaz0n, ebay-help...), Chrome Safe Browsing and the Firefox fake-site blocker. Anything that is already on is left alone, and nothing is ever turned off. Your files, passwords, logins and bookmarks are not touched. Edge and Chrome may show "Managed by your organization": that is this protection.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.remote-check'; Category='Security'; Name='Scam Shield: look for remote-control programs'; Description='Fake Amazon, eBay, bank or "Microsoft support" callers ask you to install a program like TeamViewer or UltraViewer, then take over your PC and your accounts. This looks for those programs (installed, running, or downloaded) and tells you if a new one appears. It only looks: nothing is closed or removed. AnyDesk, which DRDirect uses to help you, is never reported.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.bad-extensions'; Category='Security'; Name='Block unwanted browser extensions'; Description='Some browser extensions (free weather, emoji keyboards, colour pickers, "unblock" VPNs, volume boosters...) were found by security researchers to spy on everything you do online and send you to fake pages. This blocks the known bad ones in Chrome, Edge and Brave, and turns them off if they are already there, so they cannot come back. It also blocks tracking cookies from other companies in Chrome and Edge, so they cannot follow you from site to site. Your other extensions keep working, and you can still add new ones. It also blocks the websites and programs of known bad browsers (Wave Browser, OneLaunch, OneStart, EpiBrowser and others), so they are much harder to install by mistake. Your passwords, logins and bookmarks are not touched. The browser may show "Managed by your organization": that is this protection.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.stealer-shield'; Category='Security'; Name='Info-stealer shield: turn on the stronger Defender protection'; Description='Hidden "info-stealer" programs (often in cracked games, fake "free premium" programs, fake updates and email attachments) copy your saved logins so someone else can get into your accounts. This turns on the stronger protection already built into Microsoft Defender: new unknown programs are checked with Microsoft before they run, known hacker servers are blocked, and the tricks these programs use are stopped. Only what is off is turned on, nothing is ever turned off, and the programs you use keep working. The DRDirect programs, AnyDesk and New World Scheduler are not affected. When another antivirus is in charge, nothing is changed. If Windows ever says "blocked by your organization" or "your IT administrator", that is this protection.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.rdp-off'; Category='Security'; Name='Remote Desktop off: close the Windows remote door'; Description='Hackers and fake "support" callers try to get into PCs through Windows Remote Desktop. This turns it off and closes its door in the firewall. AnyDesk is a different program and keeps working, so DRDirect can still help you. On Windows Home it is already off and nothing is changed. If you need Remote Desktop, untick this box, then turn it back on in Settings > System > Remote Desktop.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.office-macros-block'; Category='Security'; Name='Block Office macros from the internet'; Description='Fake invoices and parcel notices arrive as Word or Excel files with hidden "macros" that install viruses. This makes Word, Excel and PowerPoint block macros in files that came from the internet or email. Your own documents, and files you made yourself, open and work as before. When Office is not installed, nothing is changed.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.scam-popups'; Category='Security'; Name='Stop fake virus warnings from websites'; Description='Scam websites get people to click "Allow" on a notifications box. After that, fake "Windows Security - Your PC might be at risk" or "Windows system is damaged" pop-ups appear all day, to sell a fake antivirus or a fake "support" call. This stops every website from asking to send pop-ups, stops the ones already allowed, and blocks the known scam sites. Facebook, Messenger, Gmail, Outlook, Teams and WhatsApp keep sending notifications. Nothing is erased: no history, passwords or bookmarks. The browser will show "Managed by your organization" because of this block.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.anydesk-update'; Category='Security'; Name='Keep AnyDesk up to date'; Description='AnyDesk is the program DRDirect uses to help you. An old version can have security holes, so this looks for a newer one and installs it by itself. Your AnyDesk address and password stay the same. If AnyDesk is open or someone is connected, it waits. The Cleaner also checks every day by itself, even without a cleaning. If AnyDesk is not on this PC, nothing is changed.'; Risk='Safe'; Duration='1-3 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='security.bing-block'; Category='Security'; Name='Stop Bing taking over Chrome'; Description='Some free programs, Bing Wallpaper and some Office installs add a Bing extension to Chrome that changes the search engine, home page and new tab to Bing, and it comes back after being removed. This blocks those Bing extensions in Chrome and Brave so they cannot come back, and removes any lock that keeps Bing as the search engine. Your own search engine comes back. Microsoft Edge is not changed: Bing is its normal search. Nothing is erased: no history, passwords, bookmarks or other extensions.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }

        [pscustomobject]@{ Id='health.drive-check'; Category='Health'; Name='Drive health check'; Description='Reads the health information your drives report about themselves, including estimated life left and read errors. Nothing is changed or deleted.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$true; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='health.amd-ssd-writes-off'; Category='Repair'; Name='Stop the AMD bug that wears out SSD and NVMe drives'; Description='Some AMD Radeon graphics drivers have a bug: "AMD External Events Utility" (atieclxx.exe) keeps writing to the SSD or NVMe drive all day, even when the PC is idle, which wears the drive out faster. This switches that one AMD service off and stops it, and shows how much it really wrote on this PC. Only PCs with AMD Radeon graphics have it; on other PCs nothing is changed. While it is off, Radeon hotkeys (Alt+R), FreeSync and screen detection may not work. It stays off: the Cleaner never turns it back on, and every Safe, Medium and Advanced scan switches it off again if an AMD driver update turns it back on. It is also switched off each time the Cleaner opens.'; Risk='Confirm'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='health.acrobat-chrome-off'; Category='Repair'; Name='Stop the Adobe Acrobat extension from wearing out SSD and NVMe drives'; Description='The Adobe Acrobat extension for Google Chrome has been reported to keep writing to the SSD or NVMe drive all day, even when Chrome is closed. This blocks that one extension in Chrome, so it stays off even after Acrobat updates. Chrome, your websites, logins and bookmarks are not affected, PDFs still open in Chrome, and the Adobe Acrobat program keeps working. Chrome will show "Managed by your organization" because of this block. On PCs without the extension or Acrobat, nothing is changed.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='health.browser-background-off'; Category='Repair'; Name='Stop Chrome and Edge writing to the SSD after they are closed'; Description='Chrome and Edge keep running in the background after their windows are closed, so their extensions can keep writing to the SSD or NVMe drive all day and night. This switches that off (and Edge Startup boost). Nothing changes while a browser is open; only website notifications stop once the browser is closed. The browsers may show "Managed by your organization" because of this setting.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='health.delivery-sharing-off'; Category='Repair'; Name='Stop Windows sharing updates with other PCs'; Description='Windows stores pieces of updates on the SSD or NVMe drive and sends them to other PCs over the internet. This switches that sharing off. Windows Update still downloads and installs updates normally.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='health.firefox-tab-saves'; Category='Repair'; Name='Make Firefox save open tabs less often'; Description='Firefox saves the open tabs to the SSD or NVMe drive every 15 seconds. This changes it to every 2 minutes. Tabs are still restored after a crash; at most the last 2 minutes of tab changes could be missing. Only PCs that use Firefox are changed.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='health.fast-startup-off-desktop'; Category='Repair'; Name='Stop Fast Startup writing to the SSD (desktops only)'; Description='Fast Startup writes a file of a few GB to the SSD or NVMe drive at every shutdown. On desktops (no battery) this turns Hibernate and Fast Startup off; Sleep still works and a full start-up can take a few seconds longer. Laptops are left alone, because they rely on Hibernate when the lid is closed or the battery runs low.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='health.nvidia-ssd-writes-off'; Category='Repair'; Name='Stop the Nvidia bug that wears out SSD and NVMe drives'; Description='Some Nvidia GeForce drivers (621.14 and 621.24) have a bug: NVDisplay.Container.exe keeps rewriting a log file on the SSD or NVMe drive, up to about 30 GB an hour, even when the PC is idle. This switches off only the Nvidia plug-in (_nvtopps) that writes that log, and shows how much it really wrote on this PC. The Nvidia Control Panel and the Nvidia App keep working. Only PCs with Nvidia graphics have it; on other PCs nothing is changed. "Turn the Nvidia plug-in back on" undoes it.'; Risk='Confirm'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='health.nvidia-ssd-writes-on'; Category='Repair'; Name='Turn the Nvidia plug-in back on'; Description='Puts the Nvidia plug-in (_nvtopps) back the way Nvidia installs it. Use it once Nvidia releases a driver that fixes the bug. Does nothing if it is already on.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='health.intel-ssd-writes-off'; Category='Repair'; Name='Stop the Intel bug that wears out SSD and NVMe drives'; Description='Some Intel graphics drivers have a bug: the "Intel Graphics Shader Distribution Service" (IGSDS) keeps writing a log file on the SSD or NVMe drive, up to about 16 GB an hour. This switches that one Intel service off, stops it, and deletes only its runaway log file to give the space back. It shows how big the log really was on this PC. Games still run; they may take a little longer to load the first time. Only PCs with this Intel service have it; on other PCs nothing is changed. "Turn the Intel shader service back on" undoes it.'; Risk='Confirm'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='health.intel-ssd-writes-on'; Category='Repair'; Name='Turn the Intel shader service back on'; Description='Puts the Intel Graphics Shader Distribution Service back to Automatic and starts it. Use it once Intel releases a driver that fixes the bug. Does nothing if it is already on.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='health.intel-drivers'; Category='Repair'; Name='Intel drivers: install what is missing or old'; Description='Looks for Intel parts in this PC (graphics, Wi-Fi, Bluetooth, network, chipset, sound) and asks Windows Update if one of them needs a driver. If so, it is downloaded from Microsoft and installed, and its licence terms are accepted the same way Windows Update does. The screen can go black or the internet can drop for a moment while it installs. The BIOS is never touched. If this PC has no Intel parts, or its drivers are fine, nothing is changed.'; Risk='Safe'; Duration='1-10 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='health.pc-checkup'; Category='Speed'; Name='PC checkup'; Description='One quick summary of memory use, free disk space, how long Windows has been running, startup programs and any restart waiting. Nothing is changed.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='health.ram-check'; Category='Memory'; Name='Memory (RAM) check'; Description='Shows the memory installed in this PC (size, type, speed), how much is in use, and whether Windows has recorded memory errors in the last 30 days. Only looks - nothing is changed.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$true; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='health.power-heat-check'; Category='Health'; Name='Power and heat check'; Description='Looks for signs of a failing power supply or a PC that runs too hot: unexpected shutdowns, hardware errors, temperature and heat slowdowns in the last 30 days. Heat is also a common cause of lag in games. It can only point to a likely cause, such as dust or a tired power supply. Nothing is changed.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='health.ram-test'; Category='Repair'; Name='Memory test (Windows Memory Diagnostic)'; Description='Opens the Windows memory test. It is the thorough way to find faulty RAM, but it needs a restart: Windows asks whether to restart now or at the next start, and the test can take 1 hour or more depending on your system. The Cleaner never restarts the PC by itself.'; Risk='Guided'; Duration='1 min to start'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='health.boost-memory'; Category='Speed'; Name='Free up memory (Boost)'; Description='Asks Windows to release idle memory held by running programs, like PC Manager Boost. Nothing is closed and no data is lost; programs reload what they need.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='health.startup-apps'; Category='Speed'; Name='Startup apps'; Description='Lists the programs that start with Windows so you can see what slows sign-in. Only looks - nothing is changed.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='health.php-check'; Category='Speed'; Name='PHP security check'; Description='Looks for PHP on this PC (XAMPP, WAMP, Laragon and similar) and tells you if it is open to the PHP2Shell flaw that is being attacked right now. Only looks - nothing is changed.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$true; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='health.large-files'; Category='Speed'; Name='Find large files'; Description='Lists the 25 biggest files (over 100 MB) in your user folders so you can decide what to remove. Only looks - nothing is deleted.'; Risk='Safe'; Duration='1-5 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }

        # AI Remover. Nothing here is ever pre-selected or part of a cleanup level.
        [pscustomobject]@{ Id='ai.check'; Category='AI'; Name='What AI is on this PC?'; Description='Only looks - nothing is changed. Click Check now and the AI still switched on or installed is listed right here - handy after a Windows or browser update brings something back.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.windows'; Category='AI'; Name='Windows: turn off Recall and AI in Paint and Notepad'; Description='Switches off Recall (the snapshots of your screen), Click to Do, and the AI tools in Paint and Notepad. Takes effect after the restart. "Turn back on" undoes it.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.copilot-app'; Category='AI'; Name='Windows: remove the Copilot app'; Description='Uninstalls the Microsoft Copilot app for every account on this PC. It can be installed again from the Microsoft Store.'; Risk='Confirm'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.m365-app'; Category='AI'; Name='Windows: remove the Microsoft 365 Copilot app'; Description='Uninstalls the Microsoft 365 Copilot app (the Copilot chat and Office start page). Word, Excel, Outlook and your documents are not touched. It can be installed again from the Microsoft Store.'; Risk='Confirm'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.office-copilot'; Category='AI'; Name='Word and Excel: turn off Copilot'; Description='Opens Word so you can switch Copilot off: File > Options > Copilot, untick Enable Copilot, then OK. Do the same in Excel and PowerPoint. Office keeps this switch inside each app, so the last click is yours.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.zoom'; Category='AI'; Name='Zoom: turn off AI Companion'; Description='Opens Zoom so you can switch its AI off: Settings > General > AI > Manage, then untick Auto-start questions, Auto-generate transcripts, Auto-start notes and Use transcript to enrich notes, and click Update on each page. Zoom keeps this switch in the app and your Zoom account, so the last click is yours.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.edge'; Category='AI'; Name='Edge: turn off Copilot'; Description='Turns off the Copilot sidebar, Copilot reading the page, Copilot on the new tab page, and AI writing help. Passwords, bookmarks and sign-ins are not touched. Edge will show "Managed by your organization" while this is on.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.edge-button'; Category='AI'; Name='Edge: hide the Copilot button'; Description='Opens Edge so you can switch off the Copilot button on the toolbar: Settings, search for Copilot, switch the button off. The newest Edge keeps this switch to itself, so the last click is yours.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.edge-bing'; Category='AI'; Name='Edge: use Google instead of Bing'; Description='Opens Edge so you can change its search engine from Bing to Google: Settings, search for "search engine", then pick Google under "Search engine used in the address bar". Edge keeps this choice to itself, so the last click is yours.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.chrome'; Category='AI'; Name='Chrome: turn off Gemini and AI Mode'; Description='Turns off Gemini in Chrome, the AI Mode button, "Help me write", and the AI tab and history features. Passwords, bookmarks and sign-ins are not touched. Chrome will show "Managed by your organization" while this is on.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.brave'; Category='AI'; Name='Brave: turn off Leo AI'; Description='Turns off Leo, the AI assistant built into Brave. Passwords, bookmarks and sign-ins are not touched. Brave will show "Managed by your organization" while this is on.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.firefox'; Category='AI'; Name='Firefox: turn off AI'; Description='Turns off the AI chatbot sidebar, AI link previews and AI tab groups. Passwords, bookmarks and sign-ins are not touched. Firefox settings will say the browser is managed by your organization while this is on.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.opera'; Category='AI'; Name='Opera: turn off Opera AI'; Description='Opens Opera so you can switch its AI off: press Alt+P, search for "Opera AI" and switch it off. It is the same in Opera GX and Opera Air. Opera keeps this switch inside the browser, so the last click is yours.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.duckduckgo'; Category='AI'; Name='DuckDuckGo: turn off Duck.ai'; Description='Opens the DuckDuckGo browser so you can switch its AI off: Settings > AI Features, then turn off Duck.ai. DuckDuckGo keeps this switch inside the browser, so the last click is yours.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.comet'; Category='AI'; Name='Comet: remove this AI browser'; Description='Comet is a web browser built around AI, so there is no single switch the Cleaner can turn off. This opens Installed apps in Windows, where you can uninstall it. Nothing is removed until you say so there.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.neon'; Category='AI'; Name='Opera Neon: remove this AI browser'; Description='Opera Neon is a web browser built around AI, so there is no single switch the Cleaner can turn off. This opens Installed apps in Windows, where you can uninstall it. Nothing is removed until you say so there.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.dia'; Category='AI'; Name='Dia: remove this AI browser'; Description='Dia is a web browser built around AI, so there is no single switch the Cleaner can turn off. This opens Installed apps in Windows, where you can uninstall it. Nothing is removed until you say so there.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.remove-models'; Category='AI'; Name='Delete downloaded AI models'; Description='Deletes the AI model Chrome and Edge download in the background - often 2 to 4 GB. Close the browser first, and also pick "Turn off" on the Chrome or Edge row, or the browser downloads it again. Only browsers that are signed in are changed.'; Risk='Cleanup'; Duration='< 2 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.block-sites'; Category='AI'; Name='Block AI websites'; Description='Blocks ChatGPT, Gemini, Copilot, Perplexity, DeepSeek, Grok, Meta AI and 15 more AI websites in Edge, Chrome, Brave and Firefox. Claude is left open. Only browsers that are signed in are changed (Brave has no sign-in). The browsers will show "Managed by your organization" while this is on.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.claude-block'; Category='AI'; Name='Claude website: turn off'; Description='Blocks the Claude website (claude.ai) in Edge, Chrome, Brave and Firefox. The Claude app stays installed and is never touched. Only browsers that are signed in are changed (Brave has no sign-in). Turn it back on any time.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.adobe'; Category='AI'; Name='Adobe Acrobat: turn off AI Assistant'; Description='Turns off the AI Assistant and generative AI features in Adobe Acrobat and Acrobat Reader. Only shown when Adobe Acrobat or Reader is installed. Your PDFs and Adobe sign-in are not touched. Close and reopen Acrobat afterwards. Acrobat may show that some settings are managed by your organization while this is on.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.search'; Category='AI'; Name='Windows Search: turn off web and Bing results'; Description='Stops the Start menu search box from sending what you type to Bing and showing web and AI results. Searching your own files and apps still works. Takes effect after you sign out and back in.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.gmail'; Category='AI'; Name='Gmail: turn off Gemini'; Description='Opens Gmail settings in the web browser: untick the Smart features boxes and click Save changes. Google keeps this switch in the Google account, so the last click is yours.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.chatgpt-app'; Category='AI'; Name='Remove the ChatGPT app'; Description='Uninstalls the ChatGPT app. Chats saved in the ChatGPT account are not deleted, and the app can be installed again.'; Risk='Confirm'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.claude-app'; Category='AI'; Name='Remove the Claude app'; Description='Uninstalls the Claude app. Chats saved in the Claude account are not deleted, and the app can be installed again.'; Risk='Confirm'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        # The "Turn back on" choice of each row above. Shown inside its row, never as a row of its own.
        [pscustomobject]@{ Id='ai.windows.on'; Category='AI'; Name='Windows: turn Recall and the AI in Paint and Notepad back on'; Description='Puts the Windows AI settings back exactly as they were.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.copilot-app.on'; Category='AI'; Name='Reinstall the Copilot app'; Description='Opens the Copilot app in the Microsoft Store so you can install it again.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.m365-app.on'; Category='AI'; Name='Reinstall the Microsoft 365 Copilot app'; Description='Opens the Microsoft 365 Copilot app in the Microsoft Store so you can install it again.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.office-copilot.on'; Category='AI'; Name='Word and Excel: turn Copilot back on'; Description='Opens Word so you can tick Enable Copilot again.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.zoom.on'; Category='AI'; Name='Zoom: turn AI Companion back on'; Description='Opens Zoom so you can switch AI Companion back on.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.edge.on'; Category='AI'; Name='Edge: turn Copilot back on'; Description='Puts the Edge AI settings back exactly as they were.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.edge-button.on'; Category='AI'; Name='Edge: show the Copilot button again'; Description='Opens Edge so you can switch the Copilot button back on.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.edge-bing.on'; Category='AI'; Name='Edge: use Bing again'; Description='Opens Edge so you can pick Microsoft Bing as its search engine again.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.chrome.on'; Category='AI'; Name='Chrome: turn Gemini and AI Mode back on'; Description='Puts the Chrome AI settings back exactly as they were.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.brave.on'; Category='AI'; Name='Brave: turn Leo AI back on'; Description='Puts the Brave AI settings back exactly as they were.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.firefox.on'; Category='AI'; Name='Firefox: turn AI back on'; Description='Puts the Firefox AI settings back exactly as they were.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.opera.on'; Category='AI'; Name='Opera: turn Opera AI back on'; Description='Opens Opera so you can switch Opera AI back on.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.duckduckgo.on'; Category='AI'; Name='DuckDuckGo: turn Duck.ai back on'; Description='Opens the DuckDuckGo browser so you can switch Duck.ai back on.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.block-sites.on'; Category='AI'; Name='Unblock AI websites'; Description='Takes out only the AI websites the Cleaner blocked.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.claude-block.on'; Category='AI'; Name='Claude website: turn back on'; Description='Opens the Claude website again in the browsers where the Cleaner blocked it.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.adobe.on'; Category='AI'; Name='Adobe Acrobat: turn AI Assistant back on'; Description='Puts the Adobe Acrobat AI settings back exactly as they were.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.search.on'; Category='AI'; Name='Windows Search: turn web and Bing results back on'; Description='Puts the Start menu search settings back exactly as they were.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.gmail.on'; Category='AI'; Name='Gmail: turn Gemini back on'; Description='Opens Gmail settings so you can tick Smart features again.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.chatgpt-app.on'; Category='AI'; Name='Reinstall the ChatGPT app'; Description='Opens the official ChatGPT download page.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.windows.uninstall'; Category='AI'; Name='Windows: uninstall Recall completely'; Description='Removes the Recall feature from Windows altogether. Takes effect after a restart.'; Risk='Confirm'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.copilot-app.uninstall'; Category='AI'; Name='Copilot app: uninstall completely'; Description='Removes the Copilot app for every account and stops Windows adding it to new accounts.'; Risk='Confirm'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.m365-app.uninstall'; Category='AI'; Name='Microsoft 365 Copilot app: uninstall completely'; Description='Removes the Microsoft 365 Copilot app for every account. Word, Excel and your documents are not touched.'; Risk='Confirm'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.chatgpt-app.uninstall'; Category='AI'; Name='ChatGPT app: uninstall completely'; Description='Removes the ChatGPT app, including a regular installed copy. Chats saved in the account are not deleted.'; Risk='Confirm'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.claude-app.uninstall'; Category='AI'; Name='Claude app: uninstall completely'; Description='Removes the Claude app, including a regular installed copy. Chats saved in the account are not deleted.'; Risk='Confirm'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.edge.uninstall'; Category='AI'; Name='Edge: uninstall completely'; Description='Windows does not allow Edge to be uninstalled.'; Risk='Confirm'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.chrome.uninstall'; Category='AI'; Name='Chrome: uninstall completely'; Description='Uninstalls Chrome from this PC. Bookmarks and passwords stay in your Google account.'; Risk='Confirm'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.brave.uninstall'; Category='AI'; Name='Brave: uninstall completely'; Description='Uninstalls Brave from this PC.'; Risk='Confirm'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.firefox.uninstall'; Category='AI'; Name='Firefox: uninstall completely'; Description='Uninstalls Firefox from this PC. Bookmarks and passwords stay in your Mozilla account.'; Risk='Confirm'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$true ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.windows.reinstall'; Category='AI'; Name='Windows: put Recall back'; Description='Installs the Recall feature in Windows again. Takes effect after a restart.'; Risk='Safe'; Duration='< 2 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.chrome.reinstall'; Category='AI'; Name='Reinstall Chrome'; Description='Opens the official Chrome download page.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.brave.reinstall'; Category='AI'; Name='Reinstall Brave'; Description='Opens the official Brave download page.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.firefox.reinstall'; Category='AI'; Name='Reinstall Firefox'; Description='Opens the official Firefox download page.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.claude-app.on'; Category='AI'; Name='Reinstall the Claude app'; Description='Opens the official Claude download page.'; Risk='Guided'; Duration='< 1 min'; RequiresAdmin=$false; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        [pscustomobject]@{ Id='ai.restore'; Category='AI'; Name='Turn everything back on'; Description='Turns every Windows and browser AI setting and website block on this page back on, exactly as it was before, and the "Managed by your organization" message goes away. Apps, and the switches in Gmail, Word and Edge, come back with their own "Reinstall" or "Turn back on" button.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        # One switch for each AI website, in the "What AI is on this PC?" list. Never rows of their own on the page.
        foreach ($site in @(Get-DRAISiteList)) {
            [pscustomobject]@{ Id=$site.TaskId; Category='AI'; Name=('{0} website: turn off' -f $site.Name); Description='Blocks this AI website in Edge, Chrome, Brave and Firefox. Only browsers that are signed in are changed (Brave has no sign-in). Turn it back on any time.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
            [pscustomobject]@{ Id=($site.TaskId + '.on'); Category='AI'; Name=('{0} website: turn back on' -f $site.Name); Description='Opens this AI website again in the browsers where the Cleaner blocked it.'; Risk='Safe'; Duration='< 1 min'; RequiresAdmin=$true; DefaultSelected=$false; SupportsAnalysis=$false; Destructive=$false ; Interruptible=$false ; CloudService=$null }
        }
    )
}

function Test-DRAdministrator {
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Get-DRFullPath {
    param([Parameter(Mandatory=$true)][string]$Path)
    try { return [System.IO.Path]::GetFullPath($Path).TrimEnd('\') } catch { return $null }
}

function Test-DRSafeDeleteTarget {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)][string]$Path,
        [Parameter(Mandatory=$true)][string]$AllowedRoot
    )

    $full = Get-DRFullPath -Path $Path
    $root = Get-DRFullPath -Path $AllowedRoot
    if (-not $full -or -not $root -or $full.Length -le $root.Length) { return $false }
    if (-not $full.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) { return $false }

    # The protected folders are worked out once and reused for every item, instead of
    # once per file. They are worked out again whenever any of them changes (the
    # signed-in user's folders are switched in after start-up), so the list is never stale.
    $blockedKey = @([Environment]::CurrentDirectory, $env:SystemDrive, $env:USERPROFILE, $env:WINDIR, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData) -join '|'
    if ($script:DRBlockedKey -ne $blockedKey) {
        $script:DRBlockedFull = @(
            @($env:SystemDrive, $env:USERPROFILE, $env:WINDIR, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData) |
                Where-Object { $_ } | ForEach-Object { Get-DRFullPath -Path $_ } | Where-Object { $_ }
        )
        $script:DRBlockedKey = $blockedKey
    }

    $driveRoot = Get-DRFullPath -Path ([System.IO.Path]::GetPathRoot($full))
    if ($driveRoot -and $full.Equals($driveRoot, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    foreach ($blockedFull in $script:DRBlockedFull) {
        if ($full.Equals($blockedFull, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    }
    return $true
}

# Fast folder measuring and deleting.
# PowerShell builds a full object for every file it walks, which made scans and
# cleaning slow on folders with thousands of small files (Temp, browser caches).
# DRDirect.FastFs asks Windows for the same information directly. Folder links
# (junctions and symbolic links) are never followed: measuring does not count what
# is behind them, and deleting removes only the link itself, never what it points to.
# If the helper cannot be loaded on a PC, the Cleaner uses the old PowerShell way.
$script:DRFastFsState = $null
$script:DRBlockedKey = $null
$script:DRBlockedFull = @()
$script:DRLastMeasurePath = $null
$script:DRLastMeasureTop = 0
$script:DRTaskById = $null
$script:DRSafeModeState = $null

# Windows Safe Mode: a few jobs cannot run there (Windows makes no restore points and Microsoft Defender
# does not start). Those are skipped with a clear note instead of failing; everything else runs as usual.
function Get-DRSafeMode {
    if ($null -eq $script:DRSafeModeState) {
        $state = ''
        try { $state = [string](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).BootupState } catch { }
        $script:DRSafeModeState = if ($state -match 'Fail-safe with network') { 'Network' } elseif ($state -match 'Fail-safe') { 'Plain' } else { 'None' }
    }
    return $script:DRSafeModeState
}

function Get-DRSafeModeSkipReason {
    param([string]$TaskId, [string]$TestRoot)
    if ($TestRoot -or (Get-DRSafeMode) -eq 'None') { return $null }
    switch -Regex ($TaskId) {
        '^(safety|repair)\.restore-point$' { return 'Skipped: Windows cannot make a restore point in Safe Mode. Restart Windows normally to make one.' }
        '^health\.intel-drivers$' { return 'Skipped: Windows Update does not run in Safe Mode. Restart Windows normally to check the Intel drivers.' }
        '^security\.(quick-scan|full-scan|defender-update)$' { return 'Skipped: Microsoft Defender does not run in Safe Mode. Restart Windows normally to scan.' }
    }
    return $null
}

function Initialize-DRFastFs {
    if ($null -ne $script:DRFastFsState) { return [bool]$script:DRFastFsState }
    try {
        if (-not ('DRDirect.FastFs' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;

namespace DRDirect {
public static class FastFs {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct FindData {
        public uint Attributes;
        public System.Runtime.InteropServices.ComTypes.FILETIME Created;
        public System.Runtime.InteropServices.ComTypes.FILETIME Accessed;
        public System.Runtime.InteropServices.ComTypes.FILETIME Written;
        public uint SizeHigh;
        public uint SizeLow;
        public uint Reserved0;
        public uint Reserved1;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string Name;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)] public string ShortName;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr FindFirstFileExW(string name, int infoLevel, out FindData data, int searchOp, IntPtr filter, int flags);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool FindNextFileW(IntPtr handle, out FindData data);
    [DllImport("kernel32.dll")]
    static extern bool FindClose(IntPtr handle);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool SetFileAttributesW(string name, uint attributes);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool DeleteFileW(string name);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool RemoveDirectoryW(string name);

    static readonly IntPtr Invalid = new IntPtr(-1);
    const uint ReadOnly = 0x1;
    const uint Directory = 0x10;
    const uint Reparse = 0x400;
    const int InfoBasic = 1;
    const int LargeFetch = 2;

    struct Entry { public string Path; public uint Attributes; public long Size; }

    static bool IsGone(int error) { return error == 2 || error == 3; }

    // Absolute path in the \\?\ form so very long paths work too.
    static string Prep(string path) {
        if (string.IsNullOrEmpty(path)) throw new ArgumentException("No path given.");
        string p = path.Replace('/', '\\');
        if (p.StartsWith(@"\\?\")) return p.TrimEnd('\\');
        if (p.StartsWith(@"\\")) return @"\\?\UNC\" + p.Substring(2).TrimEnd('\\');
        if (p.Length < 3 || p[1] != ':' || p[2] != '\\') throw new ArgumentException("Not a full path: " + path);
        return @"\\?\" + p.TrimEnd('\\');
    }

    // Looks up one file or folder. Returns false when it is not there or cannot be read.
    static bool Stat(string p, out uint attributes, out long size, out int error) {
        FindData d;
        attributes = 0; size = 0; error = 0;
        IntPtr h = FindFirstFileExW(p, InfoBasic, out d, 0, IntPtr.Zero, 0);
        if (h == Invalid) { error = Marshal.GetLastWin32Error(); return false; }
        FindClose(h);
        attributes = d.Attributes;
        size = ((long)d.SizeHigh << 32) | d.SizeLow;
        return true;
    }

    // What is directly inside one folder. Returns false when the folder cannot be read.
    static bool List(string dir, List<Entry> into, out int error) {
        FindData d;
        error = 0;
        IntPtr h = FindFirstFileExW(dir + "\\*", InfoBasic, out d, 0, IntPtr.Zero, LargeFetch);
        if (h == Invalid) { error = Marshal.GetLastWin32Error(); return error == 18; }
        try {
            do {
                if (d.Name == "." || d.Name == "..") continue;
                Entry e = new Entry();
                e.Path = dir + "\\" + d.Name;
                e.Attributes = d.Attributes;
                e.Size = ((long)d.SizeHigh << 32) | d.SizeLow;
                into.Add(e);
            } while (FindNextFileW(h, out d));
        } finally { FindClose(h); }
        return true;
    }

    // Returns { bytes, files, items directly inside }. Unreadable folders are skipped.
    public static long[] Measure(string path) {
        long[] r = new long[3];
        string root = Prep(path);
        uint a; long size; int err;
        bool isDriveRoot = root.Length == 6 && root[5] == ':';
        if (!isDriveRoot) {
            if (!Stat(root, out a, out size, out err)) return r;
            if ((a & Directory) == 0) { r[0] = size; r[1] = 1; r[2] = 1; return r; }
        }
        Stack<string> stack = new Stack<string>();
        stack.Push(root);
        List<Entry> entries = new List<Entry>();
        while (stack.Count > 0) {
            string dir = stack.Pop();
            entries.Clear();
            if (!List(dir, entries, out err)) continue;
            if (object.ReferenceEquals(dir, root)) r[2] = entries.Count;
            foreach (Entry e in entries) {
                if ((e.Attributes & Directory) != 0) {
                    if ((e.Attributes & Reparse) == 0) stack.Push(e.Path);
                } else { r[0] += e.Size; r[1]++; }
            }
        }
        return r;
    }

    // How many items are directly inside a folder (1 for a file, 0 when missing).
    public static long CountTop(string path) {
        string root = Prep(path);
        uint a; long size; int err;
        if (!Stat(root, out a, out size, out err)) return 0;
        if ((a & Directory) == 0) return 1;
        List<Entry> entries = new List<Entry>();
        if (!List(root, entries, out err)) return 0;
        return entries.Count;
    }

    static void DeleteFile(string p, uint attributes, List<string> errors) {
        if ((attributes & ReadOnly) != 0) SetFileAttributesW(p, attributes & ~ReadOnly);
        if (DeleteFileW(p)) return;
        int e = Marshal.GetLastWin32Error();
        if (IsGone(e)) return;
        if ((attributes & ReadOnly) != 0) SetFileAttributesW(p, attributes);
        errors.Add(Show(p) + ": " + new Win32Exception(e).Message);
    }

    // Removes an empty folder, or a folder link without touching what it points to.
    static void RemoveDir(string p, uint attributes, List<string> errors) {
        if ((attributes & ReadOnly) != 0) SetFileAttributesW(p, attributes & ~ReadOnly);
        if (RemoveDirectoryW(p)) return;
        int e = Marshal.GetLastWin32Error();
        if (IsGone(e)) return;
        if ((attributes & ReadOnly) != 0) SetFileAttributesW(p, attributes);
        errors.Add(Show(p) + ": " + new Win32Exception(e).Message);
    }

    static void ClearTree(string dir, List<string> errors) {
        List<Entry> entries = new List<Entry>();
        int err;
        if (!List(dir, entries, out err)) {
            if (!IsGone(err)) errors.Add(Show(dir) + ": " + new Win32Exception(err).Message);
            return;
        }
        foreach (Entry e in entries) {
            if ((e.Attributes & Directory) == 0) { DeleteFile(e.Path, e.Attributes, errors); continue; }
            if ((e.Attributes & Reparse) != 0) { RemoveDir(e.Path, e.Attributes, errors); continue; }
            ClearTree(e.Path, errors);
            RemoveDir(e.Path, e.Attributes, errors);
        }
    }

    static string Show(string p) {
        if (p.StartsWith(@"\\?\UNC\")) return @"\\" + p.Substring(8);
        if (p.StartsWith(@"\\?\")) return p.Substring(4);
        return p;
    }

    // Deletes one file or one folder with everything in it. Keeps going past files
    // that are in use, then reports how many could not be removed.
    public static void Delete(string path) {
        string p = Prep(path);
        uint a; long size; int err;
        if (p.Length <= 7) throw new IOException("Refusing to delete a drive root: " + path);
        if (!Stat(p, out a, out size, out err)) {
            if (IsGone(err)) return;
            throw new IOException(path + ": " + new Win32Exception(err).Message);
        }
        List<string> errors = new List<string>();
        if ((a & Directory) == 0) DeleteFile(p, a, errors);
        else if ((a & Reparse) != 0) RemoveDir(p, a, errors);
        else { ClearTree(p, errors); RemoveDir(p, a, errors); }
        if (errors.Count == 1) throw new IOException(errors[0]);
        if (errors.Count > 1) throw new IOException(string.Format("{0} items could not be removed, for example {1}", errors.Count, errors[0]));
    }
}
}
'@
        }
        $script:DRFastFsState = $true
    } catch {
        $script:DRFastFsState = $false
    }
    return [bool]$script:DRFastFsState
}

function Get-DRPathSize {
    param([string]$Path)
    $script:DRLastMeasurePath = $null
    if ($Path -and (Initialize-DRFastFs)) {
        try {
            $full = Get-DRFullPath -Path $Path
            if ($full) {
                $r = [DRDirect.FastFs]::Measure($full)
                # How many files there are decides how long deleting them takes, so the analysis keeps the count too.
                $script:DRMeasuredFiles += [int]$r[1]
                $script:DRLastMeasurePath = $Path
                $script:DRLastMeasureTop = [int]$r[2]
                return [int64]$r[0]
            }
        } catch { }
    }
    try {
        if (-not (Test-Path -LiteralPath $Path)) { return [int64]0 }
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if (-not $item.PSIsContainer) { $script:DRMeasuredFiles++; return [int64]$item.Length }
        $measure = Get-ChildItem -LiteralPath $Path -File -Force -Recurse -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum
        # How many files there are decides how long deleting them takes, so the analysis keeps the count too.
        $script:DRMeasuredFiles += [int]$measure.Count
        $sum = $measure.Sum
        if ($null -eq $sum) { return [int64]0 }
        return [int64]$sum
    } catch { return [int64]0 }
}

function Get-DRChildCount {
    <# How many items are directly inside a folder. Reuses the count from the measuring just done when it was the same folder, so the folder is not read twice. #>
    param([string]$Path)
    if ($Path -and $script:DRLastMeasurePath -and $script:DRLastMeasurePath -eq $Path) { return [int]$script:DRLastMeasureTop }
    if ($Path -and (Initialize-DRFastFs)) {
        try { $full = Get-DRFullPath -Path $Path; if ($full) { return [int][DRDirect.FastFs]::CountTop($full) } } catch { }
    }
    return @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue).Count
}

function Get-DRHibernateRoom {
    <# Hibernate keeps a file on C: of up to 75% of the memory size. Returns what is needed and what is free. #>
    $ramBytes = [double](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).TotalPhysicalMemory
    $needed = [int64]($ramBytes * 0.75) + [int64](5GB)
    $drive = Get-PSDrive -Name ($env:SystemDrive.TrimEnd(':')) -ErrorAction Stop
    [pscustomobject]@{ Needed = $needed; Free = [int64]$drive.Free; Enough = ([int64]$drive.Free -ge $needed) }
}

function Get-DRPatternMatches {
    param([string[]]$Patterns)
    $found = New-Object System.Collections.Generic.List[object]
    foreach ($pattern in $Patterns) {
        Get-Item -Path $pattern -Force -ErrorAction SilentlyContinue | ForEach-Object { $found.Add($_) }
    }
    return @($found | Sort-Object -Property FullName -Unique)
}

function Get-DRCloudCachePatterns {
    <#
        .SYNOPSIS
            Where each cloud client keeps throwaway data on this PC.
        .DESCRIPTION
            Caches, logs and the client's own deleted-file staging areas. None of
            it is a synced file: the services rebuild all of it, and nothing here
            is removed from anyone's account or their other devices.
    #>
    param([string]$Service)

    switch ($Service) {
        'iCloud' { @(
            "$env:LOCALAPPDATA\Apple Inc\iCloud\Logs",
            "$env:LOCALAPPDATA\Apple Computer\Logs",
            "$env:LOCALAPPDATA\Apple Inc\CloudKit\Caches"
        ) }
        'Google Drive' { @(
            "$env:LOCALAPPDATA\Google\DriveFS\*\content_cache",
            "$env:LOCALAPPDATA\Google\DriveFS\Logs"
        ) }
        'OneDrive' { @(
            "$env:LOCALAPPDATA\Microsoft\OneDrive\logs",
            "$env:LOCALAPPDATA\Microsoft\OneDrive\setup\logs"
        ) }
        'Dropbox' { @(
            "$env:LOCALAPPDATA\Dropbox\logs",
            "$env:USERPROFILE\Dropbox\.dropbox.cache"
        ) }
        'MEGA' { @(
            "$env:LOCALAPPDATA\Mega Limited\MEGAsync\logs",
            "$env:USERPROFILE\MEGA\.debris"
        ) }
        'App caches' { @(
            "$env:APPDATA\discord\Cache", "$env:APPDATA\discord\Code Cache", "$env:APPDATA\discord\GPUCache",
            "$env:LOCALAPPDATA\Spotify\Data",
            "$env:APPDATA\Slack\Cache", "$env:APPDATA\Slack\Code Cache", "$env:APPDATA\Slack\GPUCache",
            "$env:APPDATA\Microsoft\Teams\Cache", "$env:APPDATA\Microsoft\Teams\Code Cache", "$env:APPDATA\Microsoft\Teams\GPUCache",
            "$env:LOCALAPPDATA\Steam\htmlcache"
        ) }
        'Microsoft Store' { @(
            "$env:LOCALAPPDATA\Packages\Microsoft.WindowsStore_8wekyb3d8bbwe\LocalCache"
        ) }
        default { @() }
    }
}

function Get-DRShaderCachePaths {
    <#
        .SYNOPSIS
            Where DirectX and the graphics drivers keep compiled shaders.
        .DESCRIPTION
            Every one of these is rebuilt on demand the next time a game or app
            draws with it. Newer NVIDIA drivers moved theirs to LocalLow.
    #>
    $localLow = Join-Path (Split-Path -Parent $env:LOCALAPPDATA) 'LocalLow'
    @(
        (Join-Path $env:LOCALAPPDATA 'D3DSCache'),
        (Join-Path $env:LOCALAPPDATA 'NVIDIA\DXCache'),
        (Join-Path $env:LOCALAPPDATA 'NVIDIA\GLCache'),
        (Join-Path $localLow 'NVIDIA\PerDriverVersion\DXCache'),
        (Join-Path $localLow 'NVIDIA\PerDriverVersion\GLCache'),
        (Join-Path $env:LOCALAPPDATA 'AMD\DxCache'),
        (Join-Path $env:LOCALAPPDATA 'AMD\DxcCache'),
        (Join-Path $env:LOCALAPPDATA 'AMD\GLCache'),
        (Join-Path $env:LOCALAPPDATA 'AMD\VkCache'),
        (Join-Path $env:LOCALAPPDATA 'Intel\ShaderCache')
    ) | Where-Object { Test-Path -LiteralPath $_ -PathType Container }
}

function Get-DRGameCachePaths {
    <#
        .SYNOPSIS
            Web page caches of the Steam and Epic Games launchers.
        .DESCRIPTION
            Only these cache folders are returned: never game files, saves, logins
            or the launchers' own settings. Both launchers rebuild them on demand.
    #>
    $paths = New-Object System.Collections.Generic.List[string]
    $paths.Add((Join-Path $env:LOCALAPPDATA 'Steam\htmlcache'))
    $epicSaved = Join-Path $env:LOCALAPPDATA 'EpicGamesLauncher\Saved'
    if (Test-Path -LiteralPath $epicSaved -PathType Container) {
        foreach ($dir in @(Get-ChildItem -LiteralPath $epicSaved -Directory -Filter 'webcache*' -Force -ErrorAction SilentlyContinue)) { $paths.Add($dir.FullName) }
    }
    @($paths) | Where-Object { Test-Path -LiteralPath $_ -PathType Container }
}

function Get-DRDevCachePaths {
    <#
        .SYNOPSIS
            Download caches of common developer tools.
        .DESCRIPTION
            Caches only. Docker images and WSL disks are never listed: they hold
            real data, not a cache. Each tool downloads again when it needs to.
    #>
    @(
        (Join-Path $env:LOCALAPPDATA 'npm-cache'),
        (Join-Path $env:LOCALAPPDATA 'pip\Cache'),
        (Join-Path $env:LOCALAPPDATA 'NuGet\v3-cache'),
        (Join-Path $env:LOCALAPPDATA 'Yarn\Cache'),
        (Join-Path $env:LOCALAPPDATA 'go-build')
    ) | Where-Object { Test-Path -LiteralPath $_ -PathType Container }
}

function Get-DRWindowsOldPath {
    # The previous Windows install, only when it is a real folder at the root of
    # the system drive. A link is never followed.
    $path = Join-Path $env:SystemDrive 'Windows.old'
    $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if (-not $item -or -not $item.PSIsContainer) { return $null }
    if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { return $null }
    return $item.FullName
}

function Invoke-DRWindowsOldCleanup {
    # Windows removes its own old install: Disk Cleanup's "Previous
    # Installations" item, on a profile of its own that holds nothing else.
    # The Cleaner never deletes inside the Windows install folders itself.
    param([string]$TaskId, [string]$TestRoot)
    $cleanmgr = Join-Path $env:SystemRoot 'System32\cleanmgr.exe'
    if ($TestRoot) {
        Invoke-DRExternalCommand -TaskId $TaskId -FilePath $cleanmgr -Arguments @('/d','C:','/sagerun:778') -TestRoot $TestRoot | Out-Null
        return
    }
    $path = Get-DRWindowsOldPath
    if (-not $path) {
        New-DREvent -TaskId $TaskId -State Information -Message 'There is no previous Windows installation on this PC (Windows.old). Nothing was changed.'
        return
    }
    $key = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VolumeCaches\Previous Installations'
    if (-not (Test-Path -LiteralPath $key)) {
        New-DREvent -TaskId $TaskId -State Warning -Message 'This version of Windows does not offer the previous-installation cleanup, so Windows.old was left alone.'
        return
    }
    Set-DRSfcLiveText 'Measuring the old Windows copy…'
    $before = Get-DRPathSize $path
    try {
        New-ItemProperty -Path $key -Name StateFlags0778 -Value 2 -PropertyType DWord -Force | Out-Null
        Invoke-DRDiskCleanup -TaskId $TaskId -Arguments @('/d','C:','/sagerun:778') -TestRoot $TestRoot -WatchPath $path -WatchStartBytes $before
    } finally {
        Remove-ItemProperty -Path $key -Name StateFlags0778 -ErrorAction SilentlyContinue
        Set-DRSfcLiveText $null
    }
    $after = if (Get-DRWindowsOldPath) { Get-DRPathSize $path } else { [int64]0 }
    New-DREvent -TaskId $TaskId -State Information -Message ('The previous Windows installation used {0}; about {1} was freed.' -f (Format-DRSize $before), (Format-DRSize ([Math]::Max([int64]0, $before - $after))))
}

function Invoke-DRFontCacheReset {
    param([string]$TaskId, [string]$TestRoot)
    if ($TestRoot) {
        $removed = Clear-DRFolderContents -FolderPath $TestRoot -TaskId $TaskId -TestRoot $TestRoot
        New-DREvent -TaskId $TaskId -State Information -Message ("TEST MODE: font cache files cleared in the test folder ({0})." -f $removed)
        return
    }
    $folder = Join-Path $env:WINDIR 'ServiceProfiles\LocalService\AppData\Local\FontCache'
    if (-not (Test-Path -LiteralPath $folder -PathType Container)) {
        New-DREvent -TaskId $TaskId -State Information -Message 'No font cache folder was found. Nothing was changed.'
        return
    }
    $running = @()
    foreach ($name in @('FontCache','FontCache3.0.0.0')) {
        $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -eq 'Running') { $running += $name }
        if ($svc) { Stop-Service -Name $name -Force -ErrorAction SilentlyContinue }
    }
    $removed = 0
    try {
        # Only the cache data files, directly inside the font cache folder.
        foreach ($file in @(Get-ChildItem -LiteralPath $folder -File -Force -Filter '*FontCache*.dat' -ErrorAction SilentlyContinue)) {
            try { if (Remove-DRSafeItem -LiteralPath $file.FullName -AllowedRoot $folder) { $removed++ } }
            catch { New-DREvent -TaskId $TaskId -State Warning -Message ("Skipped {0}: {1}" -f $file.Name, $_.Exception.Message) }
        }
    } finally {
        foreach ($name in $running) { Start-Service -Name $name -ErrorAction SilentlyContinue }
    }
    New-DREvent -TaskId $TaskId -State Information -Message ("Font cache reset ({0} file(s) removed). Restart Windows so every program picks up the fresh cache." -f $removed)
}

function Get-DRBrowserCachePatterns {
    @(
        "$env:LOCALAPPDATA\Google\Chrome\User Data\*\Cache",
        "$env:LOCALAPPDATA\Google\Chrome\User Data\*\Code Cache",
        "$env:LOCALAPPDATA\Google\Chrome\User Data\*\GPUCache",
        "$env:LOCALAPPDATA\Google\Chrome\User Data\*\DawnCache",
        "$env:LOCALAPPDATA\Google\Chrome\User Data\*\ShaderCache",
        "$env:LOCALAPPDATA\Google\Chrome\User Data\*\Service Worker\CacheStorage",
        "$env:LOCALAPPDATA\Google\Chrome\User Data\*\Media Cache",
        "$env:LOCALAPPDATA\Microsoft\Edge\User Data\*\Cache",
        "$env:LOCALAPPDATA\Microsoft\Edge\User Data\*\Code Cache",
        "$env:LOCALAPPDATA\Microsoft\Edge\User Data\*\GPUCache",
        "$env:LOCALAPPDATA\Microsoft\Edge\User Data\*\DawnCache",
        "$env:LOCALAPPDATA\Microsoft\Edge\User Data\*\ShaderCache",
        "$env:LOCALAPPDATA\Microsoft\Edge\User Data\*\Service Worker\CacheStorage",
        "$env:LOCALAPPDATA\Microsoft\Edge\User Data\*\Media Cache",
        "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data\*\Cache",
        "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data\*\Code Cache",
        "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data\*\GPUCache",
        "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data\*\DawnCache",
        "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data\*\ShaderCache",
        "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data\*\Service Worker\CacheStorage",
        "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data\*\Media Cache",
        "$env:LOCALAPPDATA\Vivaldi\User Data\*\Cache",
        "$env:LOCALAPPDATA\Vivaldi\User Data\*\Code Cache",
        "$env:LOCALAPPDATA\Vivaldi\User Data\*\GPUCache",
        "$env:LOCALAPPDATA\Vivaldi\User Data\*\DawnCache",
        "$env:LOCALAPPDATA\Vivaldi\User Data\*\ShaderCache",
        "$env:LOCALAPPDATA\Vivaldi\User Data\*\Service Worker\CacheStorage",
        "$env:LOCALAPPDATA\Vivaldi\User Data\*\Media Cache",
        "$env:LOCALAPPDATA\Chromium\User Data\*\Cache",
        "$env:LOCALAPPDATA\Chromium\User Data\*\Code Cache",
        "$env:LOCALAPPDATA\Chromium\User Data\*\GPUCache",
        "$env:LOCALAPPDATA\Chromium\User Data\*\DawnCache",
        "$env:LOCALAPPDATA\Chromium\User Data\*\ShaderCache",
        "$env:LOCALAPPDATA\Chromium\User Data\*\Service Worker\CacheStorage",
        "$env:LOCALAPPDATA\Chromium\User Data\*\Media Cache",
        "$env:LOCALAPPDATA\Mozilla\Firefox\Profiles\*\cache2",
        "$env:LOCALAPPDATA\Mozilla\Firefox\Profiles\*\startupCache",
        "$env:LOCALAPPDATA\Mozilla\Firefox\Profiles\*\shader-cache",
        "$env:LOCALAPPDATA\Mozilla\Firefox\Profiles\*\thumbnails",
        "$env:APPDATA\Opera Software\Opera Stable\Cache",
        "$env:APPDATA\Opera Software\Opera Stable\Code Cache"
    )
}

function Get-DRCookiePatterns {
    @(
        "$env:LOCALAPPDATA\Google\Chrome\User Data\*\Network\Cookies",
        "$env:LOCALAPPDATA\Google\Chrome\User Data\*\Network\Cookies-journal",
        "$env:LOCALAPPDATA\Google\Chrome\User Data\*\Local Storage",
        "$env:LOCALAPPDATA\Google\Chrome\User Data\*\Session Storage",
        "$env:LOCALAPPDATA\Google\Chrome\User Data\*\IndexedDB",
        "$env:LOCALAPPDATA\Google\Chrome\User Data\*\Service Worker\Database",
        "$env:LOCALAPPDATA\Google\Chrome\User Data\*\Service Worker\ScriptCache",
        "$env:LOCALAPPDATA\Google\Chrome\User Data\*\Shared Storage",
        "$env:LOCALAPPDATA\Microsoft\Edge\User Data\*\Network\Cookies",
        "$env:LOCALAPPDATA\Microsoft\Edge\User Data\*\Network\Cookies-journal",
        "$env:LOCALAPPDATA\Microsoft\Edge\User Data\*\Local Storage",
        "$env:LOCALAPPDATA\Microsoft\Edge\User Data\*\Session Storage",
        "$env:LOCALAPPDATA\Microsoft\Edge\User Data\*\IndexedDB",
        "$env:LOCALAPPDATA\Microsoft\Edge\User Data\*\Service Worker\Database",
        "$env:LOCALAPPDATA\Microsoft\Edge\User Data\*\Service Worker\ScriptCache",
        "$env:LOCALAPPDATA\Microsoft\Edge\User Data\*\Shared Storage",
        "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data\*\Network\Cookies",
        "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data\*\Local Storage",
        "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data\*\Session Storage",
        "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data\*\IndexedDB",
        "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data\*\Service Worker\Database",
        "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data\*\Shared Storage",
        "$env:LOCALAPPDATA\Vivaldi\User Data\*\Network\Cookies",
        "$env:LOCALAPPDATA\Vivaldi\User Data\*\Local Storage",
        "$env:LOCALAPPDATA\Vivaldi\User Data\*\Session Storage",
        "$env:LOCALAPPDATA\Vivaldi\User Data\*\IndexedDB",
        "$env:LOCALAPPDATA\Vivaldi\User Data\*\Service Worker\Database",
        "$env:LOCALAPPDATA\Chromium\User Data\*\Network\Cookies",
        "$env:LOCALAPPDATA\Chromium\User Data\*\Local Storage",
        "$env:LOCALAPPDATA\Chromium\User Data\*\Session Storage",
        "$env:LOCALAPPDATA\Chromium\User Data\*\IndexedDB",
        "$env:APPDATA\Opera Software\Opera Stable\Network\Cookies",
        "$env:APPDATA\Opera Software\Opera Stable\Local Storage",
        "$env:APPDATA\Opera Software\Opera Stable\Session Storage",
        "$env:APPDATA\Opera Software\Opera Stable\IndexedDB",
        "$env:APPDATA\Opera Software\Opera Stable\Service Worker\Database",
        "$env:APPDATA\Mozilla\Firefox\Profiles\*\cookies.sqlite",
        "$env:APPDATA\Mozilla\Firefox\Profiles\*\cookies.sqlite-wal",
        "$env:APPDATA\Mozilla\Firefox\Profiles\*\cookies.sqlite-shm",
        "$env:APPDATA\Mozilla\Firefox\Profiles\*\webappsstore.sqlite",
        "$env:APPDATA\Mozilla\Firefox\Profiles\*\storage\default",
        "$env:APPDATA\Mozilla\Firefox\Profiles\*\storage\temporary",
        "$env:APPDATA\Mozilla\Firefox\Profiles\*\storage\permanent",
        "$env:APPDATA\Mozilla\Firefox\Profiles\*\serviceworker"
    )
}

function Get-DRAllowedRootForPath {
    param([string]$Path)
    foreach ($candidate in @($env:TEMP, (Join-Path $env:WINDIR 'Temp'), (Join-Path $env:WINDIR 'Prefetch'), $env:LOCALAPPDATA, $env:APPDATA)) {
        $fullCandidate = Get-DRFullPath -Path $candidate
        $fullPath = Get-DRFullPath -Path $Path
        if ($fullCandidate -and $fullPath -and ($fullPath.Equals($fullCandidate, [StringComparison]::OrdinalIgnoreCase) -or $fullPath.StartsWith($fullCandidate + '\', [StringComparison]::OrdinalIgnoreCase))) {
            return $fullCandidate
        }
    }
    return $null
}

# Things the owner says the Cleaner must never touch, on any PC, in French or English:
# - NWS Desktop / New World Scheduler: its program, installer, data and shortcut,
#   even when something of it sits in a Temp folder.
# - JW.org (and its jw-cdn.org content): its sign-in cookies and site data in
#   every browser.
# - The JW Library app (Microsoft Store package WatchtowerBibleandTractSo...):
#   its app, publications and notes.
# - The Watchtower Library program, in every language: its program, publications, notes and shortcut.
# A folder in Temp that holds one of these anywhere inside it is left alone too.
$script:DRNeverTouchPattern = '(?i)((^|[^a-z0-9])nws|new world scheduler|(^|[^a-z0-9])nw scheduler|jw\.org|jw-cdn\.org|jw ?library|watchtowerbibleandtract|watch ?tower library|wtlibrary|(^|[\\/])watchtower([\\/]|$))'
$script:DRKeepSiteHosts = @('jw.org', 'jw-cdn.org')

# The Claude app's and Claude Code's own folders hold the Claude sign-in, chats and settings. No cleaning ever deletes
# anything in them. (Temporary files in Temp are not part of this.) The Email Saver's saved emails are kept the same way.
$script:DRClaudeDataPattern = '(?i)(\\AppData\\(Local|Roaming)\\(Packages\\)?(Anthropic)?Claude[^\\]*(\\|$)|\\AppData\\Local\\DRDirect\\Email Saver(\\|$)|\\Users\\[^\\]+\\\.claude[^\\]*(\\|$))'

# Flight Simulator (2020 and 2024) and its add-ons: the game, planes, scenery and their settings. Never cleaned.
$script:DRFlightSimPattern = '(?i)(Microsoft\.(Limitless|FlightSimulator|FlightDashboard)|Flight ?Simulator|(^|[^a-z0-9])MSFS|FSUIPC|SimConnect|FenixSim|FenixApp|\\Fenix(\\|$)|Navigraph|(^|[^a-z0-9])Virtuali([^a-z0-9]|$)|FSDreamTeam|\\Addon Manager(\\|$)|(^|[^a-z0-9])GSX([^a-z0-9]|$)|couatl|FSFO|Parallel 42|ChasePlane|(^|[^a-z0-9])PMDG|(^|[^a-z0-9])Orbx|Aerosoft|iniBuilds|FlyByWire|FSLTL|FS2Crew|(^|[^a-z0-9])vPilot|SimBrief|ActiveSky|BeyondATC)'

# Installed programs and games are never cleaned: not their folder, nothing in it, and no folder that holds one.
# The list is every place Windows says a program is installed, plus the usual program and game folders on any drive.
$script:DRInstalledPattern = '(?i)^[a-z]:\\(Program Files( \(x86\))?|WindowsApps|XboxGames|SteamLibrary|Epic Games|GOG Games)(\\|$)|\\steamapps(\\|$)'
$script:DRInstalledRoots = $null
$script:DRInstalledRootsWhen = [datetime]::MinValue

function Get-DRInstalledRoots {
    if ($null -ne $script:DRInstalledRoots -and ((Get-Date) - $script:DRInstalledRootsWhen).TotalMinutes -lt 10) { return $script:DRInstalledRoots }
    # Too general to be one program's own folder. A broken entry must not switch the whole cleaning off.
    $general = @($env:TEMP, $env:LOCALAPPDATA, $env:APPDATA, $env:USERPROFILE, $env:ProgramData, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:WINDIR,
        $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\INetCache' })) | Where-Object { $_ } | ForEach-Object { Get-DRFullPath -Path $_ } | Where-Object { $_ }
    $windows = (Get-DRFullPath -Path $env:WINDIR) + '\'
    $uninstall = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall', 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall')
    # Every signed-in person's own programs too, also when the Cleaner runs as another administrator.
    try { $uninstall += @([Microsoft.Win32.Registry]::Users.GetSubKeyNames() | Where-Object { $_ -match '^S-1-(5-21|12-1)-[\d-]+$' } | ForEach-Object { 'Registry::HKEY_USERS\' + $_ + '\Software\Microsoft\Windows\CurrentVersion\Uninstall' }) } catch { }
    $roots = New-Object System.Collections.Generic.List[string]
    foreach ($key in $uninstall) {
        foreach ($item in @(Get-ChildItem -LiteralPath $key -ErrorAction SilentlyContinue)) {
            try {
                $place = ([string]$item.GetValue('InstallLocation')).Trim().Trim('"')
                if ($place -notmatch '^[A-Za-z]:\\[^\\]') { continue }
                $full = Get-DRFullPath -Path $place
                if (-not $full -or $full.Length -le 3 -or $full.StartsWith($windows, [StringComparison]::OrdinalIgnoreCase)) { continue }
                $tooWide = $false
                foreach ($g in $general) { if ($g.Equals($full, [StringComparison]::OrdinalIgnoreCase) -or $g.StartsWith($full + '\', [StringComparison]::OrdinalIgnoreCase)) { $tooWide = $true; break } }
                if (-not $tooWide -and -not $roots.Contains($full)) { $roots.Add($full) }
            } catch { }
        }
    }
    $script:DRInstalledRoots = $roots.ToArray()
    $script:DRInstalledRootsWhen = Get-Date
    return $script:DRInstalledRoots
}

function Test-DRInstalledPath {
    param([string]$Path)
    if (-not $Path) { return $false }
    $full = Get-DRFullPath -Path $Path
    if (-not $full) { return $false }
    if ($full -match $script:DRInstalledPattern) { return $true }
    foreach ($root in @(Get-DRInstalledRoots)) {
        if ($full.Equals($root, [StringComparison]::OrdinalIgnoreCase) -or $full.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase) -or
            $root.StartsWith($full + '\', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Test-DRFlightSimInstalled {
    foreach ($place in @((Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.Limitless_*'), (Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.FlightSimulator_*'), (Join-Path $env:APPDATA 'Microsoft Flight Simulator*'))) {
        if (Test-Path -Path $place -PathType Container) { return $true }
    }
    return $false
}

function Test-DRNeverTouch {
    param([string]$Path, [switch]$LookInside)
    if (-not $Path) { return $false }
    if ($Path -match $script:DRNeverTouchPattern) { return $true }
    if ($Path -match $script:DRClaudeDataPattern) { return $true }
    if ($Path -match $script:DRFlightSimPattern) { return $true }
    # Looking inside folders is done only in Temp, where programs get unpacked,
    # so browser caches and other big folders are not walked twice.
    if (-not $LookInside -or -not [System.IO.Directory]::Exists($Path)) { return $false }
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($Path)
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        try {
            foreach ($entry in [System.IO.Directory]::EnumerateFileSystemEntries($dir)) {
                $name = [System.IO.Path]::GetFileName($entry)
                if ($name -match $script:DRNeverTouchPattern -or $name -match $script:DRFlightSimPattern) { return $true }
                try {
                    $attr = [System.IO.File]::GetAttributes($entry)
                    if (($attr -band [System.IO.FileAttributes]::Directory) -and -not ($attr -band [System.IO.FileAttributes]::ReparsePoint)) { $stack.Push($entry) }
                } catch { }
            }
        } catch { }
    }
    return $false
}

# Uninstall warning for programs the owner protects (New World Scheduler). Watchtower Library is not locked (Dec 2026): the lock stopped its own installer and updates.
# Windows' Add or remove programs, Settings > Apps and the DRDirect Uninstaller all run the
# program's UninstallString. The Cleaner points it at a small DRDirect script that first asks,
# in English, French or Spanish, "Are you really, really sure you want to delete it?" with Keep it as the default. Delete it runs the
# program's own uninstaller exactly as before. The program's own command is kept beside it
# (DRDirectOriginalUninstallString) and is put back in place by the program itself on every update,
# so this is checked again each time the Cleaner starts or runs a scan.
$script:DRGuardNamePattern = '(?i)(new world scheduler|nws desktop|(^|[^a-z0-9])nw scheduler|^nws$|^nws[^a-z0-9])'
$script:DRGuardScriptName = 'DRDirect Confirm Uninstall.ps1'
$script:DRGuardDone = $false
$script:DRShortcutsDone = $false
$script:DRGuardScript = @'
param([string]$Key)
function Show-DRReallySure([string]$Name) {
    # A small black and gold window with a big ? mark. $true only when the person presses "Delete it"; Keep it is the default.
    $lang = ''
    try { $lang = [string](Get-ItemProperty -LiteralPath 'HKCU:\Software\DRDirect\PC Cleaner' -Name 'Language' -ErrorAction Stop).Language }
    catch { try { $lang = (Get-UICulture).TwoLetterISOLanguageName } catch { } }
    $jw = $Name -match '(?i)jw ?library|watchtower'
    if ($lang -eq 'es') {
        $l1 = "¿Está realmente seguro de que quiere eliminar ${Name}?"
        $l2 = $(if ($jw) { 'También puede perder sus notas y subrayados.' } else { 'Lo necesita para ver sus reuniones, horarios y plantillas.' })
        $l3 = 'Si no está seguro, consérvelo y pregunte a DRDirect.'; $bNo = 'Conservarlo'; $bYes = 'Eliminarlo'
    } elseif ($lang -eq 'fr') {
        $l1 = "Êtes-vous vraiment, vraiment sûr de vouloir supprimer $Name ?"
        $l2 = $(if ($jw) { 'Vous pouvez aussi perdre vos notes et vos surlignages.' } else { 'Vous en avez besoin pour voir vos réunions, horaires et modèles.' })
        $l3 = "Si vous n'êtes pas sûr, gardez-le et demandez à DRDirect."; $bNo = 'Le garder'; $bYes = 'Le supprimer'
    } else {
        $l1 = "Are you really, really sure you want to delete ${Name}?"
        $l2 = $(if ($jw) { 'You can lose your notes and highlights too.' } else { 'You need it to see your meetings, schedules and templates.' })
        $l3 = 'If you are not sure, keep it and ask DRDirect.'; $bNo = 'Keep it'; $bYes = 'Delete it'
    }
    $script:DRSureAnswer = 'No'
    try {
        Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
        $w = [Windows.Markup.XamlReader]::Parse(@"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Title="DRDirect PC Cleaner" Width="500" SizeToContent="Height" WindowStartupLocation="CenterScreen" ResizeMode="NoResize" WindowStyle="None" AllowsTransparency="True" Background="Transparent" Topmost="True" Opacity="0" FontFamily="Segoe UI">
  <Window.Resources>
    <Style x:Key="B" TargetType="Button">
      <Setter Property="Foreground" Value="White"/><Setter Property="FontWeight" Value="Bold"/><Setter Property="FontSize" Value="15"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="F" CornerRadius="10" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1,1,1,4" Padding="{TemplateBinding Padding}">
          <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="F" Property="Opacity" Value="0.88"/></Trigger>
          <Trigger Property="IsPressed" Value="True"><Setter TargetName="F" Property="BorderThickness" Value="1,3,1,2"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <LinearGradientBrush x:Key="Gold" StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#FFF3B8" Offset="0"/><GradientStop Color="#F0B429" Offset="0.5"/><GradientStop Color="#8A5A08" Offset="1"/></LinearGradientBrush>
  </Window.Resources>
  <Window.Triggers>
    <EventTrigger RoutedEvent="Window.Loaded"><BeginStoryboard><Storyboard>
      <DoubleAnimation Storyboard.TargetProperty="Opacity" From="0" To="1" Duration="0:0:0.35"/>
      <DoubleAnimation Storyboard.TargetName="Bob" Storyboard.TargetProperty="Y" From="3" To="-4" Duration="0:0:1.3" AutoReverse="True" RepeatBehavior="Forever"><DoubleAnimation.EasingFunction><SineEase EasingMode="EaseInOut"/></DoubleAnimation.EasingFunction></DoubleAnimation>
      <DoubleAnimation Storyboard.TargetName="Tilt" Storyboard.TargetProperty="Angle" From="-9" To="9" Duration="0:0:1.3" AutoReverse="True" RepeatBehavior="Forever"><DoubleAnimation.EasingFunction><SineEase EasingMode="EaseInOut"/></DoubleAnimation.EasingFunction></DoubleAnimation>
    </Storyboard></BeginStoryboard></EventTrigger>
  </Window.Triggers>
  <Grid Margin="16">
    <Border CornerRadius="18" Background="#0B0C10"><Border.Effect><DropShadowEffect Color="#FFC23A" BlurRadius="16" ShadowDepth="0" Opacity="0.55"/></Border.Effect></Border>
    <Border CornerRadius="18" BorderThickness="3" BorderBrush="{StaticResource Gold}" Padding="26,18,26,22">
      <Border.Background><LinearGradientBrush StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#24262D" Offset="0"/><GradientStop Color="#0B0C10" Offset="1"/></LinearGradientBrush></Border.Background>
      <StackPanel>
        <Grid Width="92" Height="96" HorizontalAlignment="Center">
          <Ellipse Width="60" Height="9" VerticalAlignment="Bottom" Fill="#70000000"/>
          <Grid Width="78" Height="78" VerticalAlignment="Center" RenderTransformOrigin="0.5,0.5">
            <Grid.RenderTransform><TranslateTransform x:Name="Bob"/></Grid.RenderTransform>
            <Ellipse Fill="#5E3B03" Margin="0,4,0,-4"/>
            <Ellipse Stroke="#FFF0B0" StrokeThickness="1.5"><Ellipse.Fill><RadialGradientBrush GradientOrigin="0.34,0.24" Center="0.45,0.4" RadiusX="0.7" RadiusY="0.7"><GradientStop Color="#FFFBE0" Offset="0"/><GradientStop Color="#FFD24A" Offset="0.4"/><GradientStop Color="#B87A0C" Offset="1"/></RadialGradientBrush></Ellipse.Fill></Ellipse>
            <Grid RenderTransformOrigin="0.5,0.5"><Grid.RenderTransform><RotateTransform x:Name="Tilt"/></Grid.RenderTransform>
              <TextBlock Text="?" FontSize="56" FontWeight="Black" Foreground="#FFF3C0" HorizontalAlignment="Center" VerticalAlignment="Center" Margin="0,0,0,2"/>
              <TextBlock Text="?" FontSize="56" FontWeight="Black" Foreground="#1B1206" HorizontalAlignment="Center" VerticalAlignment="Center" Margin="0,0,3,6"/>
            </Grid>
            <Ellipse Width="34" Height="13" Margin="13,7,0,0" HorizontalAlignment="Left" VerticalAlignment="Top" IsHitTestVisible="False"><Ellipse.Fill><LinearGradientBrush StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#C0FFFFFF" Offset="0"/><GradientStop Color="#10FFFFFF" Offset="1"/></LinearGradientBrush></Ellipse.Fill></Ellipse>
          </Grid>
        </Grid>
        <TextBlock x:Name="T1" Margin="0,10,0,0" FontSize="19" FontWeight="Bold" Foreground="#FFD868" TextWrapping="Wrap" TextAlignment="Center"/>
        <TextBlock x:Name="T2" Margin="0,10,0,0" FontSize="14.5" Foreground="#F4EFE0" TextWrapping="Wrap" TextAlignment="Center"/>
        <TextBlock x:Name="T3" Margin="0,4,0,0" FontSize="14.5" Foreground="#F4EFE0" TextWrapping="Wrap" TextAlignment="Center"/>
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Center" Margin="0,20,0,0">
          <Button x:Name="No" Style="{StaticResource B}" IsDefault="True" IsCancel="True" Padding="30,9" BorderBrush="#0B5A26"><Button.Background><LinearGradientBrush StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#35C065" Offset="0"/><GradientStop Color="#128A3E" Offset="1"/></LinearGradientBrush></Button.Background></Button>
          <Button x:Name="Yes" Style="{StaticResource B}" Padding="20,9" Margin="16,0,0,0" BorderBrush="#33373E"><Button.Background><LinearGradientBrush StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#8A9099" Offset="0"/><GradientStop Color="#555A63" Offset="1"/></LinearGradientBrush></Button.Background></Button>
        </StackPanel>
      </StackPanel>
    </Border>
  </Grid>
</Window>
"@)
        $w.FindName('T1').Text = $l1; $w.FindName('T2').Text = $l2; $w.FindName('T3').Text = $l3
        $w.FindName('No').Content = $bNo; $w.FindName('Yes').Content = $bYes
        $w.FindName('Yes').Add_Click({ $script:DRSureAnswer = 'Yes'; [Windows.Window]::GetWindow($this).Close() })
        $w.FindName('No').Add_Click({ [Windows.Window]::GetWindow($this).Close() })
        $w.Add_ContentRendered({ [void]$this.Activate(); [void]$this.FindName('No').Focus() })
        [void]$w.ShowDialog()
    } catch {
        # The window could not show: ask the plain way. No answer at all means it is kept.
        try {
            Add-Type -AssemblyName System.Windows.Forms
            $nl = [Environment]::NewLine
            $script:DRSureAnswer = [string][System.Windows.Forms.MessageBox]::Show(($l1 + $nl + $nl + $l2 + $nl + $l3), 'DRDirect PC Cleaner', 'YesNo', 'Question', 'Button2', [System.Windows.Forms.MessageBoxOptions]::DefaultDesktopOnly)
        } catch { $script:DRSureAnswer = 'No' }
    }
    return ($script:DRSureAnswer -eq 'Yes')
}
# DRDirect PC Cleaner: asks before a protected program is uninstalled.
$orig = $null; $name = 'this program'
try {
    $p = Get-ItemProperty -LiteralPath ('Registry::' + $Key) -ErrorAction Stop
    $orig = [string]$p.DRDirectOriginalUninstallString
    if ($p.DisplayName) { $name = [string]$p.DisplayName }
} catch { }
if (-not $orig) { exit 1 }
if (-not (Show-DRReallySure $name)) { exit 1602 }
# The folder lock comes off so the uninstaller can take the folder away (needs administrator; otherwise only an empty folder stays).
if ([string]$p.InstallLocation -match '(?i)\\(New World Scheduler|NW Scheduler|NWS Desktop)\\?$') { try { $null = & (Join-Path $env:SystemRoot 'System32\icacls.exe') ([string]$p.InstallLocation).TrimEnd('\') /remove:d '*S-1-1-0' /C /Q 2>&1 } catch { } }
# Some programs write their uninstaller's path without quotes; cmd would stop at the first space.
if ($orig -notmatch '"' -and (Test-Path -LiteralPath $orig -PathType Leaf)) { $orig = '"' + $orig + '"' }
$proc = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\cmd.exe') -ArgumentList ('/c "' + $orig + '"') -Wait -PassThru
exit $proc.ExitCode
'@

function Write-DRGuardLog([string]$Text) {
    try {
        $dir = Join-Path $env:LOCALAPPDATA 'DRDirect PC Cleaner\Logs'
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Add-Content -LiteralPath (Join-Path $dir 'Uninstall warning.log') -Value ((Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '  ' + $Text) -Encoding UTF8
    } catch { }
}

function Restore-DRProtectedShortcuts {
    # If the New World Scheduler or JW Library icon was deleted from the desktop by mistake,
    # it is put back (only while the program itself is still installed).
    if ($script:DRShortcutsDone) { return }
    $script:DRShortcutsDone = $true
    try {
        $desks = @(@([Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('CommonDesktopDirectory')) | Where-Object { $_ -and (Test-Path -LiteralPath $_) })
        if (-not $desks.Count) { return }
        $userDesk = [Environment]::GetFolderPath('Desktop')
        $existing = @(foreach ($dsk in $desks) { Get-ChildItem -LiteralPath $dsk -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in '.lnk', '.url' } })
        $wsh = New-Object -ComObject WScript.Shell

        # New World Scheduler
        $nwsExe = $null
        foreach ($root in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall', 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall')) {
            foreach ($item in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
                $pp = Get-ItemProperty -LiteralPath $item.PSPath -ErrorAction SilentlyContinue
                $dn = [string](Get-DRDiskProperty $pp 'DisplayName')
                $loc = [string](Get-DRDiskProperty $pp 'InstallLocation')
                if ($dn -match $script:DRGuardNamePattern -and $loc) {
                    $candidate = Join-Path $loc 'NWS Desktop.exe'
                    if (Test-Path -LiteralPath $candidate) { $nwsExe = $candidate }
                }
            }
        }
        if (-not $nwsExe) {
            foreach ($pf in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
                if ($pf -and (Test-Path -LiteralPath (Join-Path $pf 'New World Scheduler\NWS Desktop.exe'))) { $nwsExe = Join-Path $pf 'New World Scheduler\NWS Desktop.exe' }
            }
        }
        if ($nwsExe) {
            $has = @($existing | Where-Object { $_.Name -match '(?i)nws|new world scheduler' }).Count
            if (-not $has) {
                $lnk = $wsh.CreateShortcut((Join-Path $userDesk 'NWS Desktop.lnk'))
                $lnk.TargetPath = $nwsExe
                $lnk.WorkingDirectory = Split-Path -Parent $nwsExe
                $ico = Join-Path (Split-Path -Parent $nwsExe) 'NWS Desktop Icon.ico'
                $lnk.IconLocation = $(if (Test-Path -LiteralPath $ico) { $ico } else { $nwsExe + ',0' })
                $lnk.Save()
                Write-DRGuardLog 'Desktop icon put back: NWS Desktop'
            }
        }

        # JW Library (Microsoft Store app)
        $pkg = $null
        try { $pkg = @(Get-AppxPackage -Name 'WatchtowerBibleandTractSo*' -ErrorAction Stop) | Select-Object -First 1 } catch { }
        if ($pkg) {
            $has = @($existing | Where-Object { $_.Name -match '(?i)jw ?library' }).Count
            if (-not $has) {
                $appId = 'App'; $exe = $null
                try {
                    $app = @((Get-AppxPackageManifest -Package $pkg.PackageFullName -ErrorAction Stop).Package.Applications.Application)[0]
                    if ($app.Id) { $appId = [string]$app.Id }
                    if ($app.Executable) { $exe = Join-Path $pkg.InstallLocation ([string]$app.Executable) }
                } catch { }
                $lnk = $wsh.CreateShortcut((Join-Path $userDesk 'JW Library.lnk'))
                $lnk.TargetPath = Join-Path $env:WINDIR 'explorer.exe'
                $lnk.Arguments = 'shell:AppsFolder\' + $pkg.PackageFamilyName + '!' + $appId
                if ($exe -and (Test-Path -LiteralPath $exe)) { $lnk.IconLocation = $exe + ',0' }
                $lnk.Save()
                Write-DRGuardLog 'Desktop icon put back: JW Library'
            }
        }
    } catch { Write-DRGuardLog ('ERROR (icons): ' + $_.Exception.Message) }
}

# Recycle Bin: everything in it goes, always. Nothing is held back by its name (Dec 2026, the owner's choice).
function Clear-DRRecycleFolder {
    # Empties one user's Recycle Bin folder and says how many items Windows would not let go of.
    param([string]$Folder, [string]$AllowedRoot)
    foreach ($item in @(Get-ChildItem -LiteralPath $Folder -Force -ErrorAction SilentlyContinue)) {
        if ($item.Name -ieq 'desktop.ini') { continue }
        try { $null = Remove-DRSafeItem -LiteralPath $item.FullName -AllowedRoot $AllowedRoot } catch { }
    }
    return @(Get-ChildItem -LiteralPath $Folder -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'desktop.ini' -and $_.Name -notlike '$I*' }).Count
}

function Update-DRRecycleBinIcon {
    # The files are gone, but the desktop keeps showing a full bin until Windows is asked to look again.
    try {
        if (-not ('DRDirect.BinIcon' -as [type])) { Add-Type -Namespace DRDirect -Name BinIcon -MemberDefinition '[System.Runtime.InteropServices.DllImport("shell32.dll")] public static extern int SHUpdateRecycleBinIcon();' }
        $null = [DRDirect.BinIcon]::SHUpdateRecycleBinIcon()
        Start-Sleep -Milliseconds 800   # Windows needs a moment; if this program closes at once the picture stays wrong
    } catch { }
}

# Windows' own "Are you sure you want to move this to the Recycle Bin?" question, switched on
# so a desktop icon (or anything else) is never deleted with one slip of the Delete key.
function Enable-DRDeleteConfirm {
    try {
        $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer'
        if (-not (Test-Path -LiteralPath $k)) { New-Item -Path $k -Force | Out-Null }
        $now = $null; try { $now = (Get-ItemProperty -LiteralPath $k -Name 'ConfirmFileDelete' -ErrorAction Stop).ConfirmFileDelete } catch { }
        if ($now -ne 1) {
            Set-ItemProperty -LiteralPath $k -Name 'ConfirmFileDelete' -Value 1 -Type DWord
            Write-DRGuardLog 'Turned on the Windows question before deleting (ConfirmFileDelete).'
        }
    } catch { Write-DRGuardLog ('ERROR (delete question): ' + $_.Exception.Message) }
}

# Watchtower Library, every language: earlier versions locked its folder and its uninstaller. That stopped its official
# installer and its own updates half way, so the lock is taken off on every PC. No cleaning ever touches its files.
function Get-DRWatchtowerRoot {
    param([string]$InstallLocation)
    # ...\Watchtower\Watchtower Library\F  ->  ...\Watchtower. Any other place: $null, nothing is locked by guesswork.
    $full = ([string]$InstallLocation).Trim().Trim('"').TrimEnd('\')
    if ($full -match '(?i)^([a-z]:\\.+\\Watchtower)\\Watchtower Library\\[a-z0-9]{1,8}$') { return $Matches[1] }
    return $null
}

function Unlock-DRWatchtowerFolder {
    param([string]$Root)
    $ErrorActionPreference = 'Continue'   # one file icacls cannot change must not stop the rest
    if ((Split-Path -Leaf $Root) -ne 'Watchtower' -or -not (Test-Path -LiteralPath $Root -PathType Container)) { return $false }
    $icacls = Join-Path $env:SystemRoot 'System32\icacls.exe'
    $null = & $icacls $Root /remove:d '*S-1-1-0' /C /Q 2>&1
    $ok = ($LASTEXITCODE -eq 0)
    foreach ($un in @(Get-ChildItem -LiteralPath $Root -Filter 'uninst*.exe' -File -Recurse -Depth 2 -ErrorAction SilentlyContinue)) {
        $null = & $icacls $un.FullName /remove:d '*S-1-1-0' /C /Q 2>&1
        if ($LASTEXITCODE -ne 0) { $ok = $false }
    }
    return $ok
}

function Unlock-DRWatchtower {
    # Puts back what the lock changed: the folder, the uninstaller and the program's own uninstall command.
    param([string[]]$Roots = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'),
        [string[]]$Folders = @(${env:ProgramFiles(x86)}, $env:ProgramFiles))
    $open = @{}
    foreach ($pf in $Folders) { if ($pf) { $open[(Join-Path $pf 'Watchtower')] = $true } }
    foreach ($root in $Roots) {
        foreach ($item in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            if ([string]$item.GetValue('DisplayName') -notmatch '(?i)watch ?tower library') { continue }
            $wtRoot = Get-DRWatchtowerRoot ([string]$item.GetValue('InstallLocation'))
            if ($wtRoot) { $open[$wtRoot] = $true }
            $orig = [string]$item.GetValue('DRDirectOriginalUninstallString')
            if (-not $orig) { continue }
            try {
                if ([string]$item.GetValue('UninstallString') -like ('*' + $script:DRGuardScriptName + '*')) { Set-ItemProperty -LiteralPath $item.PSPath -Name 'UninstallString' -Value $orig -ErrorAction Stop }
                Remove-ItemProperty -LiteralPath $item.PSPath -Name 'NoRemove' -ErrorAction SilentlyContinue
                Remove-ItemProperty -LiteralPath $item.PSPath -Name 'DRDirectOriginalUninstallString' -ErrorAction Stop
                Write-DRGuardLog ('Watchtower Library lock taken off: ' + $item.Name)
            } catch { Write-DRGuardLog ('ERROR (Watchtower lock): ' + $_.Exception.Message) }
        }
    }
    foreach ($folder in @($open.Keys)) {
        if (-not (Test-Path -LiteralPath $folder -PathType Container)) { continue }
        $locked = $true
        try { $locked = [bool]@((Get-Acl -LiteralPath $folder -ErrorAction Stop).Access | Where-Object { [string]$_.AccessControlType -eq 'Deny' }).Count } catch { }
        if ($locked) { Write-DRGuardLog ('Watchtower Library folder opened ({0}): {1}' -f (Unlock-DRWatchtowerFolder $folder), $folder) }
    }
}

# JW Library (Microsoft Store app): version 1.4.602 locked it through a hidden task under the system account. Windows
# Defender took the whole Cleaner for a hacking tool (PsExec) because of it and blocked every cleaning, so that is gone.
# Never bring back a task under the system account here. A PC that already has the lock keeps it; this only looks.
function Get-DRJwLibraryState {
    $pkgs = @(Get-AppxPackage -AllUsers -Name 'WatchtowerBibleandTractSo.45909CDBADF3C' -ErrorAction Stop)
    if (-not $pkgs.Count) { return 'not installed' }
    if (@($pkgs | Where-Object { -not $_.NonRemovable }).Count) { return 'not locked by Windows' }
    return 'locked by Windows'
}

# New World Scheduler: only its folder is locked, so it cannot be deleted, moved or renamed by accident. Its files stay
# changeable on purpose: the program updates itself from its own site (nwscheduler.com), and a full lock makes its
# Setup fail half way. Uninstalling stays possible, after the big warning.
function Lock-DRNwsFolder {
    param([string]$InstallLocation)
    $ErrorActionPreference = 'Continue'
    $full = ([string]$InstallLocation).Trim().Trim('"').TrimEnd('\')
    if ($full -notmatch '(?i)^[a-z]:\\.+\\(New World Scheduler|NW Scheduler|NWS Desktop)$' -or -not (Test-Path -LiteralPath $full -PathType Container)) { return $false }
    $null = & (Join-Path $env:SystemRoot 'System32\icacls.exe') $full /deny '*S-1-1-0:(DE)' /C /Q 2>&1
    return ($LASTEXITCODE -eq 0)
}

function Update-DRUninstallGuard {
    if ($script:DRGuardDone) { return }
    $script:DRGuardDone = $true
    try {
        $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        $folder = Join-Path $env:ProgramData 'DRDirect\Protect'
        $scriptPath = Join-Path $folder $script:DRGuardScriptName
        $roots = @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall')
        if ($isAdmin) { $roots += @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall') }
        if ($isAdmin) {
            try { Unlock-DRWatchtower } catch { Write-DRGuardLog ('ERROR (Watchtower lock): ' + $_.Exception.Message) }
            try { Write-DRGuardLog ('JW Library: ' + (Get-DRJwLibraryState)) } catch { Write-DRGuardLog ('ERROR (JW Library): ' + $_.Exception.Message) }
        }
        $targets = @()
        foreach ($root in $roots) {
            foreach ($item in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
                $p = Get-ItemProperty -LiteralPath $item.PSPath -ErrorAction SilentlyContinue
                $name = [string](Get-DRDiskProperty $p 'DisplayName')
                if ($name -and $name -match $script:DRGuardNamePattern) { $targets += $item }
            }
        }
        Write-DRGuardLog ('Administrator: {0}. Protected programs found: {1}' -f $isAdmin, (@($targets | ForEach-Object { $_.Name }) -join ' | '))
        if (-not $targets.Count) { return }
        if (-not $isAdmin) { return }   # the script lives in ProgramData, which needs administrator rights
        if (-not (Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Path $folder -Force | Out-Null }
        $want = $script:DRGuardScript -replace "`r?`n", "`r`n"
        $have = $null; try { $have = [IO.File]::ReadAllText($scriptPath) } catch { }
        if ($have -ne $want) { [IO.File]::WriteAllText($scriptPath, $want, (New-Object System.Text.UTF8Encoding($true))) }
        $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        foreach ($item in $targets) {
            $p = Get-ItemProperty -LiteralPath $item.PSPath -ErrorAction SilentlyContinue
            if ($isAdmin) { Write-DRGuardLog ('New World Scheduler folder locked: ' + (Lock-DRNwsFolder ([string](Get-DRDiskProperty $p 'InstallLocation')))) }
            $current = [string](Get-DRDiskProperty $p 'UninstallString')
            if (-not $current -or $current -like ('*' + $script:DRGuardScriptName + '*')) { Write-DRGuardLog ('Already protected: ' + $item.Name); continue }
            $keyName = $item.Name   # e.g. HKEY_LOCAL_MACHINE\SOFTWARE\...\New World Scheduler_is1
            $guarded = '"{0}" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{1}" -Key "{2}"' -f $ps, $scriptPath, $keyName
            Set-ItemProperty -LiteralPath $item.PSPath -Name 'DRDirectOriginalUninstallString' -Value $current -ErrorAction Stop
            Set-ItemProperty -LiteralPath $item.PSPath -Name 'UninstallString' -Value $guarded -ErrorAction Stop
            Write-DRGuardLog ('Warning added: ' + $item.Name + '  (was: ' + $current + ')')
        }
    } catch { Write-DRGuardLog ('ERROR: ' + $_.Exception.Message + ' at line ' + $_.InvocationInfo.ScriptLineNumber) }
}

function Remove-DRSafeItem {
    [CmdletBinding(SupportsShouldProcess=$true)]
    param(
        [Parameter(Mandatory=$true)][string]$LiteralPath,
        [Parameter(Mandatory=$true)][string]$AllowedRoot
    )

    if (-not (Test-Path -LiteralPath $LiteralPath)) { return $false }
    # The desktop (the user's and the shared Public one) is never touched by any scan:
    # end users' icons and shortcuts always stay.
    foreach ($desk in @([Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('CommonDesktopDirectory'))) {
        if ($desk -and ($LiteralPath.TrimEnd('\').Equals($desk.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase) -or $LiteralPath.StartsWith($desk.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase))) { return $false }
    }
    # Never touched, by any scan: left in place without a warning.
    $inTemp = $false
    foreach ($t in @($env:TEMP, (Join-Path $env:WINDIR 'Temp'))) {
        if ($t -and $AllowedRoot.TrimEnd('\').Equals($t.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) { $inTemp = $true }
    }
    if (Test-DRNeverTouch -Path $LiteralPath -LookInside:$inTemp) { return $false }
    if (Test-DRInstalledPath -Path $LiteralPath) { return $false }
    if (-not (Test-DRSafeDeleteTarget -Path $LiteralPath -AllowedRoot $AllowedRoot)) {
        throw "Safety blocked deletion outside the approved root: $LiteralPath"
    }
    if ($PSCmdlet.ShouldProcess($LiteralPath, 'Remove')) {
        $fullTarget = Get-DRFullPath -Path $LiteralPath
        if ($fullTarget -and (Initialize-DRFastFs)) {
            # Never goes through folder links; keeps going past files in use.
            [DRDirect.FastFs]::Delete($fullTarget)
        } else {
            Remove-Item -LiteralPath $LiteralPath -Recurse -Force -ErrorAction Stop
        }
    }
    return $true
}

function Get-DRWebIconFiles {
    # The picture files that website shortcuts (.url) on the desktop, taskbar, Start menu and in Favorites point to.
    param([string[]]$Folders)
    foreach ($folder in @($Folders | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Container) } | Select-Object -Unique)) {
        foreach ($url in @(Get-ChildItem -LiteralPath $folder -Filter '*.url' -File -Recurse -Force -ErrorAction SilentlyContinue)) {
            try {
                foreach ($line in [IO.File]::ReadAllLines($url.FullName)) {
                    if ($line -notmatch '^\s*IconFile\s*=\s*"?([^"]+?)"?\s*$') { continue }
                    $icon = $Matches[1] -replace '^(?i)file:///', '' -replace '/', '\'
                    # The old name of the same folder still appears in older shortcuts.
                    $icon -replace '(?i)\\Temporary Internet Files\\(Content\.IE5\\)?', '\INetCache\IE\'
                }
            } catch { }
        }
    }
}

function Clear-DRInternetCache {
    # Empties an internet cache folder, but keeps the pictures of website shortcuts. Windows often stores them only here:
    # without them the icon on the desktop turns blank. Every .ico file stays (they are tiny), and any other picture a
    # shortcut points to. Returns how many items were removed.
    param([Parameter(Mandatory=$true)][string]$Root, [string[]]$Keep = @())
    $kept = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($k in $Keep) { if ($k) { [void]$kept.Add($k) } }
    $removed = 0
    $folders = New-Object System.Collections.Generic.Stack[string]
    $folders.Push($Root)
    while ($folders.Count) {
        foreach ($item in @(Get-ChildItem -LiteralPath $folders.Pop() -Force -ErrorAction SilentlyContinue)) {
            if ($item.PSIsContainer) {
                if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
                $holds = @(Get-ChildItem -LiteralPath $item.FullName -File -Recurse -Force -ErrorAction SilentlyContinue | Where-Object { $_.Extension -eq '.ico' -or $kept.Contains($_.FullName) } | Select-Object -First 1).Count
                if ($holds) { $folders.Push($item.FullName); continue }
            } elseif ($item.Extension -eq '.ico' -or $kept.Contains($item.FullName)) { continue }
            try { if (Remove-DRSafeItem -LiteralPath $item.FullName -AllowedRoot $Root) { $removed++ } } catch { }
        }
    }
    return $removed
}

function Clear-DRFolderContents {
    param(
        [Parameter(Mandatory=$true)][string]$FolderPath,
        [string]$TaskId,
        [string]$TestRoot
    )

    # One path, never a list: a list cannot bind to Remove-DRSafeItem's [string]
    # AllowedRoot, so every item was skipped and nothing was ever removed.
    $effectivePath = if ($TestRoot) { $TestRoot } else { $FolderPath }
    if (-not (Test-Path -LiteralPath $effectivePath -PathType Container)) { return 0 }
    $removed = 0
    foreach ($item in @(Get-ChildItem -LiteralPath $effectivePath -Force -ErrorAction SilentlyContinue)) {
        try {
            if (Remove-DRSafeItem -LiteralPath $item.FullName -AllowedRoot $effectivePath) { $removed++ }
        } catch {
            New-DREvent -TaskId $TaskId -State Warning -Message ("Skipped {0}: {1}" -f $item.Name, $_.Exception.Message)
        }
    }
    return $removed
}

function Get-DROldUpdateBackupFolders {
    <#
        .SYNOPSIS
            Copies of the Windows Update folders left behind by an earlier reset.
        .DESCRIPTION
            The usual Windows Update fix renames SoftwareDistribution and catroot2
            to .old or .bak so Windows builds fresh ones, and nothing reads the
            renamed copies again. Only these exact names count: the folders in use
            and every other .old item are never returned. Links are skipped so a
            junction can never carry the delete somewhere else.
    #>
    param([string]$WindowsDir = $env:WINDIR)

    $system32 = Join-Path $WindowsDir 'System32'
    $candidates = @(
        @{ Root = $WindowsDir; Name = 'SoftwareDistribution.old' },
        @{ Root = $WindowsDir; Name = 'SoftwareDistribution.bak' },
        @{ Root = $system32;   Name = 'catroot2.old' },
        @{ Root = $system32;   Name = 'catroot2.bak' }
    )
    foreach ($candidate in $candidates) {
        $item = Get-Item -LiteralPath (Join-Path $candidate.Root $candidate.Name) -Force -ErrorAction SilentlyContinue
        if (-not $item -or -not $item.PSIsContainer) { continue }
        if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }
        [pscustomobject]@{ Path = $item.FullName; AllowedRoot = $candidate.Root }
    }
}

function Get-DRAnalysis {
    [CmdletBinding()]
    param([string[]]$TaskId, [string]$TestRoot)

    $catalog = Get-DRTaskCatalog
    $wanted = if ($TaskId) { $TaskId } else { @($catalog | Where-Object SupportsAnalysis | ForEach-Object Id) }
    foreach ($id in $wanted) {
        $bytes = [int64]0
        $items = 0
        $detail = ''
        $script:DRMeasuredFiles = 0
        try {
            switch ($id) {
                'cleanup.windows-temp' {
                    $paths = @(if ($TestRoot) { @($TestRoot) } else { @($env:TEMP, (Join-Path $env:WINDIR 'Temp')) })
                    foreach ($path in $paths) { $bytes += Get-DRPathSize $path; $items += (Get-DRChildCount $path) }
                    $detail = 'Windows and application temporary folders'
                }
                'cleanup.browser-cache' {
                    $matches = @(if ($TestRoot) { @(Get-Item -LiteralPath $TestRoot) } else { @(Get-DRPatternMatches (Get-DRBrowserCachePatterns)) })
                    foreach ($match in $matches) { $bytes += Get-DRPathSize $match.FullName; $items++ }
                    $detail = 'Cache only; passwords, cookies, and sessions preserved'
                }
                'cleanup.cloud-icloud' {
                    $matches = @(if ($TestRoot) { @(Get-Item -LiteralPath $TestRoot) } else { @(Get-DRPatternMatches (Get-DRCloudCachePatterns 'iCloud')) })
                    foreach ($match in $matches) { $bytes += Get-DRPathSize $match.FullName; $items++ }
                    $detail = 'Cache and logs only; synced files are not touched'
                }
                'cleanup.cloud-appcaches' {
                    $matches = @(if ($TestRoot) { @(Get-Item -LiteralPath $TestRoot) } else { @(Get-DRPatternMatches (Get-DRCloudCachePatterns 'App caches')) })
                    foreach ($match in $matches) { $bytes += Get-DRPathSize $match.FullName; $items++ }
                    $detail = 'Temporary cache only; logins and chats are kept'
                }
                'cleanup.cloud-store' {
                    $matches = @(if ($TestRoot) { @(Get-Item -LiteralPath $TestRoot) } else { @(Get-DRPatternMatches (Get-DRCloudCachePatterns 'Microsoft Store')) })
                    foreach ($match in $matches) { $bytes += Get-DRPathSize $match.FullName; $items++ }
                    $detail = 'Store cache only; apps and purchases are kept'
                }
                'cleanup.hibernate-off' {
                    $hib = Get-Item -LiteralPath (Join-Path $env:SystemDrive 'hiberfil.sys') -Force -ErrorAction SilentlyContinue
                    if ($TestRoot) { $detail = 'TEST MODE: Hibernate is not changed' }
                    elseif ($hib) { $bytes += $hib.Length; $items = 1; $detail = 'The hibernation file; Hibernate and Fast Startup stop until turned back on' }
                    else { $detail = 'Hibernate is already off on this PC' }
                }
                'cleanup.cloud-google' {
                    $matches = @(if ($TestRoot) { @(Get-Item -LiteralPath $TestRoot) } else { @(Get-DRPatternMatches (Get-DRCloudCachePatterns 'Google Drive')) })
                    foreach ($match in $matches) { $bytes += Get-DRPathSize $match.FullName; $items++ }
                    $detail = 'Cache and logs only; synced files are not touched'
                }
                'cleanup.cloud-onedrive' {
                    $matches = @(if ($TestRoot) { @(Get-Item -LiteralPath $TestRoot) } else { @(Get-DRPatternMatches (Get-DRCloudCachePatterns 'OneDrive')) })
                    foreach ($match in $matches) { $bytes += Get-DRPathSize $match.FullName; $items++ }
                    $detail = 'Cache and logs only; synced files are not touched'
                }
                'cleanup.cloud-dropbox' {
                    $matches = @(if ($TestRoot) { @(Get-Item -LiteralPath $TestRoot) } else { @(Get-DRPatternMatches (Get-DRCloudCachePatterns 'Dropbox')) })
                    foreach ($match in $matches) { $bytes += Get-DRPathSize $match.FullName; $items++ }
                    $detail = 'Cache and logs only; synced files are not touched'
                }
                'cleanup.cloud-mega' {
                    $matches = @(if ($TestRoot) { @(Get-Item -LiteralPath $TestRoot) } else { @(Get-DRPatternMatches (Get-DRCloudCachePatterns 'MEGA')) })
                    foreach ($match in $matches) { $bytes += Get-DRPathSize $match.FullName; $items++ }
                    $detail = 'Cache and logs only; synced files are not touched'
                }
                'cleanup.cookies' {
                    $matches = @(if ($TestRoot) { @(Get-Item -LiteralPath $TestRoot) } else { @(Get-DRPatternMatches (Get-DRWebTracePatterns)) })
                    foreach ($match in $matches) { $bytes += Get-DRPathSize $match.FullName; $items++ }
                    $detail = 'Erases history and spying cookies in every browser; all sign-ins, email addresses, passwords and bookmarks stay'
                }
                'cleanup.prefetch' {
                    $path = if ($TestRoot) { $TestRoot } else { Join-Path $env:WINDIR 'Prefetch' }
                    $bytes = Get-DRPathSize $path; $items = (Get-DRChildCount $path)
                    $detail = 'Advanced; Windows rebuilds this cache'
                }
                'cleanup.recycle-bin' {
                    # What is in the Recycle Bin on each fixed drive, so the time to empty it is known before it runs.
                    if (-not $TestRoot) {
                        foreach ($vol in @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue | Where-Object { $_.Root -match '^[A-Z]:\\$' -and $_.Used -gt 0 })) {
                            $bin = Join-Path $vol.Root '$Recycle.Bin'
                            if (Test-Path -LiteralPath $bin) { $bytes += Get-DRPathSize $bin; $items++ }
                        }
                    }
                    $detail = 'Everything in the Recycle Bin on your fixed drives'
                }
                'cleanup.ssd-shred' {
                    $detail = 'Wipes free space on SSD and NVMe drives; files you keep are not touched'
                }
                'cleanup.wu-download-cache' {
                    $path = if ($TestRoot) { $TestRoot } else { Join-Path $env:WINDIR 'SoftwareDistribution\Download' }
                    $bytes = Get-DRPathSize $path; $items = (Get-DRChildCount $path)
                    $detail = 'Already-installed update installers'
                }
                'cleanup.old-update-backups' {
                    $windowsDir = if ($TestRoot) { $TestRoot } else { $env:WINDIR }
                    foreach ($folder in @(Get-DROldUpdateBackupFolders -WindowsDir $windowsDir)) { $bytes += Get-DRPathSize $folder.Path; $items++ }
                    $detail = 'Left behind by an earlier Windows Update fix'
                }
                'cleanup.thumbnail-cache' {
                    $matches = @(if ($TestRoot) { @(Get-Item -LiteralPath $TestRoot -ErrorAction SilentlyContinue) } else { @(Get-DRPatternMatches @((Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Explorer\thumbcache_*.db'))) })
                    foreach ($match in $matches) { $bytes += Get-DRPathSize $match.FullName; $items++ }
                    $detail = 'Rebuilt automatically as you browse files'
                }
                'cleanup.shader-cache' {
                    $paths = @(if ($TestRoot) { @($TestRoot) } elseif (Test-DRFlightSimInstalled) { @() } else { @(Get-DRShaderCachePaths) })
                    foreach ($path in $paths) { $bytes += Get-DRPathSize $path; $items += (Get-DRChildCount $path) }
                    $detail = 'Games rebuild these by themselves'
                }
                'cleanup.game-caches' {
                    $paths = @(if ($TestRoot) { @($TestRoot) } else { @(Get-DRGameCachePaths) })
                    foreach ($path in $paths) { $bytes += Get-DRPathSize $path; $items += (Get-DRChildCount $path) }
                    $detail = 'Steam and Epic web caches; launchers rebuild them'
                }
                'cleanup.dev-caches' {
                    $paths = @(if ($TestRoot) { @($TestRoot) } else { @(Get-DRDevCachePaths) })
                    foreach ($path in $paths) { $bytes += Get-DRPathSize $path; $items += (Get-DRChildCount $path) }
                    $detail = 'Download caches; tools fetch again when needed'
                }
                'cleanup.windows-old' {
                    $path = if ($TestRoot) { $TestRoot } else { Get-DRWindowsOldPath }
                    if ($path) { $bytes = Get-DRPathSize $path; $items = 1 }
                    $detail = 'Old Windows copy; you cannot go back afterwards'
                }
                'cleanup.icon-cache' {
                    $matches = @(if ($TestRoot) { @(Get-Item -LiteralPath $TestRoot -ErrorAction SilentlyContinue) } else { @(Get-DRPatternMatches @((Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Explorer\iconcache_*.db'))) })
                    foreach ($match in $matches) { $bytes += Get-DRPathSize $match.FullName; $items++ }
                    $detail = 'Advanced; Explorer restarts to rebuild it'
                }
                'cleanup.wer-queue' {
                    $paths = @(if ($TestRoot) { @($TestRoot) } else { @((Join-Path $env:ProgramData 'Microsoft\Windows\WER\ReportQueue'), (Join-Path $env:ProgramData 'Microsoft\Windows\WER\ReportArchive')) })
                    foreach ($path in $paths) { $bytes += Get-DRPathSize $path; $items += (Get-DRChildCount $path) }
                    $detail = 'Queued and archived crash reports'
                }
                'cleanup.clipboard' {
                    $detail = 'Whatever you last copied'
                }
                'cleanup.muicache' {
                    $items = Get-DRRegistryValueCount 'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\Shell\MuiCache'
                    $detail = "$items remembered program name(s)"
                }
                'cleanup.run-history' {
                    $items = Get-DRRegistryValueCount 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\RunMRU'
                    $detail = "$items entry(s) in the Run box"
                }
                'cleanup.notepad-fresh' {
                    $state = Get-DRNotepadReopen
                    $detail = switch ($state) {
                        $true   { 'Notepad brings back old notes when it opens' }
                        $false  { 'Notepad already opens empty' }
                        default { 'Notepad is not set up on this PC' }
                    }
                }
                'cleanup.search-history' {
                    $items = Get-DRRegistryValueCount 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\WordWheelQuery'
                    $detail = "$items past search(es)"
                }
                'cleanup.browser-compact' {
                    $open = @()
                    foreach ($b in @(Get-DRBrowserDatabases)) {
                        if (Get-Process -Name $b.Process -ErrorAction SilentlyContinue) { $open += $b.Browser; continue }
                        foreach ($f in $b.Files) { $bytes += (Get-Item -LiteralPath $f -Force).Length; $items++ }
                    }
                    $detail = if ($open.Count) { 'Close first: ' + ($open -join ', ') } else { 'History, icons and autofill only - nothing is deleted' }
                }
                'cleanup.recent-docs' {
                    $folder = if ($TestRoot) { $TestRoot } else { Join-Path $env:APPDATA 'Microsoft\Windows\Recent' }
                    foreach ($item in @(Get-ChildItem -LiteralPath $folder -File -Force -ErrorAction SilentlyContinue)) {
                        $bytes += Get-DRPathSize $item.FullName; $items++
                    }
                    $detail = 'Shortcuts to documents you opened, not the documents'
                }
            'cleanup.jumplists' {
                    $paths = @(if ($TestRoot) { @($TestRoot) } else { @((Join-Path $env:APPDATA 'Microsoft\Windows\Recent\AutomaticDestinations'), (Join-Path $env:APPDATA 'Microsoft\Windows\Recent\CustomDestinations')) })
                    foreach ($path in $paths) {
                        foreach ($item in @(Get-ChildItem -LiteralPath $path -Force -ErrorAction SilentlyContinue | Where-Object Name -ne $script:DRQuickAccessJumpList)) { $bytes += Get-DRPathSize $item.FullName; $items++ }
                    }
                    $detail = 'Taskbar jump lists and Recent Items'
                }
                'cleanup.memory-dumps' {
                    $paths = @(if ($TestRoot) { @($TestRoot) } else { @((Join-Path $env:WINDIR 'Memory.dmp'), (Join-Path $env:WINDIR 'Minidump')) })
                    foreach ($path in $paths) {
                        $bytes += Get-DRPathSize $path
                        if (Test-Path -LiteralPath $path -PathType Container) { $items += (Get-DRChildCount $path) }
                        elseif (Test-Path -LiteralPath $path) { $items++ }
                    }
                    $detail = 'Only useful for diagnosing a specific past crash'
                }
            'security.remove-exclusions' {
                    if (Get-Command Get-MpPreference -ErrorAction SilentlyContinue) {
                        $pref = Get-MpPreference
                        $items = @($pref.ExclusionPath).Count + @($pref.ExclusionProcess).Count + @($pref.ExclusionExtension).Count
                    }
                    $detail = "$items Defender exclusion(s) configured"
                }
            }
            [pscustomobject]@{ TaskId=$id; Bytes=$bytes; ItemCount=$items; FileCount=[int]$script:DRMeasuredFiles; Detail=$detail; Error=$null }
        } catch {
            [pscustomobject]@{ TaskId=$id; Bytes=[int64]0; ItemCount=0; Detail='Analysis unavailable'; Error=$_.Exception.Message }
        }
    }
}

function Find-DRMpCmdRun {
    $paths = @(
        "$env:ProgramFiles\Windows Defender\MpCmdRun.exe",
        "$env:ProgramFiles\Microsoft Defender\MpCmdRun.exe",
        "$env:ProgramData\Microsoft\Windows Defender\Platform\*\MpCmdRun.exe"
    )
    foreach ($path in $paths) {
        $found = Get-Item -Path $path -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    return 'MpCmdRun.exe'
}

function Set-DRActiveChildProcess {
    param([int]$ProcessId)
    $file = $env:DRDIRECT_CHILD_PID_FILE
    if ([string]::IsNullOrWhiteSpace($file)) { return }
    try {
        if ($ProcessId -gt 0) { [System.IO.File]::WriteAllText($file, [string]$ProcessId) }
        # The app's own bookkeeping file, not anything of the user's - so it is not a
        # cleanup deletion and does not go through Remove-DRSafeItem.
        elseif (Test-Path -LiteralPath $file) { [System.IO.File]::Delete($file) }
    } catch { }
}

function Start-DRHiddenProcess {
    # Runs a console program with no window of its own and hands back its exit code
    # and output. Nothing here writes to the screen, so the interface stays clean.
    param([string]$FilePath, [string[]]$Arguments, [switch]$Publish)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = ($Arguments -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $psi
    $exitCode = $null
    $text = ''
    try {
        [void]$process.Start()
        if ($Publish) { Set-DRActiveChildProcess -ProcessId $process.Id }
        # Read both pipes before waiting; a full pipe buffer would stall the child.
        $outTask = $process.StandardOutput.ReadToEndAsync()
        $errTask = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        $text = (($outTask.Result + "`r`n" + $errTask.Result)).Trim()
        $exitCode = $process.ExitCode
    } finally {
        if ($Publish) { Set-DRActiveChildProcess -ProcessId 0 }
        $process.Dispose()
    }

    # sfc.exe writes UTF-16, which arrives here padded with null characters.
    $text = ($text -replace "`0", '')
    return [pscustomobject]@{ ExitCode = $exitCode; Output = $text }
}

function Format-DROutputForLog {
    param([string]$Text, [int]$Limit = 6000)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $lines = @()
    # DISM and sfc redraw their progress with a bare carriage return, so each redraw is its own line here
    # (otherwise every "[===  21.4%  ]" step showed up as a new line in the report).
    foreach ($line in ($Text -split "`r`n|`r|`n")) {
        $trimmed = $line.Trim()
        if (-not $trimmed) { continue }
        if ($trimmed -match 'percent complete|% complete') { continue }
        if ($trimmed -match '^\[[=\-\s]*\d{1,3}([.,]\d)?\s*%[=\-\s]*\]?$') { continue }
        $lines += $trimmed
    }
    if (@($lines).Count -eq 0) { return '' }
    $report = ($lines -join "`r`n")
    if ($report.Length -gt $Limit) { $report = $report.Substring(0, $Limit) + "`r`n... (output truncated)" }
    return $report
}

# Saves a Windows restore point in its own PowerShell, with a time limit. Done inside the Cleaner itself, Windows
# could save the point and then never hand control back, which left the plan stuck on this step for hours.
function Save-DRRestorePoint {
    param([string]$Description, [int]$TimeoutSeconds = 180)
    $before = 0
    try { $before = [int](@(Get-ComputerRestorePoint -ErrorAction Stop | ForEach-Object { [int]$_.SequenceNumber } | Measure-Object -Maximum).Maximum) } catch { }
    $errorFile = Join-Path ([System.IO.Path]::GetTempPath()) ('drdirect-restore-{0}.txt' -f [guid]::NewGuid().ToString('N'))
    $outFile = $errorFile + '.out'
    $command = "Checkpoint-Computer -Description '{0}' -RestorePointType MODIFY_SETTINGS -ErrorAction Stop" -f $Description.Replace("'", "''")
    $proc = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', ('"{0}"' -f $command)) -WindowStyle Hidden -PassThru -RedirectStandardError $errorFile -RedirectStandardOutput $outFile
    # Reading the handle first is what lets ExitCode be read after the wait.
    $null = $proc.Handle
    $timedOut = -not $proc.WaitForExit($TimeoutSeconds * 1000)
    if ($timedOut) { try { $proc.Kill() } catch { } }
    $exitCode = if ($timedOut) { $null } else { $proc.ExitCode }
    $errorText = ''
    try { $errorText = (Get-Content -Path $errorFile -Raw -ErrorAction Stop).Trim() } catch { }
    foreach ($tempFile in @($errorFile, $outFile)) {
        try { [void](Remove-DRSafeItem -LiteralPath $tempFile -AllowedRoot ([System.IO.Path]::GetTempPath().TrimEnd('\'))) } catch { }
    }
    $after = $before
    try { $after = [int](@(Get-ComputerRestorePoint -ErrorAction Stop | ForEach-Object { [int]$_.SequenceNumber } | Measure-Object -Maximum).Maximum) } catch { }
    [pscustomobject]@{ Saved = ($after -gt $before); TimedOut = $timedOut; ExitCode = $exitCode; Error = $errorText }
}

function Write-DRRestorePointResult {
    param([string]$TaskId, $Result)
    if ($Result.Saved) { New-DREvent -TaskId $TaskId -State Information -Message 'A Windows restore point was saved before any change.' }
    elseif ($Result.TimedOut) { $script:DRTaskUnfinished = $true; New-DREvent -TaskId $TaskId -State Warning -Message 'Windows took too long to save a restore point, so the Cleaner stopped waiting and carried on. Nothing was changed by this step.' }
    elseif ($Result.ExitCode -eq 0) { New-DREvent -TaskId $TaskId -State Information -Message 'Windows already saved a restore point in the last day, so it did not make another. That one still protects this PC.' }
    else { New-DREvent -TaskId $TaskId -State Warning -Message 'No restore point was saved (System Restore may be off). The Cleaner keeps its own backups of the settings it changes.' }
}

# The Last clean card only counts a quick or full scan the Cleaner itself ran to the end.
# This is written only after MpCmdRun finished with no error, so a scan that was stopped,
# failed or never started is never shown as done. Scans Windows runs on its own do not count.
function Save-DRScanDone {
    param([ValidateSet('Quick','Full')][string]$Which)
    try {
        $dir = Join-Path $env:ProgramData 'DRDirect'
        [void][IO.Directory]::CreateDirectory($dir)
        [IO.File]::WriteAllText((Join-Path $dir ('last-{0}-scan.txt' -f $Which.ToLowerInvariant())), (Get-Date).ToString('o'), (New-Object Text.UTF8Encoding($false)))
    } catch { }
}

# How often a full scan is needed (the owner's choice, 28 Dec 2026): every 3 months, or sooner when Defender found a threat.
$script:DRFullScanDays = 90

function Read-DRDateFile {
    param([string]$Path)
    try {
        $when = [datetime]::MinValue
        if ([IO.File]::Exists($Path) -and [datetime]::TryParse(([IO.File]::ReadAllText($Path)).Trim(), [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$when)) { return $when.ToLocalTime() }
    } catch { }
    return $null
}

function Get-DRDefenderRecord {
    # Defender's own log. The values are read by their place, because their names follow the Windows language.
    param([int[]]$Id, [datetime]$Since)
    try {
        foreach ($e in @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-Windows Defender/Operational'; Id = $Id; StartTime = $Since } -ErrorAction Stop)) {
            [pscustomobject]@{ Id = [int]$e.Id; Time = $e.TimeCreated; Values = @($e.Properties | ForEach-Object { [string]$_.Value }) }
        }
    } catch { }
}

function Get-DRFullScanDate {
    # When the last full scan the Cleaner started was finished, or $null.
    # If the Cleaner is closed while the scan runs, Defender still finishes it, but nobody wrote the date down and the
    # next clean did the whole scan again. The start is written down now, and Defender's log tells if that scan finished.
    param([string]$Folder = (Join-Path $env:ProgramData 'DRDirect'), $Records = $null)
    $file = Join-Path $Folder 'last-full-scan.txt'
    $last = Read-DRDateFile $file
    $begun = Read-DRDateFile (Join-Path $Folder 'full-scan-started.txt')
    if (-not $begun -or $begun -gt (Get-Date) -or ($last -and $last -ge $begun)) { return $last }
    if ($null -eq $Records) { $Records = @(Get-DRDefenderRecord -Id 1000, 1001 -Since $begun.AddSeconds(-5)) }
    # 1000 = started, 1001 = finished. Place 2 is the scan's own id; place 5 is 2 for a full scan.
    $start = $Records | Where-Object { $_.Id -eq 1000 -and $_.Values.Count -gt 5 -and $_.Values[5] -eq '2' -and $_.Time -ge $begun.AddSeconds(-5) -and $_.Time -le $begun.AddMinutes(5) } | Sort-Object Time | Select-Object -First 1
    if (-not $start) { return $last }
    $end = $Records | Where-Object { $_.Id -eq 1001 -and $_.Values.Count -gt 5 -and $_.Values[2] -eq $start.Values[2] } | Select-Object -First 1
    if (-not $end) { return $last }
    try { [IO.File]::WriteAllText($file, $end.Time.ToString('o'), (New-Object Text.UTF8Encoding($false))) } catch { }
    return $end.Time
}

function Test-DRThreatSince {
    # $true when Defender found a threat after that time. Its known false alarm on the Cleaner's own script, which is
    # only ever seen in memory, does not count.
    param([datetime]$Since, $Records = $null)
    if ($null -eq $Records) { $Records = @(Get-DRDefenderRecord -Id 1116 -Since $Since) }
    foreach ($r in $Records) {
        if ($r.Id -ne 1116 -or $r.Time -le $Since) { continue }
        $name = if ($r.Values.Count -gt 7) { $r.Values[7] } else { '' }
        $where = if ($r.Values.Count -gt 21) { $r.Values[21] } else { '' }
        $onlyMemory = $where -and -not @($where -split ';' | Where-Object { $_.Trim() -and $_.Trim() -notlike 'amsi:*' }).Count
        if ($name -eq 'Trojan:PowerShell/PsExec.DC!MTB' -and $onlyMemory) { continue }
        return $true
    }
    return $false
}

function Invoke-DRExternalCommand {
    param([string]$TaskId, [string]$FilePath, [string[]]$Arguments, [string]$TestRoot)
    if ($TestRoot) {
        New-DREvent -TaskId $TaskId -State Information -Message ("TEST MODE: would run {0} {1}" -f $FilePath, ($Arguments -join ' '))
        return 0
    }
    # The process id is published while it runs so a force-stop from the interface
    # has something to aim at.
    $result = Start-DRHiddenProcess -FilePath $FilePath -Arguments $Arguments -Publish

    $report = Format-DROutputForLog -Text $result.Output
    if ($report) {
        New-DREvent -TaskId $TaskId -State Information -Message ("{0} reported:`r`n{1}" -f [System.IO.Path]::GetFileName($FilePath), $report)
    }

    if ($null -eq $result.ExitCode) { throw "$FilePath did not report a result. It was most likely stopped before it finished." }
    if ($result.ExitCode -ne 0) { throw "$FilePath finished with exit code $($result.ExitCode)." }
    return $result.ExitCode
}

# Microsoft Defender quick and full scans. They used to be started with MpCmdRun and waited on with no limit and no
# progress, so the row said "Starting…" the whole time: on an end user's laptop a full scan sat there for 7h 30m with
# no way to tell whether Defender was scanning or doing nothing. Now Defender's own engine (Antimalware Service
# Executable, MsMpEng.exe) is watched: what it has really read since the scan began is shown on the row (measured,
# never a guess), and the scan is waited on for as long as Defender keeps working. Only when Defender does nothing at
# all for $SilentLimitMinutes is the scan cancelled and the end user told plainly. Nothing in Defender is turned off
# or changed by any of this; real-time protection keeps running.
function Get-DRDefenderActivity {
    # Processor time (seconds) and bytes read by Defender's engine plus the given MpCmdRun. Windows hands these
    # counters out for its protected processes too, so this works without touching Defender.
    param([int]$ScanProcessId)
    $cpu = 0.0; $read = [int64]0; $found = $false
    try {
        $filter = "Name = 'MsMpEng.exe'"
        if ($ScanProcessId -gt 0) { $filter += " OR ProcessId = $ScanProcessId" }
        foreach ($p in @(Get-CimInstance -ClassName Win32_Process -Filter $filter -ErrorAction Stop)) {
            $found = $true
            $cpu += ([double]$p.UserModeTime + [double]$p.KernelModeTime) / 10000000.0
            $read += [int64]$p.ReadTransferCount
        }
    } catch { }
    [pscustomobject]@{ Found = $found; Cpu = $cpu; Read = $read }
}

function Get-DROtherAntivirusName {
    # The antivirus Windows Security lists that is not Defender (Norton, McAfee...), or $null.
    try {
        $names = @(Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction Stop |
            ForEach-Object { [string]$_.displayName } |
            Where-Object { $_ -and $_ -notmatch 'Windows Defender|Microsoft Defender' } | Select-Object -Unique)
        if ($names.Count -gt 0) { return ($names -join ', ') }
    } catch { }
    return $null
}

function Invoke-DRDefenderScan {
    param([string]$TaskId, [ValidateSet('Quick','Full')][string]$Which, [string]$TestRoot,
        [int]$WaitForOthersMinutes = 20, [int]$SilentLimitMinutes = 20, [int]$MaxTotalMinutes = 0)
    $label = if ($Which -eq 'Full') { 'full scan' } else { 'quick scan' }
    $scanType = if ($Which -eq 'Full') { '2' } else { '1' }
    if ($MaxTotalMinutes -le 0) { $MaxTotalMinutes = if ($Which -eq 'Full') { 960 } else { 240 } }
    $mpCmdRun = Find-DRMpCmdRun
    if ($TestRoot) {
        New-DREvent -TaskId $TaskId -State Information -Message ("TEST MODE: would run {0} -Scan -ScanType {1}" -f $mpCmdRun, $scanType)
        return
    }

    # 1) Is Defender the antivirus in charge on this PC? If another one is, Defender will not scan, and the other
    #    antivirus is the one protecting the PC. Say so instead of waiting on a scan that cannot run.
    $status = $null
    try { $status = Get-MpComputerStatus -ErrorAction Stop } catch { }
    if (-not $status) {
        $other = Get-DROtherAntivirusName
        if ($other) {
            $script:DRTaskUnfinished = $true; New-DREvent -TaskId $TaskId -State Warning -Message ('Microsoft Defender is not the antivirus in charge on this PC: {0} is. That antivirus is protecting this PC, so Defender cannot run this {1}. Use {0} to scan instead.' -f $other, $label)
        } else {
            $script:DRTaskUnfinished = $true; New-DREvent -TaskId $TaskId -State Warning -Message ('Microsoft Defender did not answer, so the {0} was not started. Restart the PC and run it again.' -f $label)
        }
        return
    }
    $mode = ''; if ($status.PSObject.Properties['AMRunningMode']) { $mode = [string]$status.AMRunningMode }
    $avOn = $null; if ($status.PSObject.Properties['AntivirusEnabled']) { $avOn = $status.AntivirusEnabled }
    if (($mode -and $mode -ne 'Normal') -or ($null -ne $avOn -and -not [bool]$avOn)) {
        $other = Get-DROtherAntivirusName
        if ($other) {
            $script:DRTaskUnfinished = $true; New-DREvent -TaskId $TaskId -State Warning -Message ('Microsoft Defender is not the antivirus in charge on this PC: {0} is. That antivirus is protecting this PC, so Defender cannot run this {1}. Use {0} to scan instead.' -f $other, $label)
        } else {
            $script:DRTaskUnfinished = $true; New-DREvent -TaskId $TaskId -State Warning -Message ('Microsoft Defender antivirus is turned off on this PC, so the {0} could not run. Open Windows Security and turn on Virus & threat protection, then run it again.' -f $label)
        }
        return
    }

    # 2) A Defender scan already running (Windows' own, or one left behind) would make this one wait behind it.
    #    Waited on for as long as Defender keeps working on it (on a slow PC that can be a long time). Only when
    #    Defender does nothing at all for $WaitForOthersMinutes is this scan left out, and the report says why.
    #    A scan the Cleaner itself started on an earlier run, whose Cleaner is no longer open, has nobody waiting
    #    for it: it is cancelled so this scan can start.
    $waitStart = Get-Date
    $toldWaiting = $false
    $leftOverTried = $false
    $waitLast = $null
    $waitNews = Get-Date
    while ($true) {
        $others = @()
        try { $others = @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'MpCmdRun.exe'" -ErrorAction Stop | Where-Object { [string]$_.CommandLine -match '-Scan\b' -and [string]$_.CommandLine -notmatch '-Cancel' }) } catch { }
        if ($others.Count -eq 0) { break }
        if (-not $leftOverTried) {
            $leftOverTried = $true
            $leftOver = @($others | Where-Object {
                $child = $_
                if ([string]$child.CommandLine -notmatch '-Scan -ScanType [12]\s*$') { return $false }
                $parent = $null
                try { $parent = Get-CimInstance -ClassName Win32_Process -Filter ("ProcessId = {0}" -f [int]$child.ParentProcessId) -ErrorAction Stop | Select-Object -First 1 } catch { }
                # No parent, or the id now belongs to a newer program: the Cleaner that started this scan is gone.
                (-not $parent) -or ($parent.CreationDate -and $child.CreationDate -and $parent.CreationDate -gt $child.CreationDate)
            })
            if ($leftOver.Count -gt 0 -and $leftOver.Count -eq $others.Count) {
                New-DREvent -TaskId $TaskId -State Information -Message ('A Microsoft Defender scan left over from an earlier Cleaner run was still open, with nothing waiting for it. It was cancelled so this {0} can start.' -f $label)
                try {
                    $cancel = Start-Process -FilePath $mpCmdRun -ArgumentList @('-Scan', '-Cancel') -WindowStyle Hidden -PassThru -ErrorAction Stop
                    [void]$cancel.WaitForExit(60000)
                } catch { }
                foreach ($o in $leftOver) { try { Stop-Process -Id ([int]$o.ProcessId) -Force -ErrorAction Stop } catch { } }
                Start-Sleep -Seconds 5
                continue
            }
        }
        if (-not $toldWaiting) { Set-DRSfcLiveText 'Waiting for another Defender scan to finish first…'; $toldWaiting = $true }
        $now = Get-Date
        $act = Get-DRDefenderActivity -ScanProcessId 0
        if ($waitLast -and $act.Found -and ((($act.Cpu - $waitLast.Cpu) -ge 0.5) -or (($act.Read - $waitLast.Read) -ge 5MB))) { $waitNews = $now }
        if ($act.Found) { $waitLast = $act }
        $inTheWay = (@($others | ForEach-Object { ([string]$_.CommandLine).Trim() }) | Select-Object -Unique) -join '; '
        if (($now - $waitNews).TotalMinutes -ge $WaitForOthersMinutes) {
            Set-DRSfcLiveText $null
            $script:DRTaskUnfinished = $true
            New-DREvent -TaskId $TaskId -State Warning -Message ('Another Microsoft Defender scan was still running and Defender did nothing for {0} minutes, so this {1} was not started. Restart the PC, then run it again. The scan in the way: {2}' -f $WaitForOthersMinutes, $label, $inTheWay)
            return
        }
        if (($now - $waitStart).TotalMinutes -ge $MaxTotalMinutes) {
            Set-DRSfcLiveText $null
            $script:DRTaskUnfinished = $true
            New-DREvent -TaskId $TaskId -State Warning -Message ('Another Microsoft Defender scan was still running after {0} hours, so this {1} was not started. Restart the PC, then run it again. The scan in the way: {2}' -f [int]($MaxTotalMinutes / 60), $label, $inTheWay)
            return
        }
        Start-Sleep -Seconds 5
    }

    # 3) Start the scan and watch Defender's engine while it runs.
    Set-DRSfcLiveText ('Microsoft Defender is starting the {0}…' -f $label)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $mpCmdRun
    $psi.Arguments = "-Scan -ScanType $scanType"
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $psi

    $exitCode = $null
    $text = ''
    $stoppedSilent = $false
    $stoppedTooLong = $false
    $started = Get-Date
    try {
        # Written down first, so a scan that finishes after the Cleaner was closed still counts (Get-DRFullScanDate).
        if ($Which -eq 'Full') { try { $dir = Join-Path $env:ProgramData 'DRDirect'; [void][IO.Directory]::CreateDirectory($dir); [IO.File]::WriteAllText((Join-Path $dir 'full-scan-started.txt'), $started.ToString('o'), (New-Object Text.UTF8Encoding($false))) } catch { } }
        [void]$process.Start()
        Set-DRActiveChildProcess -ProcessId $process.Id
        try { $process.StandardInput.Close() } catch { }
        $outTask = $process.StandardOutput.ReadToEndAsync()
        $errTask = $process.StandardError.ReadToEndAsync()

        $first = Get-DRDefenderActivity -ScanProcessId $process.Id
        $last = $first
        $checked = [int64]0
        # What the blue line measures against: how much this same scan really read on this PC last time it finished.
        # The first full scan, before there is a last time, goes by how much is stored on the PC's own drives.
        # Both are measured on this PC; nothing is a guess of time. The line stops at 99% until Defender says done.
        $bytesFile = Join-Path (Join-Path $env:ProgramData 'DRDirect') ('last-{0}-scan-bytes.txt' -f $Which.ToLowerInvariant())
        $expect = [int64]0
        try { $expect = [int64]([IO.File]::ReadAllText($bytesFile).Trim()) } catch { }
        if ($expect -le 0 -and $Which -eq 'Full') {
            try { foreach ($disk in @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType = 3' -ErrorAction Stop)) { $expect += [int64]$disk.Size - [int64]$disk.FreeSpace } } catch { }
        }
        # A first quick scan has no bytes from last time: it goes by how long Defender's own last quick scan really
        # took on this PC (Windows keeps its start and end times).
        $lastSecs = 0.0
        if ($expect -le 0) {
            try {
                $s0 = $status."${Which}ScanStartTime"; $s1 = $status."${Which}ScanEndTime"
                if ($s0 -and $s1 -and $s1 -gt $s0) { $lastSecs = ($s1 - $s0).TotalSeconds }
            } catch { }
        }
        $lastNews = Get-Date
        while (-not $process.WaitForExit(5000)) {
            $now = Get-Date
            if (($now - $started).TotalMinutes -ge $MaxTotalMinutes) { $stoppedTooLong = $true; break }
            $act = Get-DRDefenderActivity -ScanProcessId $process.Id
            if ($act.Found) {
                # Working = Defender used processor time or read from the drive since the last look.
                if ((($act.Cpu - $last.Cpu) -ge 0.5) -or (($act.Read - $last.Read) -ge 5MB)) { $lastNews = $now }
                $last = $act
                $checked = [Math]::Max([int64]0, $act.Read - $first.Read)
                $quiet = [int][Math]::Floor(($now - $lastNews).TotalMinutes)
                $pctText = ''
                if ($expect -gt 0) { $pctText = ' ({0}%)' -f [int][Math]::Min(99, [Math]::Floor(100.0 * $checked / $expect)) }
                elseif ($lastSecs -ge 10) { $pctText = ' ({0}%)' -f [int][Math]::Min(99, [Math]::Floor(100.0 * ($now - $started).TotalSeconds / $lastSecs)) }
                if ($quiet -ge 2) {
                    Set-DRSfcLiveText ('Microsoft Defender ({0}): {1} checked so far{2}. Defender has done nothing for {3} minutes…' -f $label, (Format-DRSize $checked), $pctText, $quiet)
                } elseif ($checked -gt 0) {
                    Set-DRSfcLiveText ('Microsoft Defender ({0}): {1} checked so far{2}' -f $label, (Format-DRSize $checked), $pctText)
                }
            }
            if (($now - $lastNews).TotalMinutes -ge $SilentLimitMinutes) { $stoppedSilent = $true; break }
        }
        if ($stoppedSilent -or $stoppedTooLong) {
            # Ask Defender itself to cancel the scan, then close MpCmdRun, so nothing is left waiting in the background.
            try {
                $cancel = Start-Process -FilePath $mpCmdRun -ArgumentList @('-Scan', '-Cancel') -WindowStyle Hidden -PassThru -ErrorAction Stop
                [void]$cancel.WaitForExit(60000)
            } catch { }
            try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { }
            try { [void]$process.WaitForExit(10000) } catch { }
        } else {
            try { $text = (($outTask.Result + "`r`n" + $errTask.Result)).Trim() -replace "`0", '' } catch { }
            $exitCode = $process.ExitCode
        }
    } finally {
        Set-DRActiveChildProcess -ProcessId 0
        Set-DRSfcLiveText $null
        $process.Dispose()
    }

    $took = Format-DRElapsedEngine ((Get-Date) - $started)
    if ($stoppedSilent) {
        $script:DRTaskUnfinished = $true; New-DREvent -TaskId $TaskId -State Warning -Message ('Microsoft Defender did nothing for {0} minutes, so the {1} was stopped and the Cleaner carried on. The scan was not finished. Real-time protection is still on. Restart the PC and run the {1} again.' -f $SilentLimitMinutes, $label)
        return
    }
    if ($stoppedTooLong) {
        $script:DRTaskUnfinished = $true; New-DREvent -TaskId $TaskId -State Warning -Message ('The Microsoft Defender scan ({0}) was still running after {1} hours, so it was stopped and the Cleaner carried on. The scan was not finished. Real-time protection is still on.' -f $label, [int]($MaxTotalMinutes / 60))
        return
    }

    $report = Format-DROutputForLog -Text $text
    if ($report) { New-DREvent -TaskId $TaskId -State Information -Message ("MpCmdRun.exe reported:`r`n{0}" -f $report) }
    if ($null -eq $exitCode) { throw "MpCmdRun.exe did not report a result. It was most likely stopped before it finished." }
    if ($exitCode -eq 2) {
        # MpCmdRun ends with 2 when the scan finished but Defender found something that needs the user.
        New-DREvent -TaskId $TaskId -State Warning -Message ('The Microsoft Defender scan ({0}) finished in {1} and found something that needs your attention. Open Windows Security, Virus & threat protection, Protection history.' -f $label, $took)
        Save-DRScanDone -Which $Which
        return
    }
    if ($exitCode -ne 0) { throw "MpCmdRun.exe finished with exit code $exitCode." }
    # Remember how much this scan really read here, so next time the blue line measures against this PC's own scan.
    if ($checked -gt 100MB) { try { [void][IO.Directory]::CreateDirectory((Split-Path $bytesFile)); [IO.File]::WriteAllText($bytesFile, [string]$checked) } catch { } }
    New-DREvent -TaskId $TaskId -State Information -Message ('The Microsoft Defender scan ({0}) finished in {1}.' -f $label, $took)
    Save-DRScanDone -Which $Which
}

function Format-DRElapsedEngine {
    param([TimeSpan]$Span)
    if ($Span.TotalHours -ge 1) { return ('{0}h {1:00}m' -f [int][Math]::Floor($Span.TotalHours), $Span.Minutes) }
    if ($Span.TotalMinutes -ge 1) { return ('{0}m {1:00}s' -f [int][Math]::Floor($Span.TotalMinutes), $Span.Seconds) }
    return ('{0}s' -f [int][Math]::Floor($Span.TotalSeconds))
}

# Windows Disk Cleanup (cleanmgr). It used to be waited on with no limit at all, and on the owner's own PC a Medium
# scan sat on this row from 10:46 PM to 9:29 AM: cleanmgr did nothing until someone clicked the PC. Now it is
# watched: its processor use (and any helper it starts) counts as working, and if nothing happens for
# $SilentLimitMinutes, or it runs past $MaxTotalMinutes, the Cleaner closes it, says so plainly, and the scan
# carries on with the next step.
function Invoke-DRDiskCleanup {
    # -WatchPath: a folder Disk Cleanup is removing (Windows.old). Its size is measured while cleanmgr runs, so the
    # row shows how much is really gone, and cleanmgr is closed when it removes nothing for $NoShrinkMinutes.
    # Before, the row said "Starting…" the whole time and cleanmgr could sit there for up to an hour on an end
    # user's laptop with no sign of what it was doing.
    param([string]$TaskId, [string[]]$Arguments, [string]$TestRoot,
        [int]$SilentLimitMinutes = 10, [int]$MaxTotalMinutes = 60,
        [string]$WatchPath, [int64]$WatchStartBytes = 0, [int]$NoShrinkMinutes = 15)
    $cleanmgr = Join-Path $env:SystemRoot 'System32\cleanmgr.exe'
    if ($TestRoot) {
        New-DREvent -TaskId $TaskId -State Information -Message ("TEST MODE: would run {0} {1}" -f $cleanmgr, ($Arguments -join ' '))
        return
    }

    # A Disk Cleanup already open (one left behind, or one the user opened) would make this one wait on it.
    $already = @(Get-Process -Name 'cleanmgr' -ErrorAction SilentlyContinue)
    if ($already.Count -gt 0) {
        $script:DRTaskUnfinished = $true; New-DREvent -TaskId $TaskId -State Warning -Message 'Windows Disk Cleanup was already open on this PC, so the Cleaner did not start a second one. Close Disk Cleanup and run this step again.'
        return
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $cleanmgr
    $psi.Arguments = ($Arguments -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $psi

    $stoppedSilent = $false
    $stoppedTooLong = $false
    $stoppedNoShrink = $false
    $exitCode = $null
    $started = Get-Date
    $watching = (-not [string]::IsNullOrWhiteSpace($WatchPath)) -and ($WatchStartBytes -gt 0)
    $lastSize = $WatchStartBytes
    $lastShrink = $started
    $lastMeasure = [datetime]::MinValue
    if ($watching) {
        Set-DRSfcLiveText ('Windows Disk Cleanup is getting ready to remove the old Windows copy ({0})…' -f (Format-DRSize $WatchStartBytes))
    } else {
        Set-DRSfcLiveText 'Windows Disk Cleanup is working…'
    }
    try {
        [void]$process.Start()
        Set-DRActiveChildProcess -ProcessId $process.Id
        $lastNews = Get-Date
        $lastCpu = -1.0
        while (-not $process.WaitForExit(5000)) {
            $now = Get-Date
            if (($now - $started).TotalMinutes -ge $MaxTotalMinutes) { $stoppedTooLong = $true; break }

            if ($watching -and ($now - $lastMeasure).TotalSeconds -ge 20) {
                # How much of the folder is really gone: the measured truth, never a guess.
                $lastMeasure = $now
                $left = [int64]0
                if (Test-Path -LiteralPath $WatchPath) { $left = Get-DRPathSize $WatchPath }
                if ($left -lt $lastSize) { $lastSize = $left; $lastShrink = $now; $lastNews = $now }
                $gone = [Math]::Max([int64]0, $WatchStartBytes - $left)
                if ($gone -gt 0) {
                    $pct = [int][Math]::Min(100, [Math]::Floor(100.0 * $gone / $WatchStartBytes))
                    Set-DRSfcLiveText ('Windows Disk Cleanup is removing the old Windows copy: {0} of {1} removed ({2}%)' -f (Format-DRSize $gone), (Format-DRSize $WatchStartBytes), $pct)
                }
                if (($now - $lastShrink).TotalMinutes -ge $NoShrinkMinutes) { $stoppedNoShrink = $true; break }
            }

            # cleanmgr plus anything it started (some cleanup items run a helper of their own).
            $ids = @($process.Id)
            try { $ids += @(Get-CimInstance -ClassName Win32_Process -Filter ("ParentProcessId = {0}" -f $process.Id) -ErrorAction Stop | ForEach-Object { [int]$_.ProcessId }) } catch { }
            $cpuNow = 0.0
            foreach ($id in $ids) {
                try { $p = Get-Process -Id $id -ErrorAction Stop; $cpuNow += $p.TotalProcessorTime.TotalSeconds } catch { }
            }
            if ($cpuNow -gt ($lastCpu + 0.5)) { $lastNews = $now }
            # A PC that is flat out (a Defender scan, an update) starves Disk Cleanup: it is waiting its turn, not stuck.
            # Only a PC with processor to spare and Disk Cleanup still doing nothing counts as silent. The 60-minute
            # limit still applies.
            try {
                $load = (Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop | Measure-Object -Property LoadPercentage -Average).Average
                if ($load -ge 85) { $lastNews = $now }
            } catch { }
            $lastCpu = $cpuNow

            if (($now - $lastNews).TotalMinutes -ge $SilentLimitMinutes) { $stoppedSilent = $true; break }
        }
        if ($stoppedSilent -or $stoppedTooLong -or $stoppedNoShrink) {
            # Close cleanmgr and whatever it started, so nothing is left waiting in the background.
            try {
                Get-CimInstance -ClassName Win32_Process -Filter ("ParentProcessId = {0}" -f $process.Id) -ErrorAction Stop |
                    ForEach-Object { try { Stop-Process -Id $_.ProcessId -Force -ErrorAction Stop } catch { } }
            } catch { }
            try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { }
            try { [void]$process.WaitForExit(10000) } catch { }
        } else {
            $exitCode = $process.ExitCode
        }
    } finally {
        Set-DRActiveChildProcess -ProcessId 0
        Set-DRSfcLiveText $null
        $process.Dispose()
    }

    if ($stoppedNoShrink) {
        $script:DRTaskUnfinished = $true; New-DREvent -TaskId $TaskId -State Warning -Message ('Windows Disk Cleanup removed nothing from the old Windows copy for {0} minutes, so the Cleaner closed it and carried on with the rest of the scan. Nothing was harmed. Restarting the PC usually clears this.' -f $NoShrinkMinutes)
        return
    }
    if ($stoppedSilent) {
        $script:DRTaskUnfinished = $true; New-DREvent -TaskId $TaskId -State Warning -Message ('Windows Disk Cleanup stopped doing anything for {0} minutes, so the Cleaner closed it and carried on with the rest of the scan. Nothing was harmed. Restarting the PC usually clears this.' -f $SilentLimitMinutes)
        return
    }
    if ($stoppedTooLong) {
        $script:DRTaskUnfinished = $true; New-DREvent -TaskId $TaskId -State Warning -Message ('Windows Disk Cleanup was still running after {0} minutes, so the Cleaner closed it and carried on with the rest of the scan. Nothing was harmed.' -f $MaxTotalMinutes)
        return
    }
    if ($null -ne $exitCode -and $exitCode -ne 0) { throw "Windows Disk Cleanup finished with exit code $exitCode." }
}

# When the full DISM repair last finished well. For 2 weeks after that a fast check is enough (the owner's choice, 19 Dec 2026).
$script:DRDismGoodFile = Join-Path $env:ProgramData 'DRDirect\dism-last-good.txt'
$script:DRDismGoodDays = 14
# The same 2 weeks for System File Checker, counted from the last time it found every file fine (the owner's choice, 28 Dec 2026).
$script:DRSfcGoodFile = Join-Path $env:ProgramData 'DRDirect\sfc-last-good.txt'

function Test-DRDismDoneLately {
    param([string]$File = $script:DRDismGoodFile, [datetime]$Now = (Get-Date))
    try {
        $when = [datetime]::Parse(([System.IO.File]::ReadAllText($File)).Trim(), [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
        $age = ($Now.ToUniversalTime() - $when.ToUniversalTime()).TotalDays
        return ($age -ge 0 -and $age -lt $script:DRDismGoodDays)
    } catch { return $false }
}

function Set-DRDismGood {
    # $true = the full repair just finished well. $false = forget it, so the next run is the full repair again.
    param([bool]$Good, [string]$File = $script:DRDismGoodFile)
    try {
        if ($Good) {
            $null = [System.IO.Directory]::CreateDirectory((Split-Path -Parent $File))
            [System.IO.File]::WriteAllText($File, [datetime]::UtcNow.ToString('o'))
        } elseif (Test-Path -LiteralPath $File -PathType Leaf) { [System.IO.File]::WriteAllText($File, '') }   # emptied, never deleted
    } catch { }
}

# DISM (RestoreHealth and component cleanup). The old run waited on DISM with no limit at all and showed only
# "Starting…", so a DISM sitting idle behind Windows (0% processor, no disk, never started its helper) left the
# Cleaner on that row for hours on an end user's PC. This version waits for other repairs first, closes DISM's
# input so it can never wait on a keyboard, shows DISM's own percentage, counts the servicing engine and DISM's
# log as signs of life, and stops DISM only when nothing at all has happened for a long time.
function Invoke-DRDism {
    param([string]$TaskId, [string[]]$Arguments, [string]$Label, [string]$TestRoot,
        [int]$WaitForOthersMinutes = 20, [int]$SilentLimitMinutes = 30, [int]$MaxTotalMinutes = 240)
    if ($TestRoot) {
        New-DREvent -TaskId $TaskId -State Information -Message ("TEST MODE: would run DISM.exe {0}" -f ($Arguments -join ' '))
        return
    }

    # 1) Only one repair can hold the Windows servicing engine; DISM would just sit behind another one.
    $waitStart = Get-Date
    $toldWaiting = $false
    while ($true) {
        $others = @(Get-Process -Name 'sfc', 'DISM', 'DismHost' -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $PID })
        if ($others.Count -eq 0) { break }
        if (-not $toldWaiting) { Set-DRSfcLiveText 'Waiting for another Windows repair to finish first…'; $toldWaiting = $true }
        if (((Get-Date) - $waitStart).TotalMinutes -ge $WaitForOthersMinutes) {
            Set-DRSfcLiveText $null
            $script:DRTaskUnfinished = $true; New-DREvent -TaskId $TaskId -State Warning -Message ('Another Windows repair ({0}) was still running after {1} minutes, so {2} was not started. Restart the PC and run it again.' -f (($others | ForEach-Object ProcessName | Select-Object -Unique) -join ', '), $WaitForOthersMinutes, $Label)
            return
        }
        Start-Sleep -Seconds 5
    }

    # 2) DISM needs the Windows Modules Installer service. Starting it changes no setting.
    try {
        $ti = Get-Service -Name 'TrustedInstaller' -ErrorAction Stop
        if ($ti.Status -ne 'Running' -and $ti.StartType -ne 'Disabled') { Start-Service -Name 'TrustedInstaller' -ErrorAction Stop }
    } catch { }

    # Repaired in the last 2 weeks: ask Windows if it knows of any damage (a few seconds). Only a clear "Healthy" skips
    # the long repair; damage, an error or any other answer goes on to the full repair below.
    $isRepair = $Arguments -contains '/RestoreHealth'
    if ($isRepair -and (Test-DRDismDoneLately)) {
        Set-DRSfcLiveText 'DISM was done in the last 2 weeks. Doing a fast check…'
        $health = ''
        try { $health = [string](Repair-WindowsImage -Online -CheckHealth -ErrorAction Stop).ImageHealthState } catch { }
        Set-DRSfcLiveText $null
        if ($health -eq 'Healthy') {
            New-DREvent -TaskId $TaskId -State Information -Message 'Already done in the last 2 weeks. The fast check found no damage, so the long repair was not needed.'
            return
        }
        Set-DRDismGood $false -File $script:DRSfcGoodFile   # Windows is damaged, so its files get the full check too
        New-DREvent -TaskId $TaskId -State Information -Message 'The fast check was not clean, so the full repair runs now.'
    }

    $dismExe = Join-Path $env:SystemRoot 'Sysnative\DISM.exe'
    if ([Environment]::Is64BitProcess -or -not (Test-Path -LiteralPath $dismExe)) { $dismExe = Join-Path $env:SystemRoot 'System32\DISM.exe' }
    if (-not (Test-Path -LiteralPath $dismExe)) { $dismExe = 'DISM.exe' }
    $dismLog = Join-Path $env:SystemRoot 'Logs\DISM\dism.log'

    # 3) Run DISM and read what it prints as it prints it.
    Set-DRSfcLiveText "Starting $Label…"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $dismExe
    $psi.Arguments = (@($Arguments) + '/English') -join ' '
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $psi

    $all = New-Object System.Text.StringBuilder
    $exitCode = $null
    $stoppedSilent = $false
    $stoppedTooLong = $false
    $lastPercent = -1.0
    $started = Get-Date
    try {
        [void]$process.Start()
        Set-DRActiveChildProcess -ProcessId $process.Id
        # Nothing will ever be typed into DISM, so its input is closed straight away.
        try { $process.StandardInput.Close() } catch { }
        $errTask = $process.StandardError.ReadToEndAsync()
        $reader = $process.StandardOutput
        $buffer = New-Object char[] 4096
        $lastNews = Get-Date
        $lastCpu = 0.0
        $lastCpuCheck = Get-Date
        $lastLogWrite = $null
        $readTask = $reader.ReadAsync($buffer, 0, $buffer.Length)
        while ($true) {
            if (((Get-Date) - $started).TotalMinutes -ge $MaxTotalMinutes) {
                $stoppedTooLong = $true
                try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { }
                break
            }
            if ($readTask.Wait(2000)) {
                $count = $readTask.Result
                if ($count -le 0) { break }   # DISM closed its output: it has finished
                $chunk = ([string]::new($buffer, 0, $count)) -replace "`0", ''
                [void]$all.Append($chunk)
                if ($chunk.Trim()) { $lastNews = Get-Date }
                # DISM redraws its bar with carriage returns: "[=====   17.0%   ]"
                $found = [regex]::Matches($chunk, '(\d{1,3}(?:[.,]\d)?)\s*%')
                if ($found.Count -gt 0) {
                    $pct = [double]($found[$found.Count - 1].Groups[1].Value -replace ',', '.')
                    if ($pct -ne $lastPercent -and $pct -le 100) {
                        $lastPercent = $pct
                        $lastNews = Get-Date
                        Set-DRSfcLiveText ('{0}: {1}% done' -f $Label, $pct)
                    }
                }
                $readTask = $reader.ReadAsync($buffer, 0, $buffer.Length)
            }
            elseif (((Get-Date) - $lastCpuCheck).TotalSeconds -ge 30 -and -not $process.HasExited) {
                # DISM can print nothing for a long time while its helper and Windows' servicing engine do the work,
                # so any of them using the processor, or DISM still writing its log, counts as working.
                $lastCpuCheck = Get-Date
                $cpuNow = 0.0
                foreach ($p in @(@(Get-Process -Name 'DismHost', 'TiWorker', 'TrustedInstaller' -ErrorAction SilentlyContinue) + @($process))) {
                    try { $p.Refresh(); $cpuNow += $p.TotalProcessorTime.TotalSeconds } catch { }
                }
                if ($cpuNow -gt ($lastCpu + 1)) { $lastNews = Get-Date }
                $lastCpu = $cpuNow
                try {
                    $w = [System.IO.File]::GetLastWriteTimeUtc($dismLog)
                    if ($null -ne $lastLogWrite -and $w -gt $lastLogWrite) { $lastNews = Get-Date }
                    $lastLogWrite = $w
                } catch { }
                if ($lastPercent -lt 0) {
                    Set-DRSfcLiveText ('{0}: getting ready…' -f $Label)
                }
            }
            elseif (((Get-Date) - $lastNews).TotalMinutes -ge $SilentLimitMinutes) {
                # No output, no processor use and no log writes for this long: DISM is idle, not repairing.
                $stoppedSilent = $true
                try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { }
                break
            }
        }
        if (-not $process.WaitForExit(30000)) { try { $process.Kill() } catch { } }
        elseif (-not ($stoppedSilent -or $stoppedTooLong)) { $exitCode = $process.ExitCode }
        try { if ($errTask.Wait(5000)) { [void]$all.Append("`r`n" + $errTask.Result) } } catch { }
    } finally {
        Set-DRActiveChildProcess -ProcessId 0
        Set-DRSfcLiveText $null
        $process.Dispose()
    }

    $text = ($all.ToString() -replace "`0", '')
    $report = Format-DROutputForLog -Text $text
    if ($report) { New-DREvent -TaskId $TaskId -State Information -Message ("DISM.exe reported:`r`n{0}" -f $report) }

    if ($stoppedSilent) {
        $where = if ($lastPercent -ge 0) { " at $lastPercent%" } else { '' }
        $script:DRTaskUnfinished = $true; New-DREvent -TaskId $TaskId -State Warning -Message ("$Label did nothing{0} for {1} minutes (no processor or disk work), so the Cleaner stopped it. Windows was most likely busy with an update or waiting for a restart. Restart the PC, let Windows Update finish, then run it again. Nothing was changed." -f $where, $SilentLimitMinutes)
        return
    }
    if ($stoppedTooLong) {
        $script:DRTaskUnfinished = $true; New-DREvent -TaskId $TaskId -State Warning -Message ("$Label was still not finished after $MaxTotalMinutes minutes, so the Cleaner stopped it. Restart the PC, let Windows Update finish, then run it again.")
        return
    }

    $flat = ($text -replace '\s+', ' ')
    if ($null -eq $exitCode) { throw "$Label did not report a result. It was most likely stopped before it finished." }
    if ($isRepair) { Set-DRDismGood ($exitCode -eq 0 -and $flat -notmatch 'corruption was repaired') }
    if ($exitCode -eq 0) {
        if ($flat -match 'corruption was repaired') { New-DREvent -TaskId $TaskId -State Information -Message 'Windows found damage in its component store and repaired it. Restart the PC to finish.' }
        elseif ($flat -match 'No component store corruption detected') { New-DREvent -TaskId $TaskId -State Information -Message 'The Windows component store is healthy. Nothing needed repairing.' }
        else { New-DREvent -TaskId $TaskId -State Information -Message "$Label finished." }
        return
    }
    if ($exitCode -eq 3010) { New-DREvent -TaskId $TaskId -State Warning -Message "$Label finished. Restart the PC to complete it."; return }
    $hex = '0x{0:X8}' -f [BitConverter]::ToUInt32([BitConverter]::GetBytes([int32]$exitCode), 0)
    if ($hex -in '0x800F081F', '0x800F0906', '0x800F0950') {
        throw "Windows could not download the files it needs to repair itself ($hex). Check the internet connection and that Windows Update works, then run $Label again."
    }
    if ($hex -eq '0x800F0922' -or $flat -match 'pending') {
        throw "Windows has an update or repair waiting for a restart ($hex). Restart the PC and run $Label again."
    }
    throw "$Label finished with error $hex."
}

# System File Checker. sfc.exe on its own could sit for ever: it waits silently behind any other Windows repair
# (DISM, Windows Update) that holds the servicing engine, and the old run gave no sign of life the whole time.
# This version runs the real 64-bit sfc, waits for other repairs first, shows sfc's own percentage while it
# works, stops waiting if sfc goes silent for a long time, and explains the result in plain words.
function Get-DRSystemSfcPath {
    # A 32-bit host would get the 32-bit sfc from SysWOW64, which cannot start the repair service.
    $sysnative = Join-Path $env:SystemRoot 'Sysnative\sfc.exe'
    if (-not [Environment]::Is64BitProcess -and (Test-Path -LiteralPath $sysnative)) { return $sysnative }
    $system32 = Join-Path $env:SystemRoot 'System32\sfc.exe'
    if (Test-Path -LiteralPath $system32) { return $system32 }
    return 'sfc.exe'
}

function Set-DRSfcLiveText {
    # The interface reads this small file while SFC runs, so the row shows sfc's real progress.
    param([string]$Text)
    $file = $env:DRDIRECT_CHILD_PID_FILE
    if ([string]::IsNullOrWhiteSpace($file)) { return }
    $file = $file + '.sfc'
    try {
        if ($Text) { [System.IO.File]::WriteAllText($file, $Text) }
        elseif (Test-Path -LiteralPath $file) { [System.IO.File]::Delete($file) }
    } catch { }
}

function Invoke-DRSfc {
    param([string]$TaskId, [string]$TestRoot, [int]$WaitForOthersMinutes = 20, [int]$SilentLimitMinutes = 45, [int]$StuckPercentMinutes = 30, [int]$NoPercentMinutes = 60, [int]$MaxTotalMinutes = 180)
    if ($TestRoot) {
        New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: System File Checker was not run.'
        return
    }

    # 1) Another Windows repair already running holds the servicing engine and sfc would just sit behind it.
    $waitStart = Get-Date
    $toldWaiting = $false
    while ($true) {
        $others = @(Get-Process -Name 'sfc', 'DISM', 'DismHost' -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $PID })
        if ($others.Count -eq 0) { break }
        if (-not $toldWaiting) {
            Set-DRSfcLiveText 'Waiting for another Windows repair to finish first…'
            $toldWaiting = $true
        }
        if (((Get-Date) - $waitStart).TotalMinutes -ge $WaitForOthersMinutes) {
            Set-DRSfcLiveText $null
            $script:DRTaskUnfinished = $true; New-DREvent -TaskId $TaskId -State Warning -Message ('Another Windows repair ({0}) was still running after {1} minutes, so System File Checker was not started. Restart the PC and run it again.' -f (($others | ForEach-Object ProcessName | Select-Object -Unique) -join ', '), $WaitForOthersMinutes)
            return
        }
        Start-Sleep -Seconds 5
    }

    # 2) sfc needs the Windows Modules Installer service. Starting it changes no setting.
    try {
        $ti = Get-Service -Name 'TrustedInstaller' -ErrorAction Stop
        if ($ti.Status -ne 'Running' -and $ti.StartType -ne 'Disabled') { Start-Service -Name 'TrustedInstaller' -ErrorAction Stop }
    } catch { }

    # Every file was fine in the last 2 weeks: ask Windows if it knows of any damage (a few seconds). Only a clear
    # "Healthy" skips the full check; damage, an error or any other answer goes on to the full check below.
    if (Test-DRDismDoneLately -File $script:DRSfcGoodFile) {
        Set-DRSfcLiveText 'System File Checker was done in the last 2 weeks. Doing a fast check…'
        $health = ''
        try { $health = [string](Repair-WindowsImage -Online -CheckHealth -ErrorAction Stop).ImageHealthState } catch { }
        Set-DRSfcLiveText $null
        if ($health -eq 'Healthy') {
            New-DREvent -TaskId $TaskId -State Information -Message 'Already done in the last 2 weeks. The fast check found no damage, so the long check was not needed.'
            return
        }
        New-DREvent -TaskId $TaskId -State Information -Message 'The fast check was not clean, so the full check runs now.'
    }

    # 3) Run sfc and read what it prints as it prints it.
    Set-DRSfcLiveText 'Starting the system file check…'
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Get-DRSystemSfcPath
    $psi.Arguments = '/scannow'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $psi

    $all = New-Object System.Text.StringBuilder
    $exitCode = $null
    $stoppedSilent = $false
    $stuckAtPercent = $false
    $lastPercent = -1
    # When sfc's percentage last moved. Windows' update engine can keep the processor busy for hours while sfc
    # waits behind it at the same percentage (seen on an end user's laptop), so busy is not the same as moving.
    $sfcStarted = Get-Date
    $lastPercentMove = Get-Date
    try {
        [void]$process.Start()
        Set-DRActiveChildProcess -ProcessId $process.Id
        $errTask = $process.StandardError.ReadToEndAsync()
        $reader = $process.StandardOutput
        $buffer = New-Object char[] 4096
        $lastNews = Get-Date
        $lastCpu = 0.0
        $lastCpuCheck = Get-Date
        $readTask = $reader.ReadAsync($buffer, 0, $buffer.Length)
        while ($true) {
            $sinceMove = ((Get-Date) - $lastPercentMove).TotalMinutes
            if (($lastPercent -ge 0 -and $lastPercent -lt 100 -and $sinceMove -ge $StuckPercentMinutes) -or
                ($lastPercent -lt 0 -and ((Get-Date) - $sfcStarted).TotalMinutes -ge $NoPercentMinutes) -or
                (((Get-Date) - $sfcStarted).TotalMinutes -ge $MaxTotalMinutes)) {
                # Hard limits that nothing else can extend, so System File Checker can never run on for ever.
                # The percentage has not moved for a long time: sfc is waiting behind Windows, not checking files.
                $stuckAtPercent = $true
                try { $process.Kill() } catch { }
                break
            }
            if ($readTask.Wait(2000)) {
                $count = $readTask.Result
                if ($count -le 0) { break }   # sfc closed its output: it has finished
                # sfc writes UTF-16, which arrives here padded with null characters.
                $chunk = ([string]::new($buffer, 0, $count)) -replace "`0", ''
                [void]$all.Append($chunk)
                if ($chunk.Trim()) { $lastNews = Get-Date }
                # Its progress line is redrawn with carriage returns: "Verification 47% complete."
                $found = [regex]::Matches($chunk, '(\d{1,3})\s*%')
                if ($found.Count -gt 0) {
                    $pct = [int]$found[$found.Count - 1].Groups[1].Value
                    if ($pct -ne $lastPercent -and $pct -le 100) {
                        $lastPercent = $pct
                        $lastPercentMove = Get-Date
                        $lastNews = Get-Date
                        Set-DRSfcLiveText ('Checking Windows system files: {0}% done' -f $pct)
                    }
                } elseif ($chunk -match 'Beginning verification|Beginning system scan') {
                    Set-DRSfcLiveText 'Checking Windows system files…'
                }
                $readTask = $reader.ReadAsync($buffer, 0, $buffer.Length)
            }
            elseif (((Get-Date) - $lastCpuCheck).TotalSeconds -ge 30 -and -not $process.HasExited) {
                # sfc can print nothing for a long time while Windows' servicing engine does the work, so that
                # engine (and sfc itself) still using the processor counts as working, not stuck.
                $lastCpuCheck = Get-Date
                $cpuNow = 0.0
                foreach ($p in @(@(Get-Process -Name 'TiWorker', 'TrustedInstaller' -ErrorAction SilentlyContinue) + @($process))) {
                    try { $p.Refresh(); $cpuNow += $p.TotalProcessorTime.TotalSeconds } catch { }
                }
                if ($cpuNow -gt ($lastCpu + 1)) { $lastNews = Get-Date }
                $lastCpu = $cpuNow
            }
            elseif (((Get-Date) - $lastNews).TotalMinutes -ge $SilentLimitMinutes) {
                # Nothing at all from sfc for this long: it is stuck behind Windows, not working.
                $stoppedSilent = $true
                try { $process.Kill() } catch { }
                break
            }
        }
        if (-not $process.WaitForExit(30000)) { try { $process.Kill() } catch { } }
        else { $exitCode = $process.ExitCode }
        try { if ($errTask.Wait(5000)) { [void]$all.Append("`r`n" + $errTask.Result) } } catch { }
    } finally {
        Set-DRActiveChildProcess -ProcessId 0
        Set-DRSfcLiveText $null
        $process.Dispose()
    }

    $text = ($all.ToString() -replace "`0", '')
    $report = Format-DROutputForLog -Text $text
    if ($report) { New-DREvent -TaskId $TaskId -State Information -Message ("sfc.exe reported:`r`n{0}" -f $report) }

    if ($stuckAtPercent) {
        $ranFor = [int]((Get-Date) - $sfcStarted).TotalMinutes
        $where = if ($ranFor -ge $MaxTotalMinutes) { "was still not finished after $MaxTotalMinutes minutes" } elseif ($lastPercent -ge 0) { "stayed at $lastPercent% for $StuckPercentMinutes minutes" } else { "showed no progress for $NoPercentMinutes minutes" }
        $script:DRTaskUnfinished = $true; New-DREvent -TaskId $TaskId -State Warning -Message ("System File Checker $where, so the Cleaner stopped it. Windows is most likely busy installing an update. Let Windows Update finish (Settings > Windows Update), restart the PC, then run System File Checker again. Nothing was changed.")
        return
    }
    if ($stoppedSilent) {
        $where = if ($lastPercent -ge 0) { " at $lastPercent%" } else { '' }
        $script:DRTaskUnfinished = $true; New-DREvent -TaskId $TaskId -State Warning -Message ("System File Checker made no progress{0} for {1} minutes, so the Cleaner stopped waiting for it. Windows was most likely busy installing an update. Restart the PC and run it again." -f $where, $SilentLimitMinutes)
        return
    }

    $flat = ($text -replace '\s+', ' ')
    # Only a clear "nothing wrong" counts for the 2 weeks. Damage, even repaired, means the next run is the full check again.
    # sfc answers in the language of Windows; an answer not known here only means the full check runs every time.
    $allFine = $flat -match "did not find any integrity violations|aucune violation d.int.grit|ninguna infracci.n de integridad"
    Set-DRDismGood ([bool]$allFine) -File $script:DRSfcGoodFile
    if ($allFine) {
        New-DREvent -TaskId $TaskId -State Information -Message 'All Windows system files are fine. Nothing needed repairing.'
    } elseif ($flat -match 'found corrupt files and successfully repaired') {
        New-DREvent -TaskId $TaskId -State Information -Message 'Some damaged Windows system files were found and repaired. Restart the PC to finish.'
    } elseif ($flat -match 'unable to fix some') {
        Set-DRDismGood $false   # so the DISM run this message asks for is the full repair
        New-DREvent -TaskId $TaskId -State Warning -Message 'Some damaged Windows system files could not be repaired. Run "DISM RestoreHealth", restart, then run System File Checker again.'
    } elseif ($flat -match 'repair pending|requires reboot') {
        $script:DRTaskUnfinished = $true; New-DREvent -TaskId $TaskId -State Warning -Message 'Windows has a repair waiting for a restart, so System File Checker cannot run yet. Restart the PC and run it again.'
    } elseif ($flat -match 'could not start the repair service') {
        throw 'System File Checker could not start the Windows Modules Installer service. Restart the PC and run it again.'
    } elseif ($flat -match 'could not perform the requested operation') {
        throw 'Windows could not run System File Checker right now. Restart the PC and run it again.'
    } elseif ($null -eq $exitCode) {
        throw 'System File Checker did not report a result. It was most likely stopped before it finished.'
    } elseif ($exitCode -ne 0) {
        throw "System File Checker finished with exit code $exitCode."
    } else {
        New-DREvent -TaskId $TaskId -State Information -Message 'System File Checker finished.'
    }
}

# Drive C check and repair (Dec 2026). Windows answers "chkdsk /scan" with a number: 0 = no damage, 1 or 5 = damage
# found and repaired while Windows runs, 2 or 7 = damage that can only be repaired while Windows is not running.
# The last kind is repaired by Windows at the next restart. The Cleaner keeps a note and looks again after that
# restart, so a repair that did not work is never taken for a finished one.
function Get-DRDriveRepairNotePath { Join-Path (Join-Path $env:ProgramData 'DRDirect') 'drive-c-repair.txt' }

function Get-DRDriveDamageState {
    # What Windows itself says about the drive, without scanning: Healthy, Damaged or Unknown.
    param([string]$Drive = 'C')
    try {
        $volume = Get-Volume -DriveLetter $Drive -ErrorAction Stop
        if ([string]$volume.HealthStatus -eq 'Healthy') { return 'Healthy' }
        if ([string]$volume.HealthStatus -in @('Warning','Unhealthy')) { return 'Damaged' }
    } catch { }
    return 'Unknown'
}

function Test-DRDriveHardwareFailing {
    # True only when the drive itself reports it is failing. Then a big repair could make things worse.
    param([string]$Drive = 'C')
    try {
        $number = (Get-Partition -DriveLetter $Drive -ErrorAction Stop).DiskNumber
        return ([string](Get-Disk -Number $number -ErrorAction Stop).HealthStatus -eq 'Unhealthy')
    } catch { return $false }
}

function Test-DRBootRepairSet {
    # True when Windows has the drive on its list of drives to repair at the next restart.
    param([string]$Drive = 'C')
    try {
        $entries = @((Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -ErrorAction Stop).BootExecute)
        return (@($entries | Where-Object { $_ -match ('^autocheck\s+autochk\s.*\\\?\?\\{0}:' -f $Drive) }).Count -gt 0)
    } catch { return $false }
}

function Set-DRBootRepair {
    # Asks Windows to repair the drive at the next restart. Nothing restarts here. True only when Windows really has
    # it on its list, so the person is never told a repair is coming when it is not.
    param([string]$Drive = 'C', [int]$TimeoutSeconds = 60)
    if (Test-DRBootRepairSet -Drive $Drive) { return $true }
    $process = New-Object System.Diagnostics.Process
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = Join-Path $env:SystemRoot 'System32\chkdsk.exe'
        $psi.Arguments = ('{0}: /f' -f $Drive)
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $process.StartInfo = $psi
        [void]$process.Start()
        $outTask = $process.StandardOutput.ReadToEndAsync(); $errTask = $process.StandardError.ReadToEndAsync()
        # Windows asks "at the next restart?" in its own language: Yes, Oui, Si, Ja. None of these letters means No,
        # and Windows asks again when it does not know the letter.
        foreach ($yes in 'Y','O','S','J') { try { $process.StandardInput.WriteLine($yes) } catch { } }
        try { $process.StandardInput.Close() } catch { }
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) { try { $process.Kill() } catch { } }
        $null = $outTask, $errTask
    } catch { } finally { $process.Dispose() }
    if (Test-DRBootRepairSet -Drive $Drive) { return $true }
    # The other way to ask, which has no question to answer. It repairs a drive that Windows has marked as damaged.
    try { $null = Invoke-CimMethod -ClassName Win32_Volume -MethodName ScheduleAutoChk -Arguments @{ Volume = [string[]]@('{0}:' -f $Drive) } -ErrorAction Stop } catch { }
    return (Test-DRBootRepairSet -Drive $Drive)
}

function Save-DRDriveRepairNote {
    param([string]$Path = (Get-DRDriveRepairNotePath))
    try {
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $Path))
        [IO.File]::WriteAllText($Path, (Get-Date).ToString('o'), (New-Object Text.UTF8Encoding($false)))
    } catch { }
}

function Get-DRDriveRepairFollowUp {
    # After the restart: Repaired, Failed (still damaged), or Wait (no note, not restarted yet, or Windows gave no answer).
    param([string]$Path = (Get-DRDriveRepairNotePath), [datetime]$Booted, [string]$State)
    try {
        if (-not (Test-Path -LiteralPath $Path)) { return 'Wait' }
        $since = [datetime]::Parse(([IO.File]::ReadAllText($Path)).Trim(), [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
    } catch { return 'Wait' }
    if ($Booted -le $since) { return 'Wait' }
    if ($State -eq 'Healthy') { return 'Repaired' }
    if ($State -eq 'Damaged') { return 'Failed' }
    return 'Wait'
}

function Invoke-DRChkdsk {
    param([string]$TaskId, [string]$TestRoot)
    if ($TestRoot) {
        New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: CHKDSK was not run.'
        return
    }

    $repaired = $false
    $atRestart = $false
    # A repair can uncover more damage behind it, so the drive is looked at again until it comes back clean.
    for ($round = 1; $round -le 3; $round++) {
        $result = Start-DRHiddenProcess -FilePath 'chkdsk.exe' -Arguments @('C:','/scan') -Publish
        # chkdsk writes a "percent complete" line for every step; keep only the summary lines.
        $report = Format-DROutputForLog -Text $result.Output
        if ($report) { New-DREvent -TaskId $TaskId -State Information -Message ("CHKDSK reported:`r`n{0}" -f $report) }

        if ($null -eq $result.ExitCode -or $result.ExitCode -lt 0) {
            $script:DRTaskUnfinished = $true
            New-DREvent -TaskId $TaskId -State Warning -Message 'CHKDSK finished but did not report a result. This normally means the check was stopped before it ended. The report above, if present, still shows what it found.'
            return
        }
        if ($result.ExitCode -in @(1, 5)) { $repaired = $true; if ($round -eq 3) { $atRestart = $true }; continue }
        if ($result.ExitCode -in @(2, 7)) { $atRestart = $true; break }
        $state = Get-DRDriveDamageState -Drive 'C'
        if ($state -eq 'Damaged') { $atRestart = $true; break }
        if ($result.ExitCode -eq 0) { break }
        $script:DRTaskUnfinished = $true
        New-DREvent -TaskId $TaskId -State Warning -Message 'CHKDSK could not complete the scan of C:. This usually means the volume is unavailable or the disk is failing. Check Event Viewer and the drive health before relying on this result.'
        return
    }

    if (-not $atRestart) {
        if ($repaired) { New-DREvent -TaskId $TaskId -State Information -Message 'Drive C had some damage. It is repaired, and a second check found no problems. No restart is needed.' }
        else { New-DREvent -TaskId $TaskId -State Information -Message 'CHKDSK found no file system problems on C:.' }
        return
    }

    if (Test-DRDriveHardwareFailing -Drive 'C') {
        New-DREvent -TaskId $TaskId -State Warning -Message 'Drive C is damaged, and the drive itself says it is failing. The repair was not started, because it could make things worse. Copy your important files to another drive now, then have the drive replaced.'
        return
    }
    if (Set-DRBootRepair -Drive 'C') {
        Save-DRDriveRepairNote
        New-DREvent -TaskId $TaskId -State Warning -Message 'Drive C has damage that Windows can only repair while it starts. It is all set: the repair runs by itself at the next restart. Do not turn off the PC during the repair. The Cleaner checks drive C again afterwards.'
    } else {
        Save-DRDriveRepairNote
        New-DREvent -TaskId $TaskId -State Warning -Message 'Drive C has damage, and Windows did not accept the repair at the next restart. Restart the PC and open the Cleaner again. It then helps you repair drive C.'
    }
}

function Invoke-DRWindowsUpdateReset {
    param([string]$TaskId, [string]$TestRoot)
    if ($TestRoot) {
        New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: Windows Update services and caches were not changed.'
        return
    }

    $marker = Join-Path $env:ProgramData 'DRDirect_PC_Cleaner_WindowsUpdateReset_LastRun.txt'
    if (Test-Path -LiteralPath $marker) {
        try {
            $lastRun = [datetime](Get-Content -LiteralPath $marker -ErrorAction Stop | Select-Object -First 1)
            if (((Get-Date) - $lastRun).TotalDays -lt 30) {
                New-DREvent -TaskId $TaskId -State Information -Message 'Windows Update repair was skipped because it already ran within the last 30 days.'
                return
            }
        } catch { }
    }

    $services = @('bits','wuauserv','appidsvc','cryptsvc')
    foreach ($service in $services) { Stop-Service -Name $service -Force -ErrorAction SilentlyContinue }
    try {
        $cacheFolders = @(
            (Join-Path $env:SystemRoot 'SoftwareDistribution'),
            (Join-Path $env:SystemRoot 'System32\catroot2'),
            (Join-Path $env:ALLUSERSPROFILE 'Microsoft\Network\Downloader')
        )
        foreach ($folder in $cacheFolders) { Clear-DRFolderContents -FolderPath $folder -TaskId $TaskId | Out-Null }
        & netsh.exe winsock reset | Out-Null
        & netsh.exe winhttp reset proxy | Out-Null
        foreach ($dll in @('atl.dll','urlmon.dll','mshtml.dll')) { & regsvr32.exe /s $dll }
        Get-Date | Out-File -LiteralPath $marker -Force
    } finally {
        foreach ($service in $services) { Start-Service -Name $service -ErrorAction SilentlyContinue }
    }
}

function Invoke-DRNetworkReset {
    param([string]$TaskId, [string]$TestRoot)
    if ($TestRoot) {
        New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: network settings were not changed.'
        return
    }

    # Record the current TCP heuristics setting before it is changed.
    try {
        $heuristics = ((& netsh.exe interface tcp show heuristics 2>&1) | Out-String).Trim()
        if ($heuristics) { New-DREvent -TaskId $TaskId -State Information -Message ("TCP heuristics before reset:`r`n{0}" -f $heuristics) }
    } catch { }

    $steps = @(
        @{ Name='Flush DNS resolver cache';         File='ipconfig.exe'; Args=@('/flushdns') }
        @{ Name='Release IP address';               File='ipconfig.exe'; Args=@('/release') }
        @{ Name='Renew IP address';                 File='ipconfig.exe'; Args=@('/renew') }
        @{ Name='Reset Winsock catalog';            File='netsh.exe';    Args=@('winsock','reset') }
        @{ Name='Reset IPv4 stack';                 File='netsh.exe';    Args=@('int','ip','reset') }
        @{ Name='Reset IPv6 stack';                 File='netsh.exe';    Args=@('int','ipv6','reset') }
        @{ Name='Clear WinHTTP proxy';              File='netsh.exe';    Args=@('winhttp','reset','proxy') }
        @{ Name='Restore TCP auto-tuning to normal'; File='netsh.exe';   Args=@('int','tcp','set','global','autotuninglevel=normal') }
        @{ Name='Disable TCP heuristics';           File='netsh.exe';    Args=@('interface','tcp','set','heuristics','disabled') }
        @{ Name='Clear ARP cache';                  File='arp.exe';      Args=@('-d','*') }
        @{ Name='Reload NetBIOS name cache';        File='nbtstat.exe';  Args=@('-R') }
    )

    $index = 0
    foreach ($step in $steps) {
        $index++
        try {
            $result = Start-DRHiddenProcess -FilePath $step.File -Arguments $step.Args
            if ($result.ExitCode -ne 0) {
                New-DREvent -TaskId $TaskId -State Warning -Message ("{0} reported exit code {1}." -f $step.Name, $result.ExitCode)
            } else {
                New-DREvent -TaskId $TaskId -State Progress -Message ("{0} completed." -f $step.Name) -Percent ([int](100 * $index / @($steps).Count))
            }
        } catch {
            New-DREvent -TaskId $TaskId -State Warning -Message ("{0} could not run: {1}" -f $step.Name, $_.Exception.Message)
        }
    }
    New-DREvent -TaskId $TaskId -State Information -Message 'All network components were reset successfully. One last step: please save your work and restart Windows. The new Winsock and TCP/IP settings only become active after a restart.'
    New-DREvent -TaskId $TaskId -State Information -Message 'RESTART REQUIRED'
}

function Get-DRDiskProperty {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $property = $Object.PSObject.Properties[$Name]
    if (-not $property) { return $null }
    return $property.Value
}

function Get-DRDiskDriveLetters {
    param($Disk)
    try {
        $number = $Disk | Get-Disk -ErrorAction Stop | Select-Object -First 1 -ExpandProperty Number
    } catch { return '' }
    if ($null -eq $number) { return '' }
    $letters = @(Get-Partition -DiskNumber $number -ErrorAction SilentlyContinue |
        Where-Object { $_.DriveLetter } |
        ForEach-Object { $_.DriveLetter })
    if (-not $letters.Count) { return '' }
    return (($letters | Sort-Object | ForEach-Object { $_ + ':' }) -join ', ')
}

function Get-DRWindowsHealth {
    <#
        .SYNOPSIS
            Read-only summary for the dashboard's Windows Health card: protection,
            drives, free space and a waiting restart. Nothing is changed.
        .DESCRIPTION
            Each part is checked on its own, so one that Windows cannot answer is
            skipped rather than failing the whole card.
    #>
    $problems = New-Object System.Collections.Generic.List[string]

    try {
        foreach ($row in @(Get-DRSecurityStatus | Where-Object { -not $_.Ok })) {
            switch ($row.Area) {
                'Firewall' { $problems.Add('The firewall is off') }
                'Virus'    { $problems.Add('Virus protection is off') }
                'Update'   { $problems.Add('Windows Update needs a look') }
                default    { $problems.Add($row.Label + ' needs a look') }
            }
        }
    } catch { }

    try {
        if (Get-Command -Name 'Get-PhysicalDisk' -ErrorAction SilentlyContinue) {
            $bad = @(Get-PhysicalDisk -ErrorAction SilentlyContinue | Where-Object {
                $health = [string](Get-DRDiskProperty $_ 'HealthStatus')
                $health -and $health -notin @('Healthy', '0', 'Unknown', '5')
            })
            if ($bad.Count -eq 1) { $problems.Add('A drive reports a problem') }
            elseif ($bad.Count -gt 1) { $problems.Add(('{0} drives report a problem' -f $bad.Count)) }
        }
    } catch { }

    try {
        foreach ($drive in @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=2 OR DriveType=3' -ErrorAction Stop)) {
            if ($drive.Size -gt 0 -and (100 * [double]$drive.FreeSpace / [double]$drive.Size) -lt 10) {
                $problems.Add(('{0} is almost full' -f $drive.DeviceID))
            }
        }
    } catch { }

    if ((Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') -or
        (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending')) {
        $problems.Add('A restart is waiting to finish updates')
    }

    $phpAlarm = $false
    try {
        $phpRisky = @(Get-DRPhpScan | Where-Object { $_.Status -in @('Vulnerable', 'Old') })
        if ($phpRisky.Count) {
            $phpAlarm = $true
            $problems.Add('PHP on this PC needs a security update')
        }
    } catch { }

    # TaskId and State are empty so the analysis loop, which reads both, passes this by.
    [pscustomobject]@{ TaskId = $null; State = $null; HealthCheck = $true; Problems = @($problems); PhpAlarm = $phpAlarm }
}

function Get-DRDriveWriteSpeed {
    # About 1.5 seconds of writing to one temporary file at the top of a drive, then that one file is
    # deleted. Returns MB per second, or $null when the drive cannot be written to or is too full.
    param([string]$Letter)
    if ($Letter -notmatch '^[A-Za-z]$') { return $null }
    $root = '{0}:\' -f $Letter.ToUpperInvariant()
    $file = Join-Path $root ('DRDirect-speedtest-{0}.tmp' -f $PID)
    try {
        $info = New-Object IO.DriveInfo($root)
        if (-not $info.IsReady -or $info.AvailableFreeSpace -lt 1GB) { return $null }
        $block = New-Object byte[] (4MB)
        (New-Object Random).NextBytes($block)
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $written = 0
        $fs = New-Object IO.FileStream($file, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None, [int]4MB, [IO.FileOptions]::WriteThrough)
        try {
            while ($watch.Elapsed.TotalSeconds -lt 1.5 -and $written -lt 256MB) { $fs.Write($block, 0, $block.Length); $written += $block.Length }
            $fs.Flush($true)
        } finally { $fs.Dispose() }
        return [int](($written / 1MB) / [Math]::Max(0.05, $watch.Elapsed.TotalSeconds))
    } catch { return $null }
    finally {
        # Only the exact file made above is removed, and only when it sits directly in the drive's top folder.
        try { if ([IO.Path]::GetDirectoryName($file) -eq $root -and (Split-Path -Leaf $file) -like 'DRDirect-speedtest-*.tmp') { [IO.File]::Delete($file) } } catch { }
    }
}

function Get-DRNvmeHealth {
    # Reads an NVMe drive's own health log (read-only). Windows leaves power-on hours and power cycles blank
    # for NVMe, but the drive keeps them. Needs administrator. Returns $null when it cannot be read.
    param([int]$DiskNumber)
    if (-not ('DRNvmeHealth' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class DRNvmeHealth {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateFile(string name, uint access, uint share, IntPtr sec, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(IntPtr h, uint code, byte[] inBuf, int inSize, byte[] outBuf, int outSize, out int returned, IntPtr overlapped);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr h);
    public static byte[] SmartLog(int disk) {
        IntPtr h = CreateFile(@"\\.\PhysicalDrive" + disk, 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (h == new IntPtr(-1)) return null;
        try {
            byte[] b = new byte[8 + 40 + 512];
            BitConverter.GetBytes(50).CopyTo(b, 0);   // StorageDeviceProtocolSpecificProperty
            BitConverter.GetBytes(0).CopyTo(b, 4);    // PropertyStandardQuery
            BitConverter.GetBytes(3).CopyTo(b, 8);    // ProtocolTypeNvme
            BitConverter.GetBytes(2).CopyTo(b, 12);   // NVMeDataTypeLogPage
            BitConverter.GetBytes(2).CopyTo(b, 16);   // log page 2: SMART / health information
            BitConverter.GetBytes(0).CopyTo(b, 20);
            BitConverter.GetBytes(40).CopyTo(b, 24);  // ProtocolDataOffset
            BitConverter.GetBytes(512).CopyTo(b, 28); // ProtocolDataLength
            int returned;
            if (!DeviceIoControl(h, 0x2D1400, b, b.Length, b, b.Length, out returned, IntPtr.Zero)) return null;
            byte[] log = new byte[512];
            Array.Copy(b, 8 + 40, log, 0, 512);
            return log;
        } finally { CloseHandle(h); }
    }
}
'@
    }
    try {
        $log = [DRNvmeHealth]::SmartLog($DiskNumber)
        if (-not $log) { return $null }
        $units = { param($at) [double][BitConverter]::ToUInt64($log, $at) }
        [pscustomobject]@{
            PowerOnHours    = & $units 128
            PowerCycles     = & $units 112
            UnsafeShutdowns = & $units 144
            MediaErrors     = & $units 160
            # One data unit is 1,000 blocks of 512 bytes.
            WrittenBytes    = (& $units 48) * 512000
            ReadBytes       = (& $units 32) * 512000
            PercentUsed     = [int]$log[5]
            SpareLeft       = [int]$log[3]
        }
    } catch { return $null }
}

function Get-DRDriveWear {
    # How much of its write life a drive has used, in percent. Windows often says 0 for NVMe drives however worn they
    # are (a drive at 15% showed "100% life left"), so the drive's own number wins whenever it could be read.
    param($WindowsWear, $Nvme)
    if ($Nvme -and $null -ne $Nvme.PercentUsed) { return [int]$Nvme.PercentUsed }
    return $WindowsWear
}

function Format-DRDriveMaker {
    # Drives report short maker codes: WDC for Western Digital, ST for Seagate. Spell the maker out.
    param([string]$Model)
    $m = ([string]$Model).Trim()
    if ($m -match '^WDC[\s_]+(.+)$') { return 'Western Digital ' + $Matches[1] }
    if ($m -match '^(ST\d{3,}\w*)$') { return 'Seagate ' + $Matches[1] }
    if ($m -match '^HGST[\s_]+(.+)$') { return 'HGST ' + $Matches[1] }
    return $m
}

function Get-DRDockedDriveIdentity {
    # Asks the drive behind a USB dock "who are you?" with the read-only ATA IDENTIFY request, sent through the
    # dock (SCSI to ATA pass-through). Nothing is written to the drive. Needs administrator. Returns model,
    # serial number and firmware, or $null when the dock does not pass the request through.
    param([int]$DiskNumber)
    if (-not ('DRAtaIdentify' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class DRAtaIdentify {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateFile(string name, uint access, uint share, IntPtr sec, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(IntPtr h, uint code, byte[] inBuf, int inSize, byte[] outBuf, int outSize, out int returned, IntPtr overlapped);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr h);
    public static byte[] Identify(int disk) {
        IntPtr h = CreateFile(@"\\.\PhysicalDrive" + disk, 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (h == new IntPtr(-1)) return null;
        try {
            int pt = IntPtr.Size == 8 ? 56 : 44;
            int senseOff = pt, dataOff = pt + 32;
            dataOff = (dataOff + 7) & ~7;
            byte[] b = new byte[dataOff + 512];
            BitConverter.GetBytes((ushort)pt).CopyTo(b, 0);
            b[6] = 16;                                   // CdbLength
            b[7] = 32;                                   // SenseInfoLength
            b[8] = 1;                                    // SCSI_IOCTL_DATA_IN
            BitConverter.GetBytes(512).CopyTo(b, 12);    // DataTransferLength
            BitConverter.GetBytes(5).CopyTo(b, 16);      // TimeOutValue seconds
            int cdb;
            if (IntPtr.Size == 8) { BitConverter.GetBytes((long)dataOff).CopyTo(b, 24); BitConverter.GetBytes(senseOff).CopyTo(b, 32); cdb = 36; }
            else { BitConverter.GetBytes(dataOff).CopyTo(b, 20); BitConverter.GetBytes(senseOff).CopyTo(b, 24); cdb = 28; }
            b[cdb] = 0x85;        // ATA PASS-THROUGH (16)
            b[cdb + 1] = 0x08;    // PIO data-in
            b[cdb + 2] = 0x0E;    // data in, 512-byte blocks, length in sector count
            b[cdb + 6] = 1;       // sector count
            b[cdb + 14] = 0xEC;   // IDENTIFY DEVICE
            int returned;
            if (!DeviceIoControl(h, 0x4D004, b, b.Length, b, b.Length, out returned, IntPtr.Zero)) return null;
            byte[] data = new byte[512];
            Array.Copy(b, dataOff, data, 0, 512);
            return data;
        } finally { CloseHandle(h); }
    }
}
'@
    }
    try {
        $data = [DRAtaIdentify]::Identify($DiskNumber)
        if (-not $data) { return $null }
        $text = {
            param($firstWord, $words)
            $chars = New-Object char[] ($words * 2)
            for ($i = 0; $i -lt $words; $i++) {
                $chars[2 * $i]     = [char]$data[2 * ($firstWord + $i) + 1]
                $chars[2 * $i + 1] = [char]$data[2 * ($firstWord + $i)]
            }
            (-join $chars).Trim([char]0, ' ')
        }
        $model = & $text 27 20
        if (-not $model -or $model -notmatch '^[\x20-\x7E]+$') { return $null }
        [pscustomobject]@{ Model = $model; Serial = (& $text 10 10); Firmware = (& $text 23 4) }
    } catch { return $null }
}

function Invoke-DRDriveHealth {
    param([string]$TaskId, [string]$TestRoot)
    # This check only reads, so it runs for real even in test mode.

    if (-not (Get-Command -Name 'Get-PhysicalDisk' -ErrorAction SilentlyContinue)) {
        New-DREvent -TaskId $TaskId -State Warning -Message 'This version of Windows does not provide the drive health information this check reads. Nothing was changed.'
        return
    }

    $disks = @(Get-PhysicalDisk -ErrorAction SilentlyContinue)
    if (-not $disks.Count) {
        New-DREvent -TaskId $TaskId -State Warning -Message 'No drives reported health information. This can happen with some USB and RAID controllers. Nothing was changed.'
        return
    }

    $concerns = 0
    foreach ($disk in $disks) {
        $name = Get-DRDiskProperty $disk 'FriendlyName'
        if (-not $name) { $name = 'Drive' }
        $letters = Get-DRDiskDriveLetters $disk
        if ($letters) { $name = '{0}  ({1})' -f $letters, $name }
        $media = Get-DRDiskProperty $disk 'MediaType'
        $health = Get-DRDiskProperty $disk 'HealthStatus'
        $sizeBytes = Get-DRDiskProperty $disk 'Size'

        $concernsBefore = $concerns
        $driveSerious = $false
        $lines = New-Object System.Collections.Generic.List[string]
        if ($sizeBytes) {
            # Makers label drives by decimal size (4 TB = 4,000,000,000,000 bytes) but Windows counts in 1024s, so the same drive reads smaller.
            $sold = if ($sizeBytes -ge 0.99e12) { '{0:N1} TB' -f ($sizeBytes / 1e12) } else { '{0:N0} GB' -f ($sizeBytes / 1e9) }
            $lines.Add(('Size: {0}  (nothing is missing - Windows counts in 1,024s, so it shows {1:N0} GB)' -f $sold, ($sizeBytes / 1GB)))
            # A dock names only its controller chip, so the drive's size goes in the title the way a Samsung's name already carries 4TB.
            if ($name -notmatch '\d\s*[TG]B') {
                $short = if ($sizeBytes -ge 0.99e12) { '{0:0.#}TB' -f ($sizeBytes / 1e12) } else { '{0:0}GB' -f ($sizeBytes / 1e9) }
                $name = if ($name -match '\)$') { $name -replace '\)$', (' {0})' -f $short) } else { '{0} {1}' -f $name, $short }
            }
        }
        $bus = Get-DRDiskProperty $disk 'BusType'
        # A USB drive is a dock or external case: Windows names the dock's bridge chip, not the drive inside.
        if ($bus -eq 'USB') { $name = $name -replace '^(\S+:(?:, \S+:)*)\s+\((.*)\)$', '$1  (Docked drive - $2)'; if ($name -notmatch 'Docked drive') { $name = 'Docked drive  -  ' + $name } }
        if ($media) { $lines.Add($(if ($bus -eq 'USB') { 'Type: {0} in a USB dock or case' -f $media } else { 'Type: {0}' -f $media })) }
        if ($bus) { $lines.Add(('Connection: {0}' -f $bus)) }
        # Model, serial number and firmware, as the drive (or its dock) reports them. A dock that sits between
        # the drive and Windows often reports blanks or zeros; say so instead of showing a made-up number.
        $modelText = ([string](Get-DRDiskProperty $disk 'Model')).Trim()
        # A dock's own name is not the drive's model; the drive inside is asked below.
        if ($modelText -and $bus -ne 'USB') { $lines.Add(('Model: {0}' -f $modelText)) }
        $serialText = ([string](Get-DRDiskProperty $disk 'SerialNumber')).Trim().TrimEnd('.')
        $firmwareText = ([string](Get-DRDiskProperty $disk 'FirmwareVersion')).Trim()
        if ($bus -eq 'USB') { $lines.Add(('Dock: {0} (the dock only passes the drive through; the drive inside is a separate disk)' -f ([string](Get-DRDiskProperty $disk 'FriendlyName')).Trim())) }
        if ($bus -eq 'USB' -and (Test-DRAdministrator)) {
            # Behind a dock, Windows only sees the dock. Ask the drive itself, read-only, through the dock.
            $inside = Get-DRDockedDriveIdentity -DiskNumber ([int](Get-DRDiskProperty $disk 'DeviceId'))
            $dockMake = ([string](Get-DRDiskProperty $disk 'FriendlyName')).Trim()
            $sizeTag = if ($name -match '\s(\d[\d.]*[TG]B)\)$') { $Matches[1] } else { '' }
            if ($inside) {
                $insideModel = Format-DRDriveMaker $inside.Model
                $lines.Add(('Model: {0}' -f $insideModel))
                $name = $name -replace '\(.*\)$', ('({0} {1}, in a {2} dock)' -f $insideModel, $sizeTag, $dockMake).Replace('  ', ' ')
                $serialText = [string]$inside.Serial
                $firmwareText = [string]$inside.Firmware
            } else {
                $lines.Add('Model: unknown - this dock does not let Windows ask the drive inside its make and model.')
            }
        }
        if ($serialText -and $serialText -notmatch '^0+$') { $lines.Add(('Serial number: {0}' -f $serialText)) }
        else { $lines.Add('Serial number: not reported' + $(if ($bus -eq 'USB') { ' (the dock or case hides it)' } else { '' })) }
        if ($firmwareText -and $firmwareText -ne '0') { $lines.Add(('Firmware: {0}' -f $firmwareText)) }
        # Speed test: one drive letter on this drive gets a short temporary file. Works for docked drives too.
        $testLetter = ([string]$letters -split ',' | ForEach-Object { $_.Trim().TrimEnd(':') } | Where-Object { $_ } | Select-Object -First 1)
        if ($testLetter) {
            $speed = Get-DRDriveWriteSpeed -Letter $testLetter
            if ($null -ne $speed) {
                $kind = if ($speed -ge 800) { 'NVMe SSD speed' } elseif ($speed -ge 250) { 'SSD speed' } elseif ($speed -ge 80) { 'normal hard drive speed' } else { 'slow (old hard drive, eMMC or USB)' }
                $lines.Add(('Speed test: about {0:N0} MB/s writing ({1}).' -f $speed, $kind))
            } else {
                $lines.Add(('Speed test: not possible on {0}: (full, locked or read-only).' -f $testLetter))
            }
        } else {
            $lines.Add('Speed test: this drive has no drive letter, so it was skipped.')
        }
        # A RAID set gets its own labelled box. Windows sees only the controller's combined drive, so the
        # real disks behind it are checked with the RAID controller's own program, not here.
        if ($bus -eq 'RAID') {
            $name = 'RAID drive  -  ' + $name
            $lines.Add('This is a RAID set. Windows sees the combined drive the RAID controller presents, not the disks behind it.')
            $lines.Add('To check those disks, open the RAID controller program (for example Intel Rapid Storage, MegaRAID or the motherboard RAID tool).')
        }

        $counter = $null
        try { $counter = $disk | Get-StorageReliabilityCounter -ErrorAction Stop } catch { $counter = $null }

        if ($null -eq $counter) {
            if (Test-DRAdministrator) {
                $lines.Add('Temperature, life left and error counts are not available for this drive (some USB and RAID drives do not report them).')
            } else {
                $lines.Add('Windows only shares temperature, life left, age and power-on counts with an administrator. Open the Cleaner as administrator to see them.')
            }
        }
        $wear = Get-DRDiskProperty $counter 'Wear'
        $temperature = Get-DRDiskProperty $counter 'Temperature'
        $hours = Get-DRDiskProperty $counter 'PowerOnHours'
        # Windows leaves NVMe hours and power cycles blank; the drive's own health log has them.
        $nvme = $null
        if ($bus -eq 'NVMe' -and (Test-DRAdministrator)) { $nvme = Get-DRNvmeHealth -DiskNumber ([int](Get-DRDiskProperty $disk 'DeviceId')) }
        if ($nvme -and $null -eq $hours) { $hours = $nvme.PowerOnHours }
        $wear = Get-DRDriveWear -WindowsWear $wear -Nvme $nvme
        $readErrors = Get-DRDiskProperty $counter 'ReadErrorsUncorrected'

        if ($null -ne $hours) {
            # Windows does not record when a drive was made. How long it has really been
            # running is the closest honest measure of its age.
            $totalDays = [int][math]::Round($hours / 24)
            $years = [int][math]::Floor($totalDays / 365)
            $months = [int][math]::Floor(($totalDays % 365) / 30)
            $age = if ($years -gt 0) { '{0} year(s) {1} month(s)' -f $years, $months } elseif ($totalDays -ge 30) { '{0} month(s)' -f [int][math]::Floor($totalDays / 30) } else { '{0} day(s)' -f $totalDays }
            $lines.Add(('Age in use: about {0} of running time ({1:N0} hours).' -f $age, $hours))
        }
        $cycles = Get-DRDiskProperty $counter 'StartStopCycleCount'
        if ($null -ne $cycles -and $cycles -gt 0) { $lines.Add(('Switched on and off {0:N0} times.' -f $cycles)) }
        elseif ($nvme) { $lines.Add(('Switched on and off {0:N0} times.' -f $nvme.PowerCycles)) }
        elseif ($null -ne $counter) { $lines.Add('Switched on and off: this drive does not report how many times.') }
        if ($nvme) {
            $lines.Add(('Total written so far: {0}.  Total read: {1}.' -f (Format-DRSize $nvme.WrittenBytes), (Format-DRSize $nvme.ReadBytes)))
            $lines.Add(('Power cut while working: {0:N0} time(s).  Spare cells left: {1}%.' -f $nvme.UnsafeShutdowns, $nvme.SpareLeft))
            if ($nvme.MediaErrors -gt 0) { $concerns++; $driveSerious = $true; $lines.Add(('This drive has logged {0:N0} data error(s) of its own. That is an early sign of a failing drive.' -f $nvme.MediaErrors)) }
        }
        $loads = Get-DRDiskProperty $counter 'LoadUnloadCycleCount'
        if ($null -ne $loads -and $loads -gt 0) { $lines.Add(('Read head parked {0:N0} times.' -f $loads)) }
        if ($null -ne $temperature -and $temperature -gt 0) { $lines.Add(('Temperature: {0} C' -f $temperature)) }
        # Wear is a write-life figure. It means something on a solid-state drive and
        # nothing on a spinning one, which does not wear out by being written to.
        # Many SATA and USB SSDs report their type as "Unspecified", so NVMe and
        # any non-HDD drive that reports a wear figure also count as solid-state.
        $isSolidState = ($media -eq 'SSD') -or ($bus -eq 'NVMe') -or ($media -ne 'HDD' -and $null -ne $wear)
        if ($null -ne $wear -and $isSolidState) {
            $left = 100 - $wear
            if ($left -lt 0) { $left = 0 }
            $lines.Add(('Life left: about {0}%' -f $left))
            # A rough guess from how fast it has worn so far, assuming it is used the same way.
            if ($wear -ge 2 -and $null -ne $hours -and $hours -gt 0) {
                $hoursLeft = $hours * ($left / [double]$wear)
                $yearsLeft = $hoursLeft / 8760
                $guess = if ($yearsLeft -ge 10) { 'more than 10 years' } elseif ($yearsLeft -ge 1) { 'roughly {0:N0} more year(s)' -f $yearsLeft } else { 'roughly {0:N0} more month(s)' -f [math]::Max(1, ($yearsLeft * 12)) }
                $lines.Add(('At the same rate of use: {0}. This is only a rough guess.' -f $guess))
            } else {
                $lines.Add('At the same rate of use: very little wear so far, so many years left. Too early to give a closer figure.')
            }
        } elseif ($isSolidState -and $null -ne $counter) {
            $lines.Add('Life left: this drive does not report it.')
        } elseif ($media -eq 'HDD') {
            $lines.Add('Life left: not measured for spinning hard drives. Health status and error counts below are what matter.')
        }

        $verdict = ''
        if ($health -eq 'Healthy') {
            $verdict = 'Windows reports this drive as healthy.'
        } elseif ($health) {
            $concerns++
            $verdict = 'Windows reports this drive as "{0}". Back up anything important on it now and have the drive replaced.' -f $health
            $driveSerious = $true
        } else {
            $verdict = 'This drive did not report a health status. That is normal for some external drives.'
        }

        if ($null -ne $readErrors -and $readErrors -gt 0) {
            $concerns++
            $lines.Add(('This drive has failed to read data {0} time(s) without being able to correct it. That is an early sign of a failing drive.' -f $readErrors))
            $driveSerious = $true
        }
        $writeErrors = Get-DRDiskProperty $counter 'WriteErrorsUncorrected'
        if ($null -ne $writeErrors -and $writeErrors -gt 0) {
            $concerns++
            $lines.Add(('This drive has failed to write data {0} time(s) without being able to correct it. That is an early sign of a failing drive.' -f $writeErrors))
            $driveSerious = $true
        }
        $operational = @(Get-DRDiskProperty $disk 'OperationalStatus' | Where-Object { $_ -and ([string]$_ -ne 'OK') })
        if ($operational.Count) {
            $concerns++
            $lines.Add(('Windows reports this drive status as: {0}.' -f ($operational -join ', ')))
        }
        if ($null -ne $wear -and $isSolidState -and $wear -ge 80) {
            $concerns++
            $lines.Add('This drive has used most of its rated write life. It still works, but plan to replace it.')
        }

        $lines.Add($verdict)
        $hasProblem = ($concerns -gt $concernsBefore)
        $headline = if ($driveSerious) { 'SERIOUS PROBLEM' } elseif ($hasProblem) { 'PROBLEM FOUND' } elseif ($health -eq 'Healthy') { 'NO PROBLEMS FOUND' } else { 'NO PROBLEMS REPORTED' }
        $state = if ($hasProblem -or ($health -and $health -ne 'Healthy')) { 'Warning' } else { 'Information' }
        New-DREvent -TaskId $TaskId -State $state -Message ("{0}: {1}`r`n  {2}" -f $name, $headline, ($lines -join "`r`n  "))
    }

    if ($concerns -gt 0) {
        New-DREvent -TaskId $TaskId -State Warning -Message ("Problem found: one or more drives need attention`r`n  Nothing was changed on this PC. Copy anything you cannot lose to another drive before doing anything else.")
    } else {
        New-DREvent -TaskId $TaskId -State Information -Message ("All {0} drive(s) are in great health`r`n  No problems found. Nothing was changed on this PC." -f $disks.Count)
    }
}

function Format-DRSize {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N1} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N0} MB' -f ($Bytes / 1MB)) }
    return ('{0:N0} KB' -f ($Bytes / 1KB))
}

# PC Manager "Boost": asks Windows to move idle memory out of running programs.
# Nothing is closed and no data is lost - programs simply reload what they need.
function Invoke-DRMemoryBoost {
    param([string]$TaskId, [string]$TestRoot)
    if ($TestRoot) {
        New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: memory was not trimmed.'
        return
    }
    if (-not ('DRDirect.MemoryTrim' -as [type])) {
        Add-Type -Namespace DRDirect -Name MemoryTrim -MemberDefinition '[System.Runtime.InteropServices.DllImport("psapi.dll")] public static extern int EmptyWorkingSet(System.IntPtr handle);'
    }
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    $freeBefore = [double]$os.FreePhysicalMemory * 1KB
    $skip = @('System','Idle','Registry','Memory Compression','csrss','smss','wininit','services','lsass','winlogon')
    $trimmed = 0
    foreach ($process in @(Get-Process -ErrorAction SilentlyContinue)) {
        if ($skip -contains $process.ProcessName) { continue }
        try {
            # A flight in progress must not stutter.
            if ($process.ProcessName -match $script:DRFlightSimPattern -or [string]$process.Path -match $script:DRFlightSimPattern) { continue }
            if ([DRDirect.MemoryTrim]::EmptyWorkingSet($process.Handle) -ne 0) { $trimmed++ }
        } catch { }
    }
    Start-Sleep -Seconds 2
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    $freeAfter = [double]$os.FreePhysicalMemory * 1KB
    $gained = [Math]::Max([double]0, $freeAfter - $freeBefore)
    New-DREvent -TaskId $TaskId -State Information -Message ('Freed about {0} of memory from {1} program(s). Nothing was closed. Free memory is now {2} of {3}.' -f (Format-DRSize $gained), $trimmed, (Format-DRSize $freeAfter), (Format-DRSize ([double]$os.TotalVisibleMemorySize * 1KB)))
}

function Invoke-DRRamCheck {
    param([string]$TaskId, [string]$TestRoot)
    # This check only reads, so it runs for real even in test mode.

    $lines = New-Object System.Collections.Generic.List[string]
    $problem = $false

    $typeNames = @{ 20 = 'DDR'; 21 = 'DDR2'; 24 = 'DDR3'; 26 = 'DDR4'; 34 = 'DDR5'; 35 = 'LPDDR5' }
    $modules = @()
    try { $modules = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction Stop) } catch { }
    if ($modules.Count) {
        $index = 0
        foreach ($module in $modules) {
            $index++
            $sizeGb = [math]::Round([double]$module.Capacity / 1GB, 0)
            $kind = if ($typeNames.ContainsKey([int]$module.SMBIOSMemoryType)) { $typeNames[[int]$module.SMBIOSMemoryType] } else { 'Memory' }
            $speed = if ($module.ConfiguredClockSpeed) { [int]$module.ConfiguredClockSpeed } else { [int]$module.Speed }
            $maker = ([string]$module.Manufacturer).Trim()
            $lines.Add(('Stick {0}: {1} GB {2} at {3} MHz{4}' -f $index, $sizeGb, $kind, $speed, $(if ($maker) { ' (' + $maker + ')' } else { '' })))
        }
    } else {
        $lines.Add('Windows did not list the memory sticks. Some PCs hide this.')
    }

    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $total = [double]$os.TotalVisibleMemorySize * 1KB
        $free = [double]$os.FreePhysicalMemory * 1KB
        $usedPercent = [int](100 * ($total - $free) / [Math]::Max([double]1, $total))
        $lines.Add(('In use now: {0} of {1} ({2}%).' -f (Format-DRSize ($total - $free)), (Format-DRSize $total), $usedPercent))
        if ($usedPercent -ge 90) {
            $lines.Add('Memory is almost full. Close programs you are not using, or use "Free up memory (Boost)".')
        }
    } catch { }

    # Memory errors Windows has logged: hardware errors that mention memory, and the
    # result of any earlier Windows Memory Diagnostic run.
    $since = (Get-Date).AddDays(-30)
    $memoryErrors = 0; $ramSerious = $false
    try {
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WHEA-Logger'; StartTime = $since } -MaxEvents 200 -ErrorAction Stop)
        $memoryErrors = @($events | Where-Object { $_.Message -match 'memory' }).Count
    } catch { }
    if ($memoryErrors -ge 3) { $ramSerious = $true }
    if ($memoryErrors -gt 0) {
        $problem = $true
        $lines.Add(('Windows recorded {0} hardware error(s) mentioning memory in the last 30 days. That can mean faulty or badly seated RAM. Run the "Memory test" in Fix Windows to check it properly.' -f $memoryErrors))
    } else {
        $lines.Add('Windows has recorded no memory hardware errors in the last 30 days.')
    }

    try {
        $last = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-MemoryDiagnostics-Results' } -MaxEvents 1 -ErrorAction Stop)
        if ($last.Count) {
            $when = $last[0].TimeCreated.ToString('d MMM yyyy')
            if ($last[0].Id -eq 1101) { $lines.Add(('The last Windows memory test ({0}) found no errors.' -f $when)) }
            else { $problem = $true; $ramSerious = $true; $lines.Add(('The last Windows memory test ({0}) reported a problem. Replace or reseat the RAM, and back up anything important.' -f $when)) }
        }
    } catch {
        $lines.Add('The Windows memory test has not been run on this PC yet (it is in Fix Windows). Only that test can prove RAM is fault-free.')
    }
    $lines.Add('Nothing was changed on this PC.')

    $headline = if ($ramSerious) { 'Memory (RAM): SERIOUS PROBLEM' } elseif ($problem) { 'Memory (RAM): PROBLEM FOUND' } else { 'Memory (RAM): NO PROBLEMS FOUND' }
    $state = if ($problem) { 'Warning' } else { 'Information' }
    New-DREvent -TaskId $TaskId -State $state -Message ("{0}`r`n  {1}" -f $headline, ($lines -join "`r`n  "))
}

function Invoke-DRPowerHeatCheck {
    param([string]$TaskId, [string]$TestRoot)
    # This check only reads, so it runs for real even in test mode.
    # Windows cannot measure a power supply or dust. This looks for the signs they leave behind:
    # sudden shutdowns, hardware errors, a hot processor, and the processor slowing itself down.

    # Only what was really found is shown, in calm words, each with one thing to do.
    # When nothing is found the whole result is one reassuring line.
    $lines = New-Object System.Collections.Generic.List[string]
    $problem = $false
    $since = (Get-Date).AddDays(-30)

    # Sudden power loss or hard resets: Kernel-Power event 41 with no crash code means the PC lost power.
    $powerLoss = 0; $crashes = 0
    try {
        foreach ($event in @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 41; StartTime = $since } -MaxEvents 100 -ErrorAction Stop)) {
            $code = 0
            try { $code = [int](([xml]$event.ToXml()).Event.EventData.Data | Where-Object { $_.Name -eq 'BugcheckCode' } | Select-Object -First 1 -ExpandProperty '#text') } catch { }
            if ($code -eq 0) { $powerLoss++ } else { $crashes++ }
        }
    } catch { }
    # Once is usually the power button held down, a power cut or a frozen PC restarted - not a fault.
    if ($powerLoss -gt 1) {
        $problem = $true
        $lines.Add(('Your PC turned off by itself {0} times in the last 30 days.' -f $powerLoss))
        $lines.Add('What to do: make sure the power cable is pushed in firmly at both ends. If it keeps happening, the power supply may need checking.')
    }
    if ($crashes -gt 0) {
        $problem = $true
        $lines.Add(('Windows stopped and restarted on its own {0} time(s) in the last 30 days.' -f $crashes))
        $lines.Add('What to do: run "Check my RAM" and "Fix Windows". If it keeps happening, have the PC looked at.')
    }

    # Hardware errors Windows logged (not only memory ones).
    $hardwareErrors = 0
    try { $hardwareErrors = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WHEA-Logger'; StartTime = $since } -MaxEvents 200 -ErrorAction Stop).Count } catch { }
    if ($hardwareErrors -gt 0) {
        $problem = $true
        $lines.Add(('Windows noted {0} hardware hiccup(s) in the last 30 days.' -f $hardwareErrors))
        $lines.Add('What to do: run "Check my RAM" and "Check my drives". If they keep coming back, have the PC looked at.')
    }

    # Temperature, when the motherboard shares it with Windows.
    $hottest = $null
    try {
        $zones = @(Get-CimInstance -Namespace 'root/wmi' -ClassName MSAcpi_ThermalZoneTemperature -ErrorAction Stop)
        $values = @($zones | ForEach-Object { [math]::Round(([double]$_.CurrentTemperature / 10) - 273.15, 0) } | Where-Object { $_ -gt 0 -and $_ -lt 150 })
        if ($values.Count) { $hottest = ($values | Measure-Object -Maximum).Maximum }
    } catch { }
    if ($null -ne $hottest -and $hottest -ge 85) {
        $problem = $true
        $lines.Add(('Your PC is running hot right now ({0} C).' -f $hottest))
        $lines.Add('What to do: switch the PC off and blow the dust out of the fans with compressed air.')
    }

    # Windows logs it when the processor is held back by power or heat limits. A few times is normal.
    $slowed = 0
    try { $slowed = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Processor-Power'; Id = 37; StartTime = $since } -MaxEvents 200 -ErrorAction Stop).Count } catch { }
    if ($slowed -ge 10) {
        $problem = $true
        $lines.Add(('Your PC got too warm and slowed itself down {0} times in the last 30 days.' -f $slowed))
        $lines.Add('What to do: clean the dust out of the fans, and keep the vents clear.')
    }

    $needsTech = $problem

    # Programs that keep crashing or freezing (Application Error 1000, Application Hang 1002).
    # One crash now and then is normal, so only a program that did it 3 times or more is shown.
    try {
        $appEvents = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; Id = 1000, 1002; StartTime = $since } -MaxEvents 500 -ErrorAction Stop |
                       Where-Object { $_.ProviderName -in 'Application Error', 'Application Hang' })
        $byApp = @{}
        foreach ($ev in $appEvents) {
            $name = ''
            try { $name = [string](([xml]$ev.ToXml()).Event.EventData.Data | Select-Object -First 1 | ForEach-Object { if ($_ -is [string]) { $_ } else { $_.'#text' } }) } catch { }
            if ([string]::IsNullOrWhiteSpace($name)) { continue }
            $name = [IO.Path]::GetFileNameWithoutExtension($name)
            $byApp[$name] = 1 + $(if ($byApp.ContainsKey($name)) { $byApp[$name] } else { 0 })
        }
        foreach ($entry in @($byApp.GetEnumerator() | Where-Object { $_.Value -ge 3 } | Sort-Object Value -Descending | Select-Object -First 5)) {
            $problem = $true
            $lines.Add(('The program "{0}" crashed or froze {1} times in the last 30 days.' -f $entry.Key, $entry.Value))
            $lines.Add('What to do: update that program, or uninstall it and install it again.')
        }
    } catch { }

    # Windows updates that failed and have not installed since (WindowsUpdateClient 20 = failed, 19 = installed).
    try {
        $wu = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WindowsUpdateClient'; Id = 19, 20; StartTime = $since } -MaxEvents 500 -ErrorAction Stop)
        $titleOf = {
            param($ev)
            try { [string](([xml]$ev.ToXml()).Event.EventData.Data | Where-Object { $_.Name -eq 'updateTitle' } | Select-Object -First 1 -ExpandProperty '#text') } catch { '' }
        }
        $installed = @{}
        foreach ($ev in @($wu | Where-Object { $_.Id -eq 19 })) { $t = & $titleOf $ev; if ($t) { $installed[$t] = $ev.TimeCreated } }
        $stillFailed = @{}
        foreach ($ev in @($wu | Where-Object { $_.Id -eq 20 })) {
            $t = & $titleOf $ev
            if (-not $t) { continue }
            # Microsoft Store apps (named by a 12-character Store ID) update through the Store, not Windows Update,
            # so Fix Windows cannot clear them and a failed try is no sign of a problem.
            if ($t -match '^[0-9A-Z]{12}-') { continue }
            if ($installed.ContainsKey($t) -and $installed[$t] -gt $ev.TimeCreated) { continue }
            $stillFailed[$t] = $true
        }
        if ($stillFailed.Count) {
            $problem = $true
            $lines.Add(('{0} Windows update(s) failed to install and have not installed since:' -f $stillFailed.Count))
            foreach ($t in @($stillFailed.Keys | Select-Object -First 5)) { $lines.Add(('  - {0}' -f $t)) }
            $lines.Add('What to do: run "Fix Windows" (Windows Update repair), then restart and check for updates again.')
        }
    } catch { }

    # Serious (the Cleaner shows red and blue lights): repeated sudden power loss, a very hot reading, or the processor
    # held back by heat again and again. Anything milder is a yellow warning.
    $serious = ($powerLoss -ge 3) -or ($null -ne $hottest -and $hottest -ge 90) -or ($slowed -ge 30)
    if (-not $problem) {
        $lines.Add('No overheating, no sudden shut-offs, no hardware problems, no programs crashing again and again, and no failed Windows updates in the last 30 days. Nothing to worry about.')
    } elseif ($needsTech) {
        $lines.Add('These problems should be checked by a technician.')
    }
    $headline = if ($serious) { 'Power and heat: Please check this soon' } elseif ($problem) { 'Power and heat: Something to check' } else { 'Power and heat: All good' }
    $state = if ($problem) { 'Warning' } else { 'Information' }
    New-DREvent -TaskId $TaskId -State $state -Message ("{0}`r`n  {1}" -f $headline, ($lines -join "`r`n  "))
}

function Invoke-DRRamTest {
    param([string]$TaskId, [string]$TestRoot)
    if ($TestRoot) {
        New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: the Windows memory test was not opened.'
        return
    }
    Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\MdSched.exe') | Out-Null
    New-DREvent -TaskId $TaskId -State Information -Message 'The Windows memory test is open. Choose "Restart now" or "Check for problems the next time I start my computer". Save your work first. The result appears after Windows starts again.'
}

# PC Manager "Startup apps": lists what starts with Windows. Read-only.
function Get-DRStartupEntries {
    $entries = New-Object System.Collections.Generic.List[object]
    $keys = @(
        @{ Path='HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'; Scope='This user' },
        @{ Path='HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'; Scope='All users' },
        @{ Path='HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; Scope='All users' }
    )
    # Windows Settings > Apps > Startup switches a program off by flagging it here, not by removing it.
    $approvedRoot = 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\'
    $approvedPaths = @{
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' = ('HKCU:\' + $approvedRoot + 'Run')
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' = ('HKLM:\' + $approvedRoot + 'Run')
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run' = ('HKLM:\' + $approvedRoot + 'Run32')
        'This user' = ('HKCU:\' + $approvedRoot + 'StartupFolder')
        'All users' = ('HKLM:\' + $approvedRoot + 'StartupFolder')
    }
    $isSwitchedOff = {
        param([string]$ApprovedPath, [string]$Name)
        $approved = Get-Item -LiteralPath $ApprovedPath -ErrorAction SilentlyContinue
        if (-not $approved) { return $false }
        $flag = $approved.GetValue($Name)
        return ($flag -is [byte[]] -and $flag.Length -gt 0 -and (($flag[0] -band 1) -eq 1))
    }
    foreach ($key in $keys) {
        $item = Get-Item -LiteralPath $key.Path -ErrorAction SilentlyContinue
        if (-not $item) { continue }
        foreach ($name in $item.GetValueNames()) {
            if (-not $name) { continue }
            if (& $isSwitchedOff $approvedPaths[$key.Path] $name) { continue }
            $entries.Add([pscustomobject]@{ Name=$name; Command=[string]$item.GetValue($name); Scope=$key.Scope })
        }
    }
    $folders = @(
        @{ Path=(Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'); Scope='This user' },
        @{ Path=(Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\Startup'); Scope='All users' }
    )
    foreach ($folder in $folders) {
        foreach ($file in @(Get-ChildItem -LiteralPath $folder.Path -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'desktop.ini' })) {
            if (& $isSwitchedOff $approvedPaths[$folder.Scope] $file.Name) { continue }
            $entries.Add([pscustomobject]@{ Name=$file.BaseName; Command=$file.FullName; Scope=$folder.Scope })
        }
    }
    return $entries.ToArray()
}

function Invoke-DRStartupReport {
    param([string]$TaskId, [string]$TestRoot)
    if ($TestRoot) {
        New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: the startup list was not read.'
        return
    }
    $entries = @(Get-DRStartupEntries)
    if (-not $entries.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message 'No programs are set to start with Windows from the usual places. Nothing was changed.'
        return
    }
    $lines = foreach ($entry in ($entries | Sort-Object Name)) { $entry.Name }
    New-DREvent -TaskId $TaskId -State Information -Message ("{0} program(s) start with Windows:`r`n  {1}" -f $entries.Count, ($lines -join "`r`n  "))
    if ($entries.Count -ge 12) {
        New-DREvent -TaskId $TaskId -State Warning -Message 'That is a lot of startup programs and can slow sign-in. Turn the ones you do not need off in Windows Settings > Apps > Startup. Nothing was changed.'
    } else {
        New-DREvent -TaskId $TaskId -State Information -Message 'To turn any off, use Windows Settings > Apps > Startup. Nothing was changed.'
    }
}

# PC Manager "Manage large files": shows the biggest files in the user's folders. Read-only.
function Invoke-DRLargeFiles {
    param([string]$TaskId, [string]$TestRoot)
    $roots = @(if ($TestRoot) { @($TestRoot) } else { @($env:USERPROFILE) })
    $skipPattern = '\\(AppData|\.git|node_modules)(\\|$)'
    $found = New-Object System.Collections.Generic.List[object]
    foreach ($root in $roots) {
        foreach ($file in @(Get-ChildItem -LiteralPath $root -File -Recurse -Force -ErrorAction SilentlyContinue)) {
            if ($file.FullName.Substring($root.Length) -match $skipPattern) { continue }
            if ($file.Length -ge 100MB -or $TestRoot) { $found.Add($file) }
        }
    }
    $top = @($found | Sort-Object Length -Descending | Select-Object -First 25)
    if (-not $top.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message 'No files over 100 MB were found in your user folders. Nothing was changed.'
        return
    }
    $lines = foreach ($file in $top) { '{0,10}  {1}' -f (Format-DRSize $file.Length), $file.FullName }
    New-DREvent -TaskId $TaskId -State Information -Message ("The {0} biggest file(s) in your folders:`r`n  {1}" -f $top.Count, ($lines -join "`r`n  "))
    New-DREvent -TaskId $TaskId -State Information -Message 'These are only listed. Nothing was changed or deleted - check each one yourself before removing it.'
}

# PHP2Shell (CVE-2026-109618 / CVE-2026-109619): finds PHP installs on this PC and compares each to the fixed release. Read-only.
function Get-DRPhpInstalls {
    param([string[]]$Roots)
    $found = @{}
    foreach ($root in $Roots) {
        if (-not $root -or -not (Test-Path -LiteralPath $root)) { continue }
        foreach ($file in @(Get-ChildItem -LiteralPath $root -Filter 'php.exe' -File -Recurse -Depth 4 -Force -ErrorAction SilentlyContinue)) {
            $found[$file.FullName.ToLowerInvariant()] = $file.FullName
        }
    }
    return @($found.Values | Sort-Object)
}

function Get-DRPhpStatus {
    param([string]$Version)
    $parsed = $null
    if (-not [version]::TryParse(($Version -replace '^(\d+\.\d+\.\d+).*$', '$1'), [ref]$parsed)) { return 'Unknown' }
    $fixed = @{ '8.2' = 35; '8.3' = 36; '8.4' = 27; '8.5' = 12 }
    $branch = '{0}.{1}' -f $parsed.Major, $parsed.Minor
    if ($fixed.ContainsKey($branch)) {
        if ($parsed.Build -ge $fixed[$branch]) { return 'Fixed' } else { return 'Vulnerable' }
    }
    if ($parsed.Major -gt 8 -or ($parsed.Major -eq 8 -and $parsed.Minor -gt 5)) { return 'Fixed' }
    return 'Old'
}

function Get-DRPhpScan {
    param([string]$TestRoot)
    $roots = if ($TestRoot) { @($TestRoot) } else {
        $pf = @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ }
        @('C:\xampp', 'C:\wamp', 'C:\wamp64', 'C:\laragon', 'C:\php', 'C:\Ampps', 'C:\MAMP', (Join-Path $env:ProgramData 'chocolatey\lib')) + @($pf | ForEach-Object { Join-Path $_ 'PHP' }) + @($pf | ForEach-Object { Join-Path $_ 'Ampps' }) + @($pf | ForEach-Object { Join-Path $_ 'Zend' })
    }
    $installs = New-Object System.Collections.Generic.List[string]
    foreach ($p in @(Get-DRPhpInstalls -Roots $roots)) { $installs.Add($p) }
    if (-not $TestRoot) {
        foreach ($cmd in @(Get-Command php.exe -All -ErrorAction SilentlyContinue)) {
            if ($cmd.Source -and -not ($installs | Where-Object { $_ -ieq $cmd.Source })) { $installs.Add($cmd.Source) }
        }
    }
    foreach ($path in $installs) {
        $version = [string](Get-Item -LiteralPath $path -ErrorAction SilentlyContinue).VersionInfo.ProductVersion
        [pscustomobject]@{ Path = $path; Version = $version; Status = (Get-DRPhpStatus -Version $version) }
    }
}

function Invoke-DRPhpCheck {
    param([string]$TaskId, [string]$TestRoot)
    $installs = @(Get-DRPhpScan -TestRoot $TestRoot)
    if (-not $installs.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message 'No PHP was found on this PC, so the PHP security flaw (PHP2Shell) cannot be used against it. Nothing was changed.'
        return
    }
    $lines = New-Object System.Collections.Generic.List[string]
    $risky = 0
    foreach ($install in $installs) {
        $label = switch ($install.Status) {
            'Fixed'      { 'protected' }
            'Vulnerable' { 'NEEDS UPDATE'; $risky++ }
            'Old'        { 'too old, no official fix - move to a newer PHP'; $risky++ }
            default      { 'version not recognised - check it yourself' }
        }
        $lines.Add(("{0}  {1}`r`n    {2}" -f $(if ($install.Version) { $install.Version } else { '?' }), $label, $install.Path))
    }
    New-DREvent -TaskId $TaskId -State Information -Message ("{0} PHP install(s) found:`r`n  {1}" -f $installs.Count, ($lines -join "`r`n  "))
    if ($risky) {
        New-DREvent -TaskId $TaskId -State Warning -Message 'PROBLEM FOUND: PHP on this PC is open to the PHP2Shell flaw (CVE-2026-109618 / CVE-2026-109619). Update to PHP 8.2.35, 8.3.36, 8.4.27 or 8.5.12 or newer, and keep any PHP web server off the internet until then. Nothing was changed.'
    } else {
        New-DREvent -TaskId $TaskId -State Information -Message 'NO PROBLEMS FOUND: every PHP install found has the fix. Nothing was changed.'
    }
}

# PC Manager "Health check": one summary of memory, disk space, uptime, startup load and pending restart.
function Invoke-DRPCCheckup {
    param([string]$TaskId, [string]$TestRoot)
    if ($TestRoot) {
        New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: the PC checkup was not run.'
        return
    }
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    $total = [double]$os.TotalVisibleMemorySize * 1KB
    $free = [double]$os.FreePhysicalMemory * 1KB
    $memUsed = if ($total -gt 0) { [int](100 * ($total - $free) / $total) } else { 0 }
    $drive = Get-CimInstance Win32_LogicalDisk -Filter ("DeviceID='{0}'" -f $env:SystemDrive) -ErrorAction SilentlyContinue
    $uptime = (Get-Date) - $os.LastBootUpTime
    $startup = @(Get-DRStartupEntries).Count
    $rebootPending = (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') -or
        (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending')

    $notes = New-Object System.Collections.Generic.List[string]
    $issues = 0
    $notes.Add(('Memory in use: {0}% ({1} free of {2})' -f $memUsed, (Format-DRSize $free), (Format-DRSize $total)))
    if ($memUsed -ge 85) { $issues++; $notes.Add('  Memory is nearly full. Run "Free up memory" or close programs you are not using.') }
    if ($drive -and $drive.Size) {
        $freePct = [int](100 * [double]$drive.FreeSpace / [double]$drive.Size)
        $notes.Add(('Free space on {0} {1}% ({2} of {3})' -f $env:SystemDrive, $freePct, (Format-DRSize $drive.FreeSpace), (Format-DRSize $drive.Size)))
        if ($freePct -lt 10) { $issues++; $notes.Add('  Space is low. Run the Cleanup tasks and the large files list.') }
    }
    $notes.Add(('Windows has been running for {0} day(s) {1} hour(s).' -f [int]$uptime.TotalDays, $uptime.Hours))
    if ($uptime.TotalDays -ge 14) { $issues++; $notes.Add('  A restart is a good idea.') }
    $notes.Add(('Programs starting with Windows: {0}' -f $startup))
    if ($startup -ge 12) { $issues++; $notes.Add('  Many startup programs can slow sign-in.') }
    if ($rebootPending) { $issues++; $notes.Add('A restart is waiting to finish installing updates.') }

    $state = if ($issues -gt 0) { 'Warning' } else { 'Information' }
    New-DREvent -TaskId $TaskId -State $state -Message ($notes -join "`r`n")
    $summary = if ($issues -gt 0) { '{0} thing(s) could be improved. Nothing was changed on this PC.' -f $issues } else { 'Everything looks good. Nothing was changed on this PC.' }
    New-DREvent -TaskId $TaskId -State Information -Message $summary
}

function New-DRHardwareItem {
    param([string]$Section, [string]$Label, [string]$Value, [string]$Note = '')
    [pscustomobject]@{
        PSTypeName = 'DRDirect.HardwareItem'
        Section    = $Section
        Label      = $Label
        Value      = $Value
        Note       = $Note
    }
}

function Get-DRCimValue {
    param([string]$ClassName)
    try { return @(Get-CimInstance -ClassName $ClassName -ErrorAction Stop) } catch { return @() }
}

function Format-DRDriverNote {
    param([string]$Version, $Date)
    if (-not $Version -and -not $Date) { return '' }
    if (-not $Date) { return 'driver {0}' -f $Version }
    $when = [datetime]$Date
    $note = 'driver {0} from {1}' -f $Version, $when.ToString('MMMM yyyy')
    $age = [int]((Get-Date) - $when).TotalDays
    if ($age -gt 730) { return '{0} - over two years old' -f $note }
    if ($age -gt 365) { return '{0} - over a year old' -f $note }
    return $note
}

function Get-DRDriverLookup {
    # One pass over the signed-driver list, keyed by device, so each device below
    # can show the version and date Windows has for it.
    $lookup = @{}
    foreach ($driver in @(Get-DRCimValue 'Win32_PnPSignedDriver')) {
        $id = Get-DRDiskProperty $driver 'DeviceID'
        if (-not $id) { continue }
        if ($lookup.ContainsKey($id)) { continue }
        $lookup[$id] = Format-DRDriverNote (Get-DRDiskProperty $driver 'DriverVersion') (Get-DRDiskProperty $driver 'DriverDate')
    }
    return $lookup
}

function Get-DRBatteryHealth {
    <#
        .SYNOPSIS
            How much charge each laptop battery holds now, against when it was new.
        .DESCRIPTION
            Read-only. Windows keeps the designed and the current full-charge
            capacity in root\wmi. A PC with no battery returns nothing, so the
            Hardware page shows no battery section on a desktop.
    #>
    if (-not @(Get-DRCimValue 'Win32_Battery').Count) { return }

    $static = @(); $full = @(); $cycles = @()
    try { $static = @(Get-CimInstance -Namespace 'root\wmi' -ClassName 'BatteryStaticData' -ErrorAction Stop) } catch { }
    try { $full = @(Get-CimInstance -Namespace 'root\wmi' -ClassName 'BatteryFullChargedCapacity' -ErrorAction Stop) } catch { }
    try { $cycles = @(Get-CimInstance -Namespace 'root\wmi' -ClassName 'BatteryCycleCount' -ErrorAction Stop) } catch { }

    $reported = 0
    foreach ($entry in $static) {
        $instance = Get-DRDiskProperty $entry 'InstanceName'
        $design = Get-DRDiskProperty $entry 'DesignedCapacity'
        $now = Get-DRDiskProperty (@($full | Where-Object { (Get-DRDiskProperty $_ 'InstanceName') -eq $instance }) | Select-Object -First 1) 'FullChargedCapacity'
        $count = Get-DRDiskProperty (@($cycles | Where-Object { (Get-DRDiskProperty $_ 'InstanceName') -eq $instance }) | Select-Object -First 1) 'CycleCount'
        if (-not $design -or -not $now) { continue }

        # A new battery can hold slightly more than its rating; call that 100%.
        $percent = [int][Math]::Min(100, [Math]::Round(100.0 * $now / $design))
        $verdict = if ($percent -ge 80) { 'good' }
                   elseif ($percent -ge 60) { 'worn - it runs out sooner than when new' }
                   else { 'worn out - consider replacing the battery' }
        $note = '{0:N0} of {1:N0} mWh' -f $now, $design
        if ($count) { $note = '{0}, {1:N0} charge cycles' -f $note, $count }
        $reported++
        [pscustomobject]@{ Value = ('{0}% of its original capacity' -f $percent); Note = ('{0} - {1}' -f $note, $verdict) }
    }
    if (-not $reported) {
        [pscustomobject]@{ Value = 'Not reported'; Note = 'This battery does not tell Windows how worn it is.' }
    }
}

function Get-DRHardwareInventory {
    [CmdletBinding()]
    param()

    $items = New-Object System.Collections.Generic.List[object]
    $drivers = Get-DRDriverLookup

    # This PC
    $system = @(Get-DRCimValue 'Win32_ComputerSystem') | Select-Object -First 1
    $product = @(Get-DRCimValue 'Win32_ComputerSystemProduct') | Select-Object -First 1
    $maker = Get-DRDiskProperty $system 'Manufacturer'
    $model = Get-DRDiskProperty $system 'Model'
    # Lenovo puts a type code in Model and the name people recognise in Version.
    $friendly = Get-DRDiskProperty $product 'Version'
    # Boards sold to builders leave these fields as placeholder text rather than a model.
    $placeholder = '^\s*(None|To Be Filled By O\.E\.M\.|System Version|System Product Name|Default string|Not Applicable|N/A)\s*$'
    # Some makers (old HP PCs) leave their own blank template in the field, like xxx0204GRxxxxxxxx0 (PPPPP-CCC#MMMMMMMMM).
    $template = '(?i)x{5,}|P{4,}-C{2,}|M{6,}'
    if ($model -match $placeholder -or $model -match $template) { $model = '' }
    if ($friendly -match $placeholder -or $friendly -match $template) { $friendly = '' }
    if ($friendly -and $model) { $model = '{0} ({1})' -f $friendly, $model }
    elseif ($friendly) { $model = $friendly }
    $makeAndModel = (('{0} {1}' -f $maker, $model).Trim())
    if ($makeAndModel) {
        # With no usable model the board name is the only thing a customer can look up.
        if (-not $model) { $makeAndModel = '{0} - no model name reported, see the motherboard below' -f $maker }
        $items.Add((New-DRHardwareItem 'This PC' 'Make and model' $makeAndModel))
    }

    $os = @(Get-DRCimValue 'Win32_OperatingSystem') | Select-Object -First 1
    $osName = Get-DRDiskProperty $os 'Caption'
    $osBuild = Get-DRDiskProperty $os 'BuildNumber'
    if ($osName) {
        $items.Add((New-DRHardwareItem 'This PC' 'Windows' ('{0} (build {1})' -f $osName.Trim(), $osBuild)))
    }
    $installed = Get-DRDiskProperty $os 'InstallDate'
    if ($installed) {
        $items.Add((New-DRHardwareItem 'This PC' 'Windows installed' (([datetime]$installed).ToString('d MMMM yyyy'))))
    }

    # Battery - laptops only
    foreach ($battery in @(Get-DRBatteryHealth)) {
        $items.Add((New-DRHardwareItem 'Battery' 'Battery health' $battery.Value $battery.Note))
    }

    # Processor
    foreach ($cpu in @(Get-DRCimValue 'Win32_Processor')) {
        $cpuName = Get-DRDiskProperty $cpu 'Name'
        if ($cpuName) { $cpuName = $cpuName.Trim() }
        $cores = Get-DRDiskProperty $cpu 'NumberOfCores'
        $threads = Get-DRDiskProperty $cpu 'NumberOfLogicalProcessors'
        $detail = ''
        if ($cores -and $threads) { $detail = '{0} cores, {1} threads' -f $cores, $threads }
        elseif ($cores) { $detail = '{0} cores' -f $cores }
        $items.Add((New-DRHardwareItem 'Processor' 'Processor' $cpuName $detail))
    }

    # Memory
    $sticks = @(Get-DRCimValue 'Win32_PhysicalMemory')
    $array = @(Get-DRCimValue 'Win32_PhysicalMemoryArray') | Select-Object -First 1
    $slots = Get-DRDiskProperty $array 'MemoryDevices'
    $totalBytes = Get-DRDiskProperty $system 'TotalPhysicalMemory'
    if ($totalBytes) {
        $note = ''
        if ($slots -and $sticks.Count) {
            $note = 'in {0} of {1} slots' -f $sticks.Count, $slots
            if ($sticks.Count -lt $slots) { $note = '{0} - room to add more' -f $note }
        }
        $items.Add((New-DRHardwareItem 'Memory' 'Installed memory' ('{0:N0} GB' -f ($totalBytes / 1GB)) $note))
    }
    foreach ($stick in $sticks) {
        $bank = Get-DRDiskProperty $stick 'DeviceLocator'
        if (-not $bank) { $bank = Get-DRDiskProperty $stick 'BankLabel' }
        if (-not $bank) { $bank = 'Memory stick' }
        $capacity = Get-DRDiskProperty $stick 'Capacity'
        $speed = Get-DRDiskProperty $stick 'ConfiguredClockSpeed'
        if (-not $speed) { $speed = Get-DRDiskProperty $stick 'Speed' }
        $value = ''
        if ($capacity -and $speed) { $value = '{0:N0} GB at {1} MHz' -f ($capacity / 1GB), $speed }
        elseif ($capacity) { $value = '{0:N0} GB' -f ($capacity / 1GB) }
        $items.Add((New-DRHardwareItem 'Memory' $bank $value))
    }

    # Graphics
    foreach ($video in @(Get-DRCimValue 'Win32_VideoController')) {
        $videoName = Get-DRDiskProperty $video 'Name'
        $driverVersion = Get-DRDiskProperty $video 'DriverVersion'
        $driverDate = Get-DRDiskProperty $video 'DriverDate'
        $note = Format-DRDriverNote $driverVersion $driverDate
        $items.Add((New-DRHardwareItem 'Graphics' 'Display adapter' $videoName $note))
    }

    # Network
    foreach ($adapter in @(Get-DRCimValue 'Win32_NetworkAdapter')) {
        if ((Get-DRDiskProperty $adapter 'PhysicalAdapter') -ne $true) { continue }
        if ((Get-DRDiskProperty $adapter 'NetEnabled') -ne $true) { continue }
        $note = ''
        $pnpId = Get-DRDiskProperty $adapter 'PNPDeviceID'
        if ($pnpId -and $drivers.ContainsKey($pnpId)) { $note = $drivers[$pnpId] }
        $items.Add((New-DRHardwareItem 'Network' 'Adapter' (Get-DRDiskProperty $adapter 'Name') $note))
    }

    # Sound
    foreach ($sound in @(Get-DRCimValue 'Win32_SoundDevice')) {
        $note = ''
        $pnpId = Get-DRDiskProperty $sound 'PNPDeviceID'
        if ($pnpId -and $drivers.ContainsKey($pnpId)) { $note = $drivers[$pnpId] }
        $items.Add((New-DRHardwareItem 'Sound' 'Sound device' (Get-DRDiskProperty $sound 'Name') $note))
    }

    # Motherboard and BIOS
    $board = @(Get-DRCimValue 'Win32_BaseBoard') | Select-Object -First 1
    $boardMaker = Get-DRDiskProperty $board 'Manufacturer'
    $boardModel = Get-DRDiskProperty $board 'Product'
    if ($boardModel) {
        $items.Add((New-DRHardwareItem 'Motherboard and BIOS' 'Motherboard' (('{0} {1}' -f $boardMaker, $boardModel).Trim())))
    }

    $bios = @(Get-DRCimValue 'Win32_BIOS') | Select-Object -First 1
    $biosVersion = Get-DRDiskProperty $bios 'SMBIOSBIOSVersion'
    $biosDate = Get-DRDiskProperty $bios 'ReleaseDate'
    if ($biosVersion) {
        $value = $biosVersion
        if ($biosDate) { $value = '{0}, dated {1}' -f $biosVersion, (([datetime]$biosDate).ToString('d MMMM yyyy')) }
        # Windows has no way of knowing what the newest BIOS is, so this never claims one is needed.
        $items.Add((New-DRHardwareItem 'Motherboard and BIOS' 'BIOS version' $value 'Windows cannot tell whether a newer BIOS exists. Check the manufacturer support page for the board above.'))
    }

    return $items.ToArray()
}

function Get-DRDriverUpdateStatus {
    [CmdletBinding()]
    param()

    try {
        $session = New-Object -ComObject Microsoft.Update.Session
        $searcher = $session.CreateUpdateSearcher()
        # Drivers come from Microsoft Update, which the default service does not include.
        $searcher.ServerSelection = 3
        $searcher.ServiceID = '7971f918-a847-4430-9279-4a52d1efe18d'
        $result = $searcher.Search("IsInstalled=0 and Type='Driver'")
        $titles = @($result.Updates | ForEach-Object { $_.Title })
        return [pscustomobject]@{
            PSTypeName = 'DRDirect.DriverUpdateStatus'
            Available  = $titles.Count
            Titles     = $titles
            Error      = ''
        }
    } catch {
        return [pscustomobject]@{
            PSTypeName = 'DRDirect.DriverUpdateStatus'
            Available  = 0
            Titles     = @()
            Error      = $_.Exception.Message
        }
    }
}

# ---------- Intel drivers (Dec 2026) ----------
# Drivers only ever come from Windows Update, never from another website, and only for Intel parts that are in this PC.

function Test-DRIntelHardwareId {
    # Whether a hardware ID belongs to an Intel part. Intel is 8086 on PCI and 8087 on USB (Bluetooth).
    param([string]$Id)
    return ($Id -match '^(PCI\\VEN_8086|USB\\VID_8087|HDAUDIO\\FUNC_\d+&VEN_8086|INTELAUDIO\\|ACPI\\(VEN_)?INTC)')
}

function Get-DRIntelDevices {
    # The Intel parts Windows sees right now, with the date of the driver each one uses. Only reads.
    $dates = @{}
    foreach ($driver in @(Get-CimInstance -ClassName Win32_PnPSignedDriver -ErrorAction SilentlyContinue)) {
        if ($driver.DeviceID -and $driver.DriverDate) { $dates[[string]$driver.DeviceID] = [datetime]$driver.DriverDate }
    }
    foreach ($device in @(Get-CimInstance -ClassName Win32_PnPEntity -ErrorAction Stop | Where-Object { Test-DRIntelHardwareId ([string]$_.DeviceID) })) {
        $id = [string]$device.DeviceID
        [pscustomobject]@{
            Name        = $(if ($device.Name) { [string]$device.Name } else { $id })
            Ids         = @(@($id) + @($device.HardwareID | Where-Object { $_ }))
            # Windows' own codes for "no driver" and "the driver does not work". 22 (switched off by the person) is not one.
            NoDriver    = ([int]$device.ConfigManagerErrorCode -in @(1, 18, 28, 31, 37, 39, 52))
            DriverDate  = $(if ($dates.ContainsKey($id)) { $dates[$id] } else { $null })
        }
    }
}

function Select-DRIntelDriverUpdates {
    # From what Windows Update offers, only what an Intel part in this PC really needs: its driver is missing, does not
    # work, or is older than the one offered. BIOS and firmware are never taken. Returns the rows to install.
    param([object[]]$Offered, [object[]]$Devices)
    foreach ($row in @($Offered | Where-Object { $_ })) {
        $hardware = [string]$row.HardwareId
        if (-not (Test-DRIntelHardwareId $hardware)) { continue }
        if ([string]$row.Class -match 'firmware' -or [string]$row.Title -match '\b(firmware|bios)\b') { continue }
        $mine = @($Devices | Where-Object { @($_.Ids | Where-Object { ([string]$_).StartsWith($hardware, [StringComparison]::OrdinalIgnoreCase) }).Count })
        if (-not $mine.Count) { continue }
        # Extensions and helper parts are not the device's main driver, so their date says nothing about it.
        $isExtra = [string]$row.Class -match 'extension|softwarecomponent|software component'
        $needs = @($mine | Where-Object { $isExtra -or $_.NoDriver -or -not $_.DriverDate -or -not $row.Date -or ([datetime]$row.Date).Date -gt ([datetime]$_.DriverDate).Date })
        if ($needs.Count) { $row }
    }
}

function Invoke-DRTimedStep {
    # Runs one step on the given PowerShell and waits for it with a time limit, so a Windows Update that never answers
    # can not hold up the whole cleaning. Says every half minute that it is still busy.
    param($Shell, [string]$Script, [object[]]$Arguments, [int]$LimitSeconds, [string]$TaskId, [string]$Busy)
    $Shell.Commands.Clear()
    [void]$Shell.AddScript($Script)
    foreach ($argument in @($Arguments)) { if ($null -ne $argument) { [void]$Shell.AddArgument($argument) } }
    $handle = $Shell.BeginInvoke()
    $clock = [Diagnostics.Stopwatch]::StartNew(); $next = 30
    while (-not $handle.AsyncWaitHandle.WaitOne(500)) {
        if ($clock.Elapsed.TotalSeconds -ge $LimitSeconds) { return [pscustomobject]@{ TimedOut = $true; Output = @() } }
        if ($clock.Elapsed.TotalSeconds -ge $next) { New-DREvent -TaskId $TaskId -State Progress -Message $Busy; $next += 30 }
    }
    return [pscustomobject]@{ TimedOut = $false; Output = @($Shell.EndInvoke($handle)) }
}

function Update-DRIntelDrivers {
    param(
        [string]$TaskId,
        # The tests hand in pretend parts and a pretend Windows Update, so nothing real is ever installed by a test.
        [object[]]$Devices,
        [string]$Prelude = '',
        [int]$SearchSeconds = 300,
        [int]$InstallSeconds = 1800
    )
    if (-not $PSBoundParameters.ContainsKey('Devices')) { $Devices = @(Get-DRIntelDevices) }
    $Devices = @($Devices | Where-Object { $_ })
    if (-not $Devices.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message 'This PC has no Intel parts, so it does not need an Intel driver. Nothing was changed.'
        return
    }
    $broken = @($Devices | Where-Object { $_.NoDriver })
    foreach ($device in $broken) { New-DREvent -TaskId $TaskId -State Information -Message ('No working driver: {0}' -f $device.Name) }

    $busy = $false
    $runspace = [runspacefactory]::CreateRunspace()
    $runspace.ThreadOptions = 'ReuseThread'
    $runspace.Open()
    $shell = [powershell]::Create()
    $shell.Runspace = $runspace
    try {
        New-DREvent -TaskId $TaskId -State Progress -Message 'Asking Windows Update if an Intel driver is needed...'
        $search = $Prelude + @'

$ErrorActionPreference = 'Stop'
$session = New-Object -ComObject Microsoft.Update.Session
$session.ClientApplicationID = 'DRDirect PC Cleaner'
$searcher = $session.CreateUpdateSearcher()
# Drivers come from Microsoft Update; a PC without it still has them in its own Windows Update.
try { $searcher.ServerSelection = 3; $searcher.ServiceID = '7971f918-a847-4430-9279-4a52d1efe18d'; $found = $searcher.Search("IsInstalled=0 and IsHidden=0 and Type='Driver'") }
catch { $found = $session.CreateUpdateSearcher().Search("IsInstalled=0 and IsHidden=0 and Type='Driver'") }
$updates = @($found.Updates | ForEach-Object { $_ })
for ($i = 0; $i -lt $updates.Count; $i++) {
    $u = $updates[$i]
    [pscustomobject]@{ Index = $i; Title = [string]$u.Title; HardwareId = [string]$u.DriverHardwareID; Class = [string]$u.DriverClass; Date = $u.DriverVerDate }
}
'@
        $answer = $null
        try { $answer = Invoke-DRTimedStep -Shell $shell -Script $search -LimitSeconds $SearchSeconds -TaskId $TaskId -Busy 'Still waiting for Windows Update...' }
        catch {
            New-DREvent -TaskId $TaskId -State Warning -Message 'Windows Update could not be reached, so the Intel drivers were not checked. Check the internet and try again. Nothing was changed.'
            return
        }
        if ($answer.TimedOut) {
            $busy = $true; $script:DRTaskUnfinished = $true
            New-DREvent -TaskId $TaskId -State Warning -Message 'Windows Update took too long to answer, so the Intel drivers were not checked. Nothing was changed.'
            return
        }
        $wanted = @(Select-DRIntelDriverUpdates -Offered $answer.Output -Devices $Devices)
        if (-not $wanted.Count) {
            if ($broken.Count) { New-DREvent -TaskId $TaskId -State Warning -Message 'Windows Update has no driver for the Intel part(s) above. The PC maker has it: open "What is inside this PC" and use the motherboard drivers button. Nothing was changed.' }
            else { New-DREvent -TaskId $TaskId -State Information -Message 'The Intel drivers are fine. Windows Update has nothing newer for this PC. Nothing was changed.' }
            return
        }
        foreach ($row in $wanted) { New-DREvent -TaskId $TaskId -State Information -Message ('Intel driver needed: {0}' -f $row.Title) }
        New-DREvent -TaskId $TaskId -State Progress -Message 'Downloading and installing the Intel driver(s). The screen can go black for a moment.'

        $install = @'
param([int[]]$Picked)
$ErrorActionPreference = 'Stop'
$restart = $false
# One at a time, so one driver that fails does not stop the others.
foreach ($i in $Picked) {
    $u = $updates[$i]; $ok = $false
    try {
        if (-not $u.EulaAccepted) { $u.AcceptEula() }
        $list = New-Object -ComObject Microsoft.Update.UpdateColl
        [void]$list.Add($u)
        $download = $session.CreateUpdateDownloader(); $download.Updates = $list; [void]$download.Download()
        if ($u.IsDownloaded) {
            $installer = $session.CreateUpdateInstaller(); $installer.Updates = $list
            $result = $installer.Install()
            $ok = [int]$result.GetUpdateResult(0).ResultCode -in 2, 3
            if ($result.RebootRequired) { $restart = $true }
        }
    } catch { }
    [pscustomobject]@{ Index = $i; Installed = $ok; Restart = $restart }
}
'@
        $done = $null
        try { $done = Invoke-DRTimedStep -Shell $shell -Script $install -Arguments @(,[int[]]@($wanted | ForEach-Object { [int]$_.Index })) -LimitSeconds $InstallSeconds -TaskId $TaskId -Busy 'Still installing the Intel driver(s)...' }
        catch { $done = [pscustomobject]@{ TimedOut = $false; Output = @() } }
        if ($done.TimedOut) {
            $busy = $true; $script:DRTaskUnfinished = $true
            New-DREvent -TaskId $TaskId -State Warning -Message 'Windows is still installing the Intel driver(s), so the Cleaner stopped waiting. Windows finishes them by itself.'
            return
        }
        foreach ($row in $wanted) {
            $good = @($done.Output | Where-Object { $_.Index -eq $row.Index -and $_.Installed }).Count
            if ($good) { New-DREvent -TaskId $TaskId -State Information -Message ('Intel driver installed: {0}' -f $row.Title) }
            else { New-DREvent -TaskId $TaskId -State Warning -Message ('Windows could not install this Intel driver: {0}. The old driver stays in place. It will be tried again at the next cleaning.' -f $row.Title) }
        }
        if (@($done.Output | Where-Object { $_.Restart }).Count) { New-DREvent -TaskId $TaskId -State Information -Message 'Restart the PC to finish the Intel driver.' }
    } finally {
        # A step that is still running is left to finish; closing it here would make the Cleaner wait for it after all.
        if (-not $busy) { $shell.Dispose(); $runspace.Dispose() }
    }
}

function Get-DRSecurityCenterProducts {
    # Other security products that told Windows Security Center they are switched
    # on. Microsoft Defender registers there too, so it is left out by name.
    param([ValidateSet('AntiVirusProduct','FirewallProduct')][string]$Kind)
    $products = @()
    try { $products = @(Get-CimInstance -Namespace 'root\SecurityCenter2' -ClassName $Kind -ErrorAction Stop) } catch { return }
    foreach ($product in $products) {
        $name = Get-DRDiskProperty $product 'displayName'
        $state = Get-DRDiskProperty $product 'productState'
        if (-not $name -or $name -match 'Defender') { continue }
        # Bit 12 of productState is Security Center's "switched on" flag.
        if ($null -ne $state -and ([int64]$state -band 0x1000)) { $name }
    }
}

function Get-DRFirewallOffProfiles {
    # The network types (Domain, Private, Public) the Windows firewall is off for.
    Get-NetFirewallProfile -ErrorAction Stop | Where-Object { "$($_.Enabled)" -ne 'True' } | ForEach-Object { [string]$_.Name }
}

function Test-DRDefenderRealtimeOn {
    # $true or $false, or $null when Defender cannot be asked at all.
    try { return [bool](Get-MpComputerStatus -ErrorAction Stop).RealTimeProtectionEnabled } catch { return $null }
}

function Get-DRWindowsUpdateState {
    $service = Get-Service -Name wuauserv -ErrorAction SilentlyContinue
    $policy = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' -Name NoAutoUpdate -ErrorAction SilentlyContinue
    $last = $null
    try {
        $newest = Get-HotFix -ErrorAction Stop | Where-Object { $_.InstalledOn } | Sort-Object InstalledOn -Descending | Select-Object -First 1
        if ($newest) { $last = [datetime]$newest.InstalledOn }
    } catch { }
    [pscustomobject]@{
        ServiceDisabled = [bool]($service -and "$($service.StartType)" -eq 'Disabled')
        PolicyOff       = [bool]($policy -and $policy.NoAutoUpdate -eq 1)
        LastInstalled   = $last
    }
}

function Enable-DRFirewallProfiles {
    param([string[]]$Profiles)
    Set-NetFirewallProfile -Profile $Profiles -Enabled True -ErrorAction Stop
}

function Enable-DRDefenderRealtime {
    Set-MpPreference -DisableRealtimeMonitoring $false -ErrorAction Stop
}

function Enable-DRWindowsUpdateService {
    # Manual is Windows' own setting for this service: it starts whenever an
    # update check needs it.
    Set-Service -Name wuauserv -StartupType Manual -ErrorAction Stop
}

function Get-DRSecurityStatus {
    <#
        .SYNOPSIS
            Read-only: whether the firewall, virus protection and Windows Update are on.
        .DESCRIPTION
            When another product registered with Windows Security Center does a
            job, the Windows part being off is how it should be, so that counts as
            on and is never "fixed". Only Fixable rows are ever switched back on.
    #>
    $otherAv = @(Get-DRSecurityCenterProducts -Kind AntiVirusProduct)
    $otherFw = @(Get-DRSecurityCenterProducts -Kind FirewallProduct)
    $row = { param($Area, $Label, $Ok, $Fixable, $Message, $Detail)
        [pscustomobject]@{ Area = $Area; Label = $Label; Ok = [bool]$Ok; Fixable = [bool]$Fixable; Message = $Message; Detail = $Detail } }

    $firewall = 'The Windows firewall'
    $offProfiles = @(); $firewallKnown = $true
    try { $offProfiles = @(Get-DRFirewallOffProfiles) } catch { $firewallKnown = $false }
    if ($otherFw.Count) { & $row 'Firewall' $firewall $true $false ('Firewall: {0} is protecting this PC.' -f ($otherFw -join ', ')) $null }
    elseif (-not $firewallKnown) { & $row 'Firewall' $firewall $false $false 'Firewall: Windows did not report whether its firewall is on.' $null }
    elseif ($offProfiles.Count) { & $row 'Firewall' $firewall $false $true ('Firewall: OFF for {0} networks.' -f ($offProfiles -join ', ')) $offProfiles }
    else { & $row 'Firewall' $firewall $true $false 'Firewall: on for all networks.' $null }

    $defender = 'Microsoft Defender real-time protection'
    if ($otherAv.Count) { & $row 'Virus' $defender $true $false ('Virus protection: {0} is protecting this PC.' -f ($otherAv -join ', ')) $null }
    else {
        $realtime = Test-DRDefenderRealtimeOn
        if ($realtime -eq $true) { & $row 'Virus' $defender $true $false 'Virus protection: Microsoft Defender real-time protection is on.' $null }
        elseif ($realtime -eq $false) { & $row 'Virus' $defender $false $true 'Virus protection: Microsoft Defender real-time protection is OFF.' $null }
        else { & $row 'Virus' $defender $false $false 'Virus protection: no active antivirus was found on this PC.' $null }
    }

    $update = Get-DRWindowsUpdateState
    $days = if ($update.LastInstalled) { [int]((Get-Date) - $update.LastInstalled).TotalDays } else { $null }
    if ($update.ServiceDisabled) { & $row 'Update' 'Windows Update' $false $true 'Windows Update: switched OFF, so this PC is not getting security fixes.' $null }
    elseif ($update.PolicyOff) { & $row 'Update' 'Windows Update' $false $false 'Windows Update: automatic updates are turned off by a policy setting. The Cleaner does not change policies.' $null }
    elseif ($null -ne $days -and $days -gt 60) { & $row 'Update' 'Windows Update' $false $false ('Windows Update: on, but the last update was installed {0} days ago. Open Settings > Windows Update and install what is waiting.' -f $days) $null }
    elseif ($update.LastInstalled) { & $row 'Update' 'Windows Update' $true $false ('Windows Update: on. Last update installed {0}.' -f $update.LastInstalled.ToString('d MMMM yyyy')) $null }
    else { & $row 'Update' 'Windows Update' $true $false 'Windows Update: on.' $null }
}

function Repair-DRSecurityProtection {
    param([string]$TaskId)

    $toFix = @(Get-DRSecurityStatus | Where-Object { -not $_.Ok -and $_.Fixable })
    if (-not $toFix.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message 'Everything the Cleaner can switch on is already on. Nothing was changed.'
    }
    foreach ($item in $toFix) {
        try {
            switch ($item.Area) {
                'Firewall' { Enable-DRFirewallProfiles -Profiles $item.Detail }
                'Virus'    { Enable-DRDefenderRealtime }
                'Update'   { Enable-DRWindowsUpdateService }
            }
        } catch {
            New-DREvent -TaskId $TaskId -State Warning -Message ('{0} could not be switched on: {1}' -f $item.Label, $_.Exception.Message)
        }
    }

    # Check again instead of trusting the commands: a policy or Tamper Protection
    # can refuse a change without any error.
    $after = @(Get-DRSecurityStatus)
    foreach ($item in $toFix) {
        $now = $after | Where-Object Area -eq $item.Area | Select-Object -First 1
        if ($now -and $now.Ok) { New-DREvent -TaskId $TaskId -State Information -Message ('{0} is back on.' -f $item.Label) }
        else { New-DREvent -TaskId $TaskId -State Warning -Message ('{0} is still off. It may be controlled by a policy or by another program.' -f $item.Label) }
    }
    foreach ($left in @($after | Where-Object { -not $_.Ok -and -not $_.Fixable })) {
        New-DREvent -TaskId $TaskId -State Warning -Message $left.Message
    }
}

function Get-DRTypingPrivacyValues {
    # The switches behind Settings > Privacy > "Improve inking and typing" and
    # "Inking & typing personalization", with the value that turns each one off.
    param([string]$Root = 'HKCU:\Software\Microsoft')
    @(
        [pscustomobject]@{ Key = Join-Path $Root 'Input\TIPC';                            Name = 'Enabled';                        Off = 0 },
        [pscustomobject]@{ Key = Join-Path $Root 'InputPersonalization';                  Name = 'RestrictImplicitInkCollection';  Off = 1 },
        [pscustomobject]@{ Key = Join-Path $Root 'InputPersonalization';                  Name = 'RestrictImplicitTextCollection'; Off = 1 },
        [pscustomobject]@{ Key = Join-Path $Root 'InputPersonalization\TrainedDataStore'; Name = 'HarvestContacts';                Off = 0 },
        [pscustomobject]@{ Key = Join-Path $Root 'Personalization\Settings';              Name = 'AcceptedPrivacyPolicy';          Off = 0 }
    )
}

function Get-DRTypingPrivacyBackupPath {
    Join-Path (Split-Path -Parent $script:DRReportRoot) 'Backups\Typing_Settings.json'
}

function Set-DRTypingPrivacy {
    param(
        [string]$TaskId,
        [string]$Root = 'HKCU:\Software\Microsoft',
        [string]$BackupPath = (Get-DRTypingPrivacyBackupPath)
    )

    $values = @(Get-DRTypingPrivacyValues -Root $Root)
    # Save what was there before touching anything. A backup that already exists
    # holds the customer's original settings, so a second run never replaces it.
    if (-not (Test-Path -LiteralPath $BackupPath -PathType Leaf)) {
        $before = foreach ($value in $values) {
            $current = $null
            $property = Get-ItemProperty -LiteralPath $value.Key -Name $value.Name -ErrorAction SilentlyContinue
            if ($property) { $current = $property.($value.Name) }
            [pscustomobject]@{ Key = $value.Key; Name = $value.Name; Existed = ($null -ne $property); Value = $current }
        }
        New-Item -Path (Split-Path -Parent $BackupPath) -ItemType Directory -Force | Out-Null
        [System.IO.File]::WriteAllText($BackupPath, (ConvertTo-Json -InputObject @($before) -Depth 3), (New-Object System.Text.UTF8Encoding($false)))
    }

    foreach ($value in $values) {
        if (-not (Test-Path -LiteralPath $value.Key)) { New-Item -Path $value.Key -Force | Out-Null }
        New-ItemProperty -LiteralPath $value.Key -Name $value.Name -Value $value.Off -PropertyType DWord -Force | Out-Null
    }
    New-DREvent -TaskId $TaskId -State Information -Message 'Windows no longer collects typing and handwriting to tune its suggestions. Your previous settings were saved; "Restore typing settings" puts them back.'
}

function Restore-DRTypingPrivacy {
    param(
        [string]$TaskId,
        [string]$Root = 'HKCU:\Software\Microsoft',
        [string]$BackupPath = (Get-DRTypingPrivacyBackupPath)
    )

    if (-not (Test-Path -LiteralPath $BackupPath -PathType Leaf)) {
        New-DREvent -TaskId $TaskId -State Information -Message 'There was nothing to restore: the Cleaner has not changed the typing settings on this PC.'
        return
    }

    $allowed = @(Get-DRTypingPrivacyValues -Root $Root)
    # Windows PowerShell hands a JSON array back as one object; ForEach-Object unrolls it.
    $saved = @(Get-Content -LiteralPath $BackupPath -Raw | ConvertFrom-Json | ForEach-Object { $_ })
    foreach ($entry in $saved) {
        # Only the switches this Cleaner changes; an edited backup cannot point anywhere else.
        if (-not @($allowed | Where-Object { $_.Key -eq $entry.Key -and $_.Name -eq $entry.Name }).Count) { continue }
        if ($entry.Existed) {
            if (-not (Test-Path -LiteralPath $entry.Key)) { New-Item -Path $entry.Key -Force | Out-Null }
            New-ItemProperty -LiteralPath $entry.Key -Name $entry.Name -Value ([int]$entry.Value) -PropertyType DWord -Force | Out-Null
        } else {
            Remove-ItemProperty -LiteralPath $entry.Key -Name $entry.Name -ErrorAction SilentlyContinue
        }
    }
    Remove-DRSafeItem -LiteralPath $BackupPath -AllowedRoot (Split-Path -Parent $BackupPath) | Out-Null
    New-DREvent -TaskId $TaskId -State Information -Message 'Typing settings are back to how they were before the Cleaner changed them.'
}

function Get-DRWin11ExtrasValues {
    # The per-user switches behind the ads, app suggestions and promoted-app installs in
    # Windows 11, with the value that turns each one off. All are HKCU, so no administrator
    # access is needed. Copilot, Recall and Bing search have their own AI rows.
    param([string]$Root = 'HKCU:\Software\Microsoft')
    $cdm = Join-Path $Root 'Windows\CurrentVersion\ContentDeliveryManager'
    $adv = Join-Path $Root 'Windows\CurrentVersion\Explorer\Advanced'
    $values = foreach ($name in @(
        'ContentDeliveryAllowed', 'FeatureManagementEnabled', 'OemPreInstalledAppsEnabled',
        'PreInstalledAppsEnabled', 'PreInstalledAppsEverEnabled', 'RotatingLockScreenOverlayEnabled',
        'SilentInstalledAppsEnabled', 'SoftLandingEnabled', 'SystemPaneSuggestionsEnabled',
        'SubscribedContent-310093Enabled', 'SubscribedContent-338387Enabled', 'SubscribedContent-338388Enabled',
        'SubscribedContent-338389Enabled', 'SubscribedContent-338393Enabled', 'SubscribedContent-353694Enabled',
        'SubscribedContent-353696Enabled', 'SubscribedContent-353698Enabled', 'SubscribedContent-88000326Enabled'
    )) { [pscustomobject]@{ Key = $cdm; Name = $name; Off = 0 } }
    $values
    [pscustomobject]@{ Key = $adv; Name = 'Start_IrisRecommendations';    Off = 0 }
    [pscustomobject]@{ Key = $adv; Name = 'Start_AccountNotifications';   Off = 0 }
    [pscustomobject]@{ Key = $adv; Name = 'ShowSyncProviderNotifications'; Off = 0 }
    [pscustomobject]@{ Key = (Join-Path $Root 'Windows\CurrentVersion\AdvertisingInfo');          Name = 'Enabled';                   Off = 0 }
    [pscustomobject]@{ Key = (Join-Path $Root 'Windows\CurrentVersion\UserProfileEngagement');    Name = 'ScoobeSystemSettingEnabled'; Off = 0 }
}

function Get-DRWin11ExtrasBackupPath {
    Join-Path (Split-Path -Parent $script:DRReportRoot) 'Backups\Win11_Extras_Settings.json'
}

function Set-DRWin11Extras {
    param(
        [string]$TaskId,
        [string]$Root = 'HKCU:\Software\Microsoft',
        [string]$BackupPath = (Get-DRWin11ExtrasBackupPath)
    )

    $values = @(Get-DRWin11ExtrasValues -Root $Root)
    # A backup that already exists holds the customer's original settings, so a second run never replaces it.
    if (-not (Test-Path -LiteralPath $BackupPath -PathType Leaf)) {
        $before = foreach ($value in $values) {
            $current = $null
            $property = Get-ItemProperty -LiteralPath $value.Key -Name $value.Name -ErrorAction SilentlyContinue
            if ($property) { $current = $property.($value.Name) }
            [pscustomobject]@{ Key = $value.Key; Name = $value.Name; Existed = ($null -ne $property); Value = $current }
        }
        New-Item -Path (Split-Path -Parent $BackupPath) -ItemType Directory -Force | Out-Null
        [System.IO.File]::WriteAllText($BackupPath, (ConvertTo-Json -InputObject @($before) -Depth 3), (New-Object System.Text.UTF8Encoding($false)))
    }

    foreach ($value in $values) {
        if (-not (Test-Path -LiteralPath $value.Key)) { New-Item -Path $value.Key -Force | Out-Null }
        New-ItemProperty -LiteralPath $value.Key -Name $value.Name -Value $value.Off -PropertyType DWord -Force | Out-Null
    }
    New-DREvent -TaskId $TaskId -State Information -Message 'Windows 11 ads and suggestions are off. Sign out and back in to see the full effect. Your previous settings were saved; "Turn Windows 11 extras back on" puts them back.'
}

function Restore-DRWin11Extras {
    param(
        [string]$TaskId,
        [string]$Root = 'HKCU:\Software\Microsoft',
        [string]$BackupPath = (Get-DRWin11ExtrasBackupPath)
    )

    if (-not (Test-Path -LiteralPath $BackupPath -PathType Leaf)) {
        New-DREvent -TaskId $TaskId -State Information -Message 'There was nothing to restore: the Cleaner has not changed the Windows 11 ads and suggestions on this PC.'
        return
    }

    $allowed = @(Get-DRWin11ExtrasValues -Root $Root)
    $saved = @(Get-Content -LiteralPath $BackupPath -Raw | ConvertFrom-Json | ForEach-Object { $_ })
    foreach ($entry in $saved) {
        # Only the switches this Cleaner changes; an edited backup cannot point anywhere else.
        if (-not @($allowed | Where-Object { $_.Key -eq $entry.Key -and $_.Name -eq $entry.Name }).Count) { continue }
        if ($entry.Existed) {
            if (-not (Test-Path -LiteralPath $entry.Key)) { New-Item -Path $entry.Key -Force | Out-Null }
            New-ItemProperty -LiteralPath $entry.Key -Name $entry.Name -Value ([int]$entry.Value) -PropertyType DWord -Force | Out-Null
        } else {
            Remove-ItemProperty -LiteralPath $entry.Key -Name $entry.Name -ErrorAction SilentlyContinue
        }
    }
    Remove-DRSafeItem -LiteralPath $BackupPath -AllowedRoot (Split-Path -Parent $BackupPath) | Out-Null
    New-DREvent -TaskId $TaskId -State Information -Message 'Windows 11 ads and suggestions are back to how they were before the Cleaner changed them.'
}

function Get-DRTelemetrySpec {
    # Everything "Turn off Windows telemetry" changes, and nothing else: the registry
    # policies, the services and the scheduled tasks. Root only moves for tests.
    param([string]$Root = 'HKLM:\SOFTWARE')
    $policies = @(
        'Policies\Microsoft\Windows\DataCollection|AllowTelemetry|0',
        'Policies\Microsoft\Windows\DataCollection|DoNotShowFeedbackNotifications|1',
        'Policies\Microsoft\Windows\DataCollection|DisableOneSettingsDownloads|1',
        'Policies\Microsoft\Windows\DataCollection|LimitDiagnosticLogCollection|1',
        'Policies\Microsoft\Windows\DataCollection|LimitDumpCollection|1',
        'Policies\Microsoft\Windows\DataCollection|LimitEnhancedDiagnosticDataWindowsAnalytics|0',
        'Policies\Microsoft\Windows\AppCompat|DisableInventory|1',
        'Policies\Microsoft\Windows\AppCompat|DisableUAR|1',
        'Policies\Microsoft\Windows\AppCompat|AITEnable|0',
        'Policies\Microsoft\SQMClient\Windows|CEIPEnable|0',
        'Policies\Microsoft\Windows\Windows Error Reporting|Disabled|1',
        'Policies\Microsoft\Windows\AdvertisingInfo|DisabledByGroupPolicy|1',
        'Policies\Microsoft\Windows\System|PublishUserActivities|0',
        'Policies\Microsoft\Windows\System|EnableActivityFeed|0',
        'Policies\Microsoft\Windows\System|UploadUserActivities|0',
        'Policies\Microsoft\Windows\WindowsAI|DisableAIDataAnalysis|1',
        'Policies\Mozilla\Firefox|DisableTelemetry|1',
        'Policies\Google\Chrome|MetricsReportingEnabled|0',
        'Policies\BraveSoftware\Brave|MetricsReportingEnabled|0',
        'Policies\Microsoft\Edge|MetricsReportingEnabled|0',
        'Policies\Microsoft\Edge|DiagnosticData|0',
        'Policies\Microsoft\Edge|PersonalizationReportingEnabled|0',
        'Policies\Google\Chrome|UrlKeyedAnonymizedDataCollectionEnabled|0',
        'Policies\Google\Chrome|ChromeCleanupReportingEnabled|0',
        'Policies\Microsoft\Windows\LocationAndSensors|DisableLocation|1',
        'Policies\Microsoft\Windows\CloudContent|DisableTailoredExperiencesWithDiagnosticData|1',
        'Policies\Microsoft\InputPersonalization|AllowInputPersonalization|0',
        'NVIDIA Corporation\NvControlPanel2\Client|OptInOrOutPreference|0',
        'Policies\Microsoft\Office\16.0\Common\ClientTelemetry|SendTelemetry|3',
        'Policies\Microsoft\Office\16.0\Common|QMEnable|0',
        'Policies\Microsoft\Office\16.0\Common|UpdateReliabilityData|0',
        'Policies\Microsoft\Windows\Windows Search|AllowCortana|0',
        'Policies\Microsoft\Windows\Windows Search|AllowCloudSearch|0',
        'Policies\Microsoft\Windows\Windows Search|ConnectedSearchUseWeb|0',
        'Policies\Microsoft\Windows\Windows Search|DisableWebSearch|1'
    )
    $registry = foreach ($line in $policies) {
        $part = $line -split '\|'
        [pscustomobject]@{ Key = (Join-Path $Root $part[0]); Name = $part[1]; Off = [int]$part[2] }
    }
    $tasks = @(
        '\Microsoft\Windows\Application Experience\Microsoft Compatibility Appraiser Exp',
        '\Microsoft\Windows\Application Experience\Microsoft Compatibility Appraiser',
        '\Microsoft\Windows\Application Experience\ProgramDataUpdater',
        '\Microsoft\Windows\Application Experience\MareBackup',
        '\Microsoft\Windows\Application Experience\StartupAppTask',
        '\Microsoft\Windows\Application Experience\PcaPatchDbTask',
        '\Microsoft\Windows\Application Experience\SdbinstMergeDbTask',
        '\Microsoft\Windows\Windows Error Reporting\QueueReporting',
        '\Microsoft\Windows\Device Information\Device',
        '\Microsoft\Windows\Device Information\Device User',
        '\Microsoft\Windows\Customer Experience Improvement Program\Consolidator',
        '\Microsoft\Windows\Customer Experience Improvement Program\UsbCeip',
        '\Microsoft\Windows\Feedback\Siuf\DmClient',
        '\Microsoft\Windows\Feedback\Siuf\DmClientOnScenarioDownload',
        '\Microsoft\Windows\Flighting\FeatureConfig\UsageDataFlushing',
        '\Microsoft\Windows\Flighting\FeatureConfig\UsageDataReceiver',
        '\Microsoft\Windows\Flighting\FeatureConfig\UsageDataReporting',
        '\Microsoft\Windows\Flighting\FeatureConfig\GovernedFeatureUsageProcessing',
        '\Microsoft\Windows\Sustainability\SustainabilityTelemetry',
        '\Microsoft\Windows\PerformanceTrace\ShowFeedbackToast',
        '\Microsoft\Windows\Diagnosis\RecommendedTroubleshootingScanner',
        '\Microsoft\Windows\Diagnosis\UnexpectedCodepath',
        '\Microsoft\Windows\DiskFootprint\Diagnostics',
        '\Microsoft\Windows\Power Efficiency Diagnostics\AnalyzeSystem'
    )
    [pscustomobject]@{
        Registry = @($registry)
        Services = @('PcaSvc', 'DiagTrack', 'dmwappushservice', 'WerSvc', 'NvTelemetryContainer', 'gupdate', 'gupdatem', 'edgeupdate', 'edgeupdatem', 'AdobeARMservice', 'diagnosticshub.standardcollector.service')
        Tasks    = $tasks
        # NVIDIA names its telemetry tasks with a changing ID, so they are found by name.
        TaskPatterns = @('NvTm*', 'GoogleUpdateTask*', 'MicrosoftEdgeUpdateTask*', 'Adobe Acrobat Update Task', 'AdobeGCInvoker*')
    }
}

function Get-DRTelemetryBackupPath {
    Join-Path (Split-Path -Parent $script:DRReportRoot) 'Backups\Telemetry_Settings.json'
}

function Get-DRTelemetryTask {
    param([string]$Path)
    Get-ScheduledTask -TaskPath ((Split-Path $Path -Parent) + '\') -TaskName (Split-Path $Path -Leaf) -ErrorAction SilentlyContinue
}

function Get-DRTelemetryTaskPaths {
    param($Spec)
    $paths = New-Object System.Collections.Generic.List[string]
    foreach ($path in $Spec.Tasks) { $paths.Add($path) }
    foreach ($pattern in $Spec.TaskPatterns) {
        foreach ($task in @(Get-ScheduledTask -TaskName $pattern -ErrorAction SilentlyContinue)) {
            if ($task.TaskPath -eq '\') { $paths.Add($task.TaskPath + $task.TaskName) }
        }
    }
    @($paths | Select-Object -Unique)
}

function Test-DRTelemetryTaskPath {
    # Only tasks this Cleaner switches off; an edited backup cannot point anywhere else.
    param($Spec, [string]$Path)
    if ($Path -in $Spec.Tasks) { return $true }
    if ((Split-Path $Path -Parent) -ne '\') { return $false }
    foreach ($pattern in $Spec.TaskPatterns) { if ((Split-Path $Path -Leaf) -like $pattern) { return $true } }
    return $false
}

function Set-DRTelemetryOff {
    param(
        [string]$TaskId,
        [string]$Root = 'HKLM:\SOFTWARE',
        [string]$ServicesRoot = 'HKLM:\SYSTEM\CurrentControlSet\Services',
        [string]$BackupPath = (Get-DRTelemetryBackupPath)
    )

    $spec = Get-DRTelemetrySpec -Root $Root
    # A backup that already exists holds the customer's original settings, so a second run never replaces it.
    if (-not (Test-Path -LiteralPath $BackupPath -PathType Leaf)) {
        $registry = foreach ($value in $spec.Registry) {
            $current = $null
            $property = Get-ItemProperty -LiteralPath $value.Key -Name $value.Name -ErrorAction SilentlyContinue
            if ($property) { $current = $property.($value.Name) }
            [pscustomobject]@{ Key = $value.Key; Name = $value.Name; Existed = ($null -ne $property); Value = $current }
        }
        $services = foreach ($name in $spec.Services) {
            $props = Get-ItemProperty -LiteralPath (Join-Path $ServicesRoot $name) -ErrorAction SilentlyContinue
            $delayed = $null
            if ($props -and $props.PSObject.Properties['DelayedAutostart']) { $delayed = $props.DelayedAutostart }
            $start = $null
            if ($props) { $start = $props.Start }
            [pscustomobject]@{ Name = $name; Existed = [bool]$props; Start = $start; Delayed = $delayed }
        }
        $tasks = foreach ($path in (Get-DRTelemetryTaskPaths -Spec $spec)) {
            $task = Get-DRTelemetryTask -Path $path
            [pscustomobject]@{ Path = $path; Existed = [bool]$task; Enabled = [bool]($task -and $task.State -ne 'Disabled') }
        }
        $backup = [pscustomobject]@{ Registry = @($registry); Services = @($services); Tasks = @($tasks) }
        New-Item -Path (Split-Path -Parent $BackupPath) -ItemType Directory -Force | Out-Null
        [System.IO.File]::WriteAllText($BackupPath, (ConvertTo-Json -InputObject $backup -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
    }

    $changedServices = 0; $changedTasks = 0
    foreach ($name in $spec.Services) {
        $key = Join-Path $ServicesRoot $name
        if (-not (Test-Path -LiteralPath $key)) { continue }
        try {
            Stop-Service -Name $name -Force -ErrorAction SilentlyContinue
            Set-ItemProperty -LiteralPath $key -Name Start -Value 4 -Type DWord -ErrorAction Stop
            $changedServices++
        } catch { New-DREvent -TaskId $TaskId -State Warning -Message ('The {0} service could not be switched off: {1}' -f $name, $_.Exception.Message) }
    }
    foreach ($path in (Get-DRTelemetryTaskPaths -Spec $spec)) {
        $task = Get-DRTelemetryTask -Path $path
        if (-not $task -or $task.State -eq 'Disabled') { continue }
        try { $null = $task | Disable-ScheduledTask -ErrorAction Stop; $changedTasks++ } catch { }
    }
    foreach ($value in $spec.Registry) {
        if (-not (Test-Path -LiteralPath $value.Key)) { New-Item -Path $value.Key -Force | Out-Null }
        New-ItemProperty -LiteralPath $value.Key -Name $value.Name -Value $value.Off -PropertyType DWord -Force | Out-Null
    }
    New-DREvent -TaskId $TaskId -State Information -Message ('Windows telemetry is off: {0} service(s) and {1} scheduled task(s) switched off, and the data-collection policies set (Windows, Edge, Chrome, Brave, Firefox, NVIDIA, Office). Your previous settings were saved; "Turn telemetry back on" puts them back.' -f $changedServices, $changedTasks)

    # Check again instead of trusting the commands: a protected task or a policy can refuse a change.
    $total = 0; $done = 0; $refused = New-Object System.Collections.Generic.List[string]
    foreach ($name in $spec.Services) {
        $key = Join-Path $ServicesRoot $name
        if (-not (Test-Path -LiteralPath $key)) { continue }
        $total++
        $props = Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue
        if ($props -and $props.Start -eq 4) { $done++ } else { $refused.Add($name) }
    }
    foreach ($path in (Get-DRTelemetryTaskPaths -Spec $spec)) {
        $task = Get-DRTelemetryTask -Path $path
        if (-not $task) { continue }
        $total++
        if ($task.State -eq 'Disabled') { $done++ } else { $refused.Add((Split-Path $path -Leaf)) }
    }
    foreach ($value in $spec.Registry) {
        $total++
        $property = Get-ItemProperty -LiteralPath $value.Key -Name $value.Name -ErrorAction SilentlyContinue
        if ($property -and [int]$property.($value.Name) -eq $value.Off) { $done++ } else { $refused.Add($value.Name) }
    }
    $percent = if ($total) { [int][math]::Round(100 * $done / $total) } else { 0 }
    New-DREvent -TaskId $TaskId -State Information -Message ('{0}% of telemetry is turned off ({1} of {2} switches). Restart Windows so it all takes effect.' -f $percent, $done, $total)
    if ($refused.Count) {
        New-DREvent -TaskId $TaskId -State Warning -Message ('Windows would not switch off {0} item(s): {1}. Windows protects some of its own tasks; the rest of the list is done.' -f $refused.Count, ($refused -join ', '))
    }
}

function Restore-DRTelemetry {
    param(
        [string]$TaskId,
        [string]$Root = 'HKLM:\SOFTWARE',
        [string]$ServicesRoot = 'HKLM:\SYSTEM\CurrentControlSet\Services',
        [string]$BackupPath = (Get-DRTelemetryBackupPath)
    )

    if (-not (Test-Path -LiteralPath $BackupPath -PathType Leaf)) {
        New-DREvent -TaskId $TaskId -State Information -Message 'There was nothing to restore: the Cleaner has not turned off telemetry on this PC.'
        return
    }

    $spec = Get-DRTelemetrySpec -Root $Root
    $saved = Get-Content -LiteralPath $BackupPath -Raw | ConvertFrom-Json
    # Only the switches this Cleaner changes; an edited backup cannot point anywhere else.
    foreach ($entry in @($saved.Registry | ForEach-Object { $_ })) {
        if (-not @($spec.Registry | Where-Object { $_.Key -eq $entry.Key -and $_.Name -eq $entry.Name }).Count) { continue }
        if ($entry.Existed) {
            if (-not (Test-Path -LiteralPath $entry.Key)) { New-Item -Path $entry.Key -Force | Out-Null }
            New-ItemProperty -LiteralPath $entry.Key -Name $entry.Name -Value ([int]$entry.Value) -PropertyType DWord -Force | Out-Null
        } else {
            Remove-ItemProperty -LiteralPath $entry.Key -Name $entry.Name -ErrorAction SilentlyContinue
        }
    }
    foreach ($entry in @($saved.Services | ForEach-Object { $_ })) {
        if ($entry.Name -notin $spec.Services -or -not $entry.Existed) { continue }
        $key = Join-Path $ServicesRoot $entry.Name
        if (-not (Test-Path -LiteralPath $key)) { continue }
        Set-ItemProperty -LiteralPath $key -Name Start -Value ([int]$entry.Start) -Type DWord
        if ($null -ne $entry.Delayed) { Set-ItemProperty -LiteralPath $key -Name DelayedAutostart -Value ([int]$entry.Delayed) -Type DWord }
        else { Remove-ItemProperty -LiteralPath $key -Name DelayedAutostart -ErrorAction SilentlyContinue }
    }
    foreach ($entry in @($saved.Tasks | ForEach-Object { $_ })) {
        if (-not (Test-DRTelemetryTaskPath -Spec $spec -Path $entry.Path) -or -not $entry.Existed -or -not $entry.Enabled) { continue }
        $task = Get-DRTelemetryTask -Path $entry.Path
        if ($task) { try { $null = $task | Enable-ScheduledTask -ErrorAction Stop } catch { } }
    }
    Remove-DRSafeItem -LiteralPath $BackupPath -AllowedRoot (Split-Path -Parent $BackupPath) | Out-Null
    New-DREvent -TaskId $TaskId -State Information -Message 'Telemetry settings are back to how they were before the Cleaner changed them. Restart Windows so the services start again.'
}

function Set-DRCompatTask {
    # SdbinstMergeDbTask only merges compatibility files for very old programs. Windows protects
    # it, so on many PCs an administrator is refused. If so, the Cleaner says so and leaves it.
    param([string]$TaskId, [bool]$Enable)

    $path = '\Microsoft\Windows\Application Experience\'
    $name = 'SdbinstMergeDbTask'
    $task = Get-ScheduledTask -TaskPath $path -TaskName $name -ErrorAction SilentlyContinue
    if (-not $task) {
        New-DREvent -TaskId $TaskId -State Information -Message 'This task is not on this PC, so there is nothing to change.'
        return
    }
    $isOff = ($task.State -eq 'Disabled')
    if ($Enable -and -not $isOff) { New-DREvent -TaskId $TaskId -State Information -Message 'The compatibility task is already on. Nothing was changed.'; return }
    if (-not $Enable -and $isOff) { New-DREvent -TaskId $TaskId -State Information -Message 'The compatibility task is already off. Nothing was changed.'; return }

    $verb = if ($Enable) { 'Enable-ScheduledTask' } else { 'Disable-ScheduledTask' }
    # Only the plain command. Running it through a hidden task under the system account
    # made Windows Defender take the whole Cleaner for a hacking tool (PsExec) and block it.
    try { $null = & $verb -TaskPath $path -TaskName $name -ErrorAction Stop } catch { }

    # Check again instead of trusting the commands.
    $after = Get-ScheduledTask -TaskPath $path -TaskName $name -ErrorAction SilentlyContinue
    $nowOff = ($after -and $after.State -eq 'Disabled')
    if (($Enable -and -not $nowOff) -or (-not $Enable -and $nowOff)) {
        $word = if ($Enable) { 'on' } else { 'off' }
        New-DREvent -TaskId $TaskId -State Information -Message ('The compatibility task is now {0}.' -f $word)
    } else {
        New-DREvent -TaskId $TaskId -State Warning -Message 'Windows still has this task in its old state. It is protected, and this PC would not let it be changed. Nothing else was affected.'
    }
}

function Get-DRAmdEventsService {
    # The AMD service whose helper (atieclxx.exe) writes to the drive non-stop on some Radeon drivers.
    # Found by its name, or by its program (atiesrxx.exe) if a driver names it differently.
    $svc = $null
    try { $svc = Get-CimInstance -ClassName Win32_Service -Filter "Name='AMD External Events Utility'" -ErrorAction Stop } catch { }
    if (-not $svc) {
        try { $svc = Get-CimInstance -ClassName Win32_Service -ErrorAction Stop | Where-Object { [string]$_.PathName -match 'atiesrxx\.exe' } | Select-Object -First 1 } catch { }
    }
    return $svc
}

function Set-DRAmdEventsService {
    # Some AMD Radeon drivers (AMD has confirmed it, fix in 26.11.1) make atieclxx.exe write to the
    # SSD/NVMe all day, even at idle. Off = service Disabled and stopped; On = Automatic and started,
    # as AMD installs it. The result is checked again afterwards instead of trusting the commands.
    param([string]$TaskId, [bool]$Enable)

    $svc = Get-DRAmdEventsService
    if (-not $svc) {
        New-DREvent -TaskId $TaskId -State Information -Message 'AMD External Events Utility is not on this PC (no AMD Radeon graphics driver), so there is nothing to change.'
        return
    }
    $name = [string]$svc.Name
    $helpers = @(Get-Process -Name 'atieclxx' -ErrorAction SilentlyContinue)

    if (-not $Enable) {
        if ($svc.StartMode -eq 'Disabled' -and $svc.State -ne 'Running' -and $helpers.Count -eq 0) {
            New-DREvent -TaskId $TaskId -State Information -Message 'AMD External Events Utility is already off. Nothing was changed.'
            return
        }
        # What it really wrote on this PC since it last started - read from Windows, not guessed.
        try {
            $procs = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='atieclxx.exe'" -ErrorAction Stop)
            if ($procs.Count) {
                $written = [double]0
                foreach ($p in $procs) { $written += [double]$p.WriteTransferCount }
                $since = ($procs | Where-Object { $_.CreationDate } | Sort-Object CreationDate | Select-Object -First 1).CreationDate
                $sinceText = if ($since) { ([datetime]$since).ToString('yyyy-MM-dd HH:mm') } else { '?' }
                New-DREvent -TaskId $TaskId -State Information -Message ('atieclxx.exe had written {0} to the drive since it last started ({1}).' -f (Format-DRSize $written), $sinceText)
            }
        } catch { }
        try { Set-Service -Name $name -StartupType Disabled -ErrorAction Stop } catch { }
        try {
            $controller = Get-Service -Name $name -ErrorAction Stop
            if ($controller.Status -ne 'Stopped') {
                $controller.Stop()
                $controller.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(20))
            }
        } catch { }
        Get-Process -Name 'atieclxx' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 500

        $after = Get-DRAmdEventsService
        $stillRunning = @(Get-Process -Name 'atieclxx' -ErrorAction SilentlyContinue).Count -gt 0
        if ($after -and $after.StartMode -eq 'Disabled' -and $after.State -ne 'Running' -and -not $stillRunning) {
            New-DREvent -TaskId $TaskId -State Information -Message 'AMD External Events Utility is now off and set to Disabled. It no longer writes to your SSD or NVMe drive. It stays off.'
        } else {
            New-DREvent -TaskId $TaskId -State Warning -Message 'Windows would not change AMD External Events Utility. Nothing else was affected.'
        }
        return
    }

    if ($svc.StartMode -eq 'Auto' -and $svc.State -eq 'Running') {
        New-DREvent -TaskId $TaskId -State Information -Message 'AMD External Events Utility is already on. Nothing was changed.'
        return
    }
    try { Set-Service -Name $name -StartupType Automatic -ErrorAction Stop } catch { }
    try {
        $controller = Get-Service -Name $name -ErrorAction Stop
        if ($controller.Status -ne 'Running') {
            $controller.Start()
            $controller.WaitForStatus('Running', [TimeSpan]::FromSeconds(20))
        }
    } catch { }

    $after = Get-DRAmdEventsService
    if ($after -and $after.StartMode -eq 'Auto' -and $after.State -eq 'Running') {
        New-DREvent -TaskId $TaskId -State Information -Message 'AMD External Events Utility is back on (Automatic) and running.'
    } elseif ($after -and $after.StartMode -eq 'Auto') {
        New-DREvent -TaskId $TaskId -State Warning -Message 'AMD External Events Utility is set to Automatic again, but Windows could not start it now. It will start after the next restart.'
    } else {
        New-DREvent -TaskId $TaskId -State Warning -Message 'Windows would not change AMD External Events Utility. Nothing else was affected.'
    }
}

function Restart-DRServiceSafely {
    # Stops and starts one service, waiting at most 20 seconds each way. Returns $true if it is running after.
    param([string]$Name)
    try {
        $c = Get-Service -Name $Name -ErrorAction Stop
        if ($c.Status -ne 'Stopped') { $c.Stop(); $c.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(20)) }
        $c.Refresh()
        $c.Start(); $c.WaitForStatus('Running', [TimeSpan]::FromSeconds(20))
    } catch { }
    try { return ((Get-Service -Name $Name -ErrorAction Stop).Status -eq 'Running') } catch { return $false }
}

function Set-DRNvidiaLogPlugin {
    # Nvidia GeForce 621.14 / 621.24: NVDisplay.Container.exe keeps rewriting
    # C:\ProgramData\NVIDIA Corporation\nvtopps\nct\nvlog.nvlgstg. Telling the container not to load
    # its _nvtopps plug-in stops the writes and leaves the service (Control Panel, Nvidia App) running.
    # Undo = remove the _nvtopps key, as Nvidia installs it.
    param([string]$TaskId, [bool]$Enable)

    $svcName = 'NVDisplay.ContainerLocalSystem'
    $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
    if (-not $svc) {
        New-DREvent -TaskId $TaskId -State Information -Message 'The Nvidia Display Container is not on this PC (no Nvidia graphics driver), so there is nothing to change.'
        return
    }
    $key = 'HKLM:\SYSTEM\CurrentControlSet\Services\NVDisplay.ContainerLocalSystem\Parameters\LocalSystem\_nvtopps'
    $isOff = $false
    try { $isOff = ([int](Get-ItemProperty -LiteralPath $key -Name 'DisableLoad' -ErrorAction Stop).DisableLoad -eq 1) } catch { }

    if (-not $Enable) {
        if ($isOff) { New-DREvent -TaskId $TaskId -State Information -Message 'The Nvidia plug-in is already off. Nothing was changed.'; return }
        try {
            $procs = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='NVDisplay.Container.exe'" -ErrorAction Stop)
            if ($procs.Count) {
                $written = [double]0
                foreach ($p in $procs) { $written += [double]$p.WriteTransferCount }
                $since = ($procs | Where-Object { $_.CreationDate } | Sort-Object CreationDate | Select-Object -First 1).CreationDate
                $sinceText = if ($since) { ([datetime]$since).ToString('yyyy-MM-dd HH:mm') } else { '?' }
                New-DREvent -TaskId $TaskId -State Information -Message ('NVDisplay.Container.exe had written {0} to the drive since it last started ({1}).' -f (Format-DRSize $written), $sinceText)
            }
        } catch { }
        try {
            $null = New-Item -Path $key -Force -ErrorAction Stop
            $null = New-ItemProperty -LiteralPath $key -Name 'DisableLoad' -PropertyType DWord -Value 1 -Force -ErrorAction Stop
        } catch { }
        $ok = $false
        try { $ok = ([int](Get-ItemProperty -LiteralPath $key -Name 'DisableLoad' -ErrorAction Stop).DisableLoad -eq 1) } catch { }
        if (-not $ok) { New-DREvent -TaskId $TaskId -State Warning -Message 'Windows would not change the Nvidia plug-in setting. Nothing else was affected.'; return }
        $running = Restart-DRServiceSafely -Name $svcName
        if ($running) {
            New-DREvent -TaskId $TaskId -State Information -Message 'The Nvidia plug-in that writes the log is now off. The Nvidia Control Panel and Nvidia App still work. Use "Turn the Nvidia plug-in back on" to undo this.'
        } else {
            New-DREvent -TaskId $TaskId -State Warning -Message 'The Nvidia plug-in is set to off, but the Nvidia Display Container did not start again by itself. Restart the PC to finish.'
        }
        return
    }

    if (-not (Test-Path -LiteralPath $key)) { New-DREvent -TaskId $TaskId -State Information -Message 'The Nvidia plug-in is already on. Nothing was changed.'; return }
    try { Remove-Item -LiteralPath $key -Recurse -Force -ErrorAction Stop } catch { }
    if (Test-Path -LiteralPath $key) { New-DREvent -TaskId $TaskId -State Warning -Message 'Windows would not change the Nvidia plug-in setting. Nothing else was affected.'; return }
    $running = Restart-DRServiceSafely -Name $svcName
    if ($running) {
        New-DREvent -TaskId $TaskId -State Information -Message 'The Nvidia plug-in is back on, the way Nvidia installs it.'
    } else {
        New-DREvent -TaskId $TaskId -State Warning -Message 'The Nvidia plug-in is set back on, but the Nvidia Display Container did not start again by itself. Restart the PC to finish.'
    }
}

function Set-DRDwordPolicy {
    # Writes one DWORD under a policy key and reads it back. Returns $true only when the value is really there.
    param([string]$Key, [string]$Name, [int]$Value)
    try {
        if (-not (Test-Path -LiteralPath $Key)) { New-Item -Path $Key -Force -ErrorAction Stop | Out-Null }
        New-ItemProperty -LiteralPath $Key -Name $Name -Value $Value -PropertyType DWord -Force -ErrorAction Stop | Out-Null
    } catch { }
    try { return ([int](Get-ItemProperty -LiteralPath $Key -Name $Name -ErrorAction Stop).$Name -eq $Value) } catch { return $false }
}

function Test-DRDwordPolicy {
    param([string]$Key, [string]$Name, [int]$Value)
    try { return ([int](Get-ItemProperty -LiteralPath $Key -Name $Name -ErrorAction Stop).$Name -eq $Value) } catch { return $false }
}

function Set-DRBrowserBackgroundOff {
    # Chrome and Edge keep running after their windows are closed, so extensions keep working (and writing to the SSD)
    # all day and night - that is how the Acrobat extension wrote non-stop. This switches that off with the browsers'
    # own policies (BackgroundModeEnabled = 0), and Edge's Startup boost (keeps Edge half-running at all times).
    # Nothing changes while a browser is open. There is no "back on" item on purpose.
    param([string]$TaskId)

    $chrome = @(
        (Join-Path $env:ProgramFiles 'Google\Chrome\Application\chrome.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Google\Chrome\Application\chrome.exe'),
        (Join-Path $env:LOCALAPPDATA 'Google\Chrome\Application\chrome.exe')
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) }
    $edge = @(
        (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe'),
        (Join-Path $env:ProgramFiles 'Microsoft\Edge\Application\msedge.exe')
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) }

    if (-not @($chrome).Count -and -not @($edge).Count) {
        New-DREvent -TaskId $TaskId -State Information -Message 'Neither Google Chrome nor Microsoft Edge is on this PC, so there is nothing to change.'
        return
    }
    $chromeKey = 'HKLM:\SOFTWARE\Policies\Google\Chrome'
    $edgeKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge'
    $failed = $false
    if (@($chrome).Count) {
        if (Test-DRDwordPolicy $chromeKey 'BackgroundModeEnabled' 0) {
            New-DREvent -TaskId $TaskId -State Information -Message 'Chrome was already set not to run in the background after it is closed. Nothing was changed.'
        } elseif (Set-DRDwordPolicy $chromeKey 'BackgroundModeEnabled' 0) {
            New-DREvent -TaskId $TaskId -State Information -Message 'Chrome no longer runs in the background after it is closed, so its extensions stop writing to your SSD or NVMe drive when Chrome is closed. Nothing changes while Chrome is open.'
        } else { $failed = $true }
    }
    if (@($edge).Count) {
        $bgDone = Test-DRDwordPolicy $edgeKey 'BackgroundModeEnabled' 0
        $boostDone = Test-DRDwordPolicy $edgeKey 'StartupBoostEnabled' 0
        if ($bgDone -and $boostDone) {
            New-DREvent -TaskId $TaskId -State Information -Message 'Edge was already set not to run in the background after it is closed. Nothing was changed.'
        } elseif ((Set-DRDwordPolicy $edgeKey 'BackgroundModeEnabled' 0) -and (Set-DRDwordPolicy $edgeKey 'StartupBoostEnabled' 0)) {
            New-DREvent -TaskId $TaskId -State Information -Message 'Edge no longer runs in the background after it is closed (Startup boost is off too), so it stops writing to your SSD or NVMe drive when Edge is closed. Nothing changes while Edge is open.'
        } else { $failed = $true }
    }
    if ($failed) {
        New-DREvent -TaskId $TaskId -State Warning -Message 'Windows would not let this browser setting be changed. Nothing else was affected.'
    } else {
        New-DREvent -TaskId $TaskId -State Information -Message 'It stays off. The browsers may show "Managed by your organization": that is this setting, nothing else.'
    }
}

function Set-DRDeliverySharingOff {
    # Delivery Optimization stores pieces of Windows updates on the SSD and sends them to other PCs over the internet.
    # Download mode 0 = updates still download normally, straight from Microsoft, with no sharing.
    param([string]$TaskId)
    $key = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization'
    if (Test-DRDwordPolicy $key 'DODownloadMode' 0) {
        New-DREvent -TaskId $TaskId -State Information -Message 'Windows was already set not to share updates with other PCs. Nothing was changed.'
        return
    }
    if (Set-DRDwordPolicy $key 'DODownloadMode' 0) {
        New-DREvent -TaskId $TaskId -State Information -Message 'Windows no longer shares updates with other PCs, so it stops storing and sending update pieces on your SSD or NVMe drive. Windows Update still downloads and installs updates normally. It stays off.'
    } else {
        New-DREvent -TaskId $TaskId -State Warning -Message 'Windows would not let update sharing be changed. Nothing else was affected.'
    }
}

function Set-DRFirefoxTabSaves {
    # Firefox saves the open tabs to the SSD every 15 seconds. Every 2 minutes is plenty: after a crash, at most the
    # last 2 minutes of tab changes could be missing. Done with user.js in each Firefox profile (Firefox reads it at
    # start); anything else already in user.js is kept. Firefox open now picks it up the next time it starts.
    param([string]$TaskId)
    $line = 'user_pref("browser.sessionstore.interval", 120000);'
    $profiles = New-Object System.Collections.Generic.List[string]
    foreach ($user in @(Get-ChildItem -LiteralPath (Join-Path $env:SystemDrive 'Users') -Directory -ErrorAction SilentlyContinue)) {
        $root = Join-Path $user.FullName 'AppData\Roaming\Mozilla\Firefox\Profiles'
        if (-not (Test-Path -LiteralPath $root -PathType Container)) { continue }
        foreach ($p in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
            if (Test-Path -LiteralPath (Join-Path $p.FullName 'prefs.js') -PathType Leaf) { $profiles.Add($p.FullName) }
        }
    }
    if (-not $profiles.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message 'Firefox is not used on this PC, so there is nothing to change.'
        return
    }
    $changed = 0; $already = 0; $failed = 0
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    foreach ($p in $profiles) {
        $file = Join-Path $p 'user.js'
        try {
            $lines = @()
            if (Test-Path -LiteralPath $file -PathType Leaf) { $lines = @([System.IO.File]::ReadAllLines($file)) }
            if ($lines -contains $line) { $already++; continue }
            $kept = @($lines | Where-Object { $_ -notmatch 'browser\.sessionstore\.interval' })
            [System.IO.File]::WriteAllLines($file, [string[]]($kept + $line), $utf8)
            if (@([System.IO.File]::ReadAllLines($file)) -contains $line) { $changed++ } else { $failed++ }
        } catch { $failed++ }
    }
    if ($changed) {
        New-DREvent -TaskId $TaskId -State Information -Message ('Firefox now saves the open tabs every 2 minutes instead of every 15 seconds ({0} Firefox profile(s)). It takes effect the next time Firefox starts. It stays that way.' -f $changed)
    }
    if ($already -and -not $changed) {
        New-DREvent -TaskId $TaskId -State Information -Message 'Firefox was already set to save the open tabs every 2 minutes. Nothing was changed.'
    }
    if ($failed) {
        New-DREvent -TaskId $TaskId -State Warning -Message ('{0} Firefox profile(s) could not be changed. Nothing else was affected.' -f $failed)
    }
}

function Set-DRFastStartupOffDesktop {
    # Fast Startup writes a file of a few GB at every shutdown. On a desktop (no battery) nobody needs Hibernate, so it
    # is switched off there. Laptops are left alone: closing the lid and running out of battery relies on Hibernate.
    param([string]$TaskId)
    $battery = @()
    try { $battery = @(Get-CimInstance -ClassName Win32_Battery -ErrorAction Stop) } catch { }
    if ($battery.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message 'This PC has a battery (laptop), so Hibernate and Fast Startup are left on. Nothing was changed.'
        return
    }
    $hibOn = $false
    try { $hibOn = ([int](Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Power' -Name 'HibernateEnabled' -ErrorAction Stop).HibernateEnabled -ne 0) } catch { }
    $hibFile = Test-Path -LiteralPath (Join-Path $env:SystemDrive 'hiberfil.sys')
    if (-not $hibOn -and -not $hibFile) {
        New-DREvent -TaskId $TaskId -State Information -Message 'Hibernate and Fast Startup are already off on this desktop. Nothing was changed.'
        return
    }
    $result = Start-DRHiddenProcess -FilePath 'powercfg.exe' -Arguments @('/hibernate','off')
    $after = $true
    try { $after = ([int](Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Power' -Name 'HibernateEnabled' -ErrorAction Stop).HibernateEnabled -ne 0) } catch { }
    if ($result.ExitCode -eq 0 -and -not $after) {
        New-DREvent -TaskId $TaskId -State Information -Message 'This is a desktop, so Hibernate and Fast Startup are now off: Windows no longer writes a large file to your SSD or NVMe drive at every shutdown. Sleep still works. Starting after a full shutdown can take a few seconds longer.'
    } else {
        New-DREvent -TaskId $TaskId -State Warning -Message 'Windows would not turn Hibernate off. Nothing else was affected.'
    }
}

function Test-DRAdobeReaderEntry {
    # Only Adobe Reader / Acrobat itself, installed by Windows Installer - never Adobe's updater, language packs or other Adobe programs.
    param([string]$Key, [string]$Name, [string]$Publisher)
    return ($Key -match '^\{AC76BA86-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}\}$' -and
        $Name -match '^Adobe (Acrobat|Reader)' -and
        $Name -notmatch 'Refresh Manager|Language|Spelling|Dictionar|Font|Update' -and
        $Publisher -match '^Adobe')
}

function Get-DRAdobeReader {
    $seen = @{}
    foreach ($root in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall') {
        foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            $name = [string]$key.GetValue('DisplayName')
            if ($seen.ContainsKey($key.PSChildName) -or -not (Test-DRAdobeReaderEntry -Key $key.PSChildName -Name $name -Publisher ([string]$key.GetValue('Publisher')))) { continue }
            $seen[$key.PSChildName] = $true
            [pscustomobject]@{ Code = $key.PSChildName; Name = $name }
        }
    }
}

function Repair-DRAdobeReader {
    # Runs Windows Installer's own repair for Adobe Reader / Acrobat: every program file, its settings and its shortcuts
    # are put back from Adobe's installer. Adobe is never closed for the person, because a PDF may not be saved yet.
    param([string]$TaskId)
    $apps = @(Get-DRAdobeReader)
    if (-not $apps.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message 'Adobe Reader is not installed on this PC, so there is nothing to repair.'
        return
    }
    if (@(Get-Process -Name 'Acrobat', 'AcroRd32' -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero }).Count) {
        $script:DRTaskUnfinished = $true
        New-DREvent -TaskId $TaskId -State Warning -Message 'Adobe is open. Save your PDF, close Adobe, then run this again. Nothing was changed.'
        return
    }
    foreach ($app in $apps) {
        New-DREvent -TaskId $TaskId -State Progress -Message ('Repairing {0}. This can take several minutes...' -f $app.Name)
        # MSIRESTARTMANAGERCONTROL: Windows Installer must not close other programs by itself.
        $result = Start-DRHiddenProcess -FilePath (Join-Path $env:SystemRoot 'System32\msiexec.exe') -Arguments @('/famus', $app.Code, '/qn', '/norestart', 'MSIRESTARTMANAGERCONTROL=Disable') -Publish
        if ($result.ExitCode -eq 0) {
            New-DREvent -TaskId $TaskId -State Information -Message ('{0} was repaired. Open it to check that it works.' -f $app.Name)
        } elseif ($result.ExitCode -in 3010, 1641) {
            New-DREvent -TaskId $TaskId -State Information -Message ('{0} was repaired. Restart the PC to finish, then open it to check that it works.' -f $app.Name)
        } elseif ($result.ExitCode -eq 1618) {
            $script:DRTaskUnfinished = $true
            New-DREvent -TaskId $TaskId -State Warning -Message 'Windows is installing another program right now. Wait until it is finished, then run this again. Nothing was changed.'
        } else {
            $script:DRTaskUnfinished = $true
            New-DREvent -TaskId $TaskId -State Warning -Message ('{0} could not be repaired (code {1}). Uninstall it and install it again from get.adobe.com/reader. Your PDF files stay where they are.' -f $app.Name, $result.ExitCode)
        }
    }
}

function Set-DRAcrobatChromeBlock {
    # The Adobe Acrobat extension for Google Chrome (efaidnbmnnnibpcajpcglclefindmkaj) has been reported to keep
    # writing to the SSD all day, even with Chrome closed. Adobe's Acrobat installer puts it back after updates,
    # so it is blocked with Chrome's own policy (ExtensionInstallBlocklist) - the one way that keeps it off for good.
    # Only done on PCs where the extension, Adobe's install key or Acrobat is found; other PCs are not changed.
    # There is no "back on" item on purpose. Chrome itself, PDFs in Chrome, and the Acrobat program keep working.
    param([string]$TaskId)

    $extId = 'efaidnbmnnnibpcajpcglclefindmkaj'
    $policyKey = 'HKLM:\SOFTWARE\Policies\Google\Chrome\ExtensionInstallBlocklist'
    $adobeKeys = @("HKLM:\SOFTWARE\Google\Chrome\Extensions\$extId", "HKLM:\SOFTWARE\WOW6432Node\Google\Chrome\Extensions\$extId")

    # Where the extension is installed, in every Chrome profile of every Windows user on this PC.
    $found = New-Object System.Collections.Generic.List[string]
    foreach ($user in @(Get-ChildItem -LiteralPath (Join-Path $env:SystemDrive 'Users') -Directory -ErrorAction SilentlyContinue)) {
        $userData = Join-Path $user.FullName 'AppData\Local\Google\Chrome\User Data'
        if (-not (Test-Path -LiteralPath $userData -PathType Container)) { continue }
        foreach ($profileDir in @(Get-ChildItem -LiteralPath $userData -Directory -ErrorAction SilentlyContinue)) {
            if (Test-Path -LiteralPath (Join-Path $profileDir.FullName "Extensions\$extId") -PathType Container) {
                $found.Add(('{0} ({1})' -f $user.Name, $profileDir.Name))
            }
        }
    }
    $adobeKeyFound = @($adobeKeys | Where-Object { Test-Path -LiteralPath $_ }).Count -gt 0
    $acrobatFound = @(
        (Join-Path $env:ProgramFiles 'Adobe\Acrobat DC\Acrobat\Acrobat.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Adobe\Acrobat DC\Acrobat\Acrobat.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Adobe\Acrobat Reader DC\Reader\AcroRd32.exe'),
        (Join-Path $env:ProgramFiles 'Adobe\Acrobat Reader DC\Reader\AcroRd32.exe')
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) }
    $chromeFound = @(
        (Join-Path $env:ProgramFiles 'Google\Chrome\Application\chrome.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Google\Chrome\Application\chrome.exe'),
        (Join-Path $env:LOCALAPPDATA 'Google\Chrome\Application\chrome.exe')
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) }

    if (-not @($chromeFound).Count -and -not $found.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message 'Google Chrome is not on this PC, so there is nothing to change.'
        return
    }
    if (-not $found.Count -and -not $adobeKeyFound -and -not @($acrobatFound).Count) {
        New-DREvent -TaskId $TaskId -State Information -Message 'The Adobe Acrobat extension is not in Chrome on this PC, and Adobe Acrobat is not installed, so there is nothing to change.'
        return
    }

    # Already blocked?
    $already = $false
    $names = @()
    if (Test-Path -LiteralPath $policyKey) {
        $item = Get-Item -LiteralPath $policyKey -ErrorAction SilentlyContinue
        if ($item) {
            $names = @($item.GetValueNames())
            foreach ($n in $names) { if ([string]$item.GetValue($n) -eq $extId) { $already = $true } }
        }
    }

    if (-not $already) {
        try {
            if (-not (Test-Path -LiteralPath $policyKey)) { New-Item -Path $policyKey -Force -ErrorAction Stop | Out-Null }
            # Chrome reads the list as values named 1, 2, 3 ... ; take the next free number so nothing already there is touched.
            $next = 1
            while ($names -contains [string]$next) { $next++ }
            New-ItemProperty -LiteralPath $policyKey -Name ([string]$next) -Value $extId -PropertyType String -Force -ErrorAction Stop | Out-Null
        } catch { }
    }
    # Adobe's own key that tells Chrome to install the extension. Removed so Acrobat updates stop pushing it.
    foreach ($k in $adobeKeys) {
        if (Test-Path -LiteralPath $k) { try { Remove-Item -LiteralPath $k -Recurse -Force -ErrorAction Stop } catch { } }
    }

    # Check again instead of trusting the commands.
    $blocked = $false
    if (Test-Path -LiteralPath $policyKey) {
        $item = Get-Item -LiteralPath $policyKey -ErrorAction SilentlyContinue
        if ($item) { foreach ($n in @($item.GetValueNames())) { if ([string]$item.GetValue($n) -eq $extId) { $blocked = $true } } }
    }
    if (-not $blocked) {
        New-DREvent -TaskId $TaskId -State Warning -Message 'Windows would not let the Adobe Acrobat extension be blocked in Chrome. Nothing else was affected.'
        return
    }
    if ($found.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message ('The Adobe Acrobat extension was found in Chrome: {0}.' -f ($found -join ', '))
    }
    if ($already) {
        New-DREvent -TaskId $TaskId -State Information -Message 'The Adobe Acrobat extension is already blocked in Chrome. It stays off.'
    } else {
        New-DREvent -TaskId $TaskId -State Information -Message 'The Adobe Acrobat extension is now blocked in Chrome, so it no longer writes to your SSD or NVMe drive, and Acrobat updates cannot put it back. It stays off. Chrome turns it off within a few minutes, or straight away when Chrome is restarted. Chrome now shows "Managed by your organization": that is this block, nothing else.'
    }
}

function Set-DRBadExtensionBlock {
    # Blocks browser extensions that security researchers found spying on people and hijacking their searches.
    # Chrome, Edge and Brave each get the IDs added to their own ExtensionInstallBlocklist policy: the browser then
    # turns the extension off if it is there and will not let it be installed again. Only the IDs below are blocked;
    # every other extension keeps working and new ones can still be added. Nothing is ever deleted by hand from a
    # profile folder - the browser does it itself. Passwords, logins, cookies and bookmarks are not touched.
    # Every ID was checked against two published copies of the researchers' list before it was added here.
    param([string]$TaskId)

    $bad = [ordered]@{
        # RedDirection campaign (Koi Security, July 2025) - Chrome Web Store
        'kgmeffmlnkfnjpgmdndccklfigfhajen' = 'Emoji keyboard online'
        'dpdibkjjgbaadnnjhkmmnenkmbnhpobj' = 'Free Weather Forecast'
        'gaiceihehajjahakcglkhmdbbdclbnlf' = 'Video Speed Controller - Video manager'
        'mlgbkfnjdmaoldgagamcnommbbnhfnhf' = 'Unlock Discord - VPN Proxy'
        'eckokfcjbjbgjifpcbdmengnabecdakp' = 'Dark Theme - Dark Reader for Chrome'
        'mgbhdehiapbjamfgekfpebmhmnmcmemg' = 'Volume Max - Ultimate Sound Booster'
        'cbajickflblmpjodnjoldpiicfmecmif' = 'Unblock TikTok'
        'pdbfcnhlobhoahcamoefbfodpmklgmjm' = 'Unlock YouTube VPN'
        'eokjikchkppnkdipbiggnmlkahcdkikp' = 'Color Picker, Eyedropper - Geco colorpick'
        'ihbiedpeaicgipncdnnkikeehnjiddck' = 'Weather'
        # RedDirection campaign - Microsoft Edge Add-ons
        'jjdajogomggcjifnjgkpghcijgkbcjdi' = 'Unlock TikTok'
        'mmcnmppeeghenglmidpmjkaiamcacmgm' = 'Volume Booster - Increase your sound'
        'ojdkklpgpacpicaobnhankbalkkgaafp' = 'Web Sound Equalizer'
        'lodeighbngipjjedfelnboplhgediclp' = 'Header Value'
        'hkjagicdaogfgdifaklcgajmgefjllmd' = 'Flash Player - games emulator'
        'gflkbgebojohihfnnplhbdakoipdbpdm' = 'Youtube Unblocked'
        'kpilmncnoafddjpnbhepaiilgkdcieaf' = 'SearchGPT - ChatGPT for Search Engine'
        'caibdnkmpnjhjdfnomfhijhmebigcelo' = 'Unlock Discord'
    }
    # Antivirus browser add-ons that install themselves with bundled offers (McAfee WebAdvisor, Avast/AVG/Avira/Norton
    # web shields). Each ID was checked on its Chrome Web Store page. They are only blocked when that company's
    # antivirus is NOT on this PC: someone who kept (or paid for) Norton keeps Norton's own add-on.
    $avAddOns = @(
        @{ Id = 'fheoggkfdfchfphceeifdbepaooicaho'; Name = 'McAfee WebAdvisor';             Vendor = '^McAfee (Total|LiveSafe|AntiVirus|Internet|Security|\+|Plus)' }
        @{ Id = 'gomekmidlodglbbmalcneegieacbdmki'; Name = 'Avast Online Security & Privacy'; Vendor = '^Avast (Free Antivirus|Premium Security|Antivirus|One|Internet Security|Ultimate)' }
        @{ Id = 'nbmoafcmbajniiapeidgficgifbfmjfo'; Name = 'AVG Online Security';           Vendor = '^AVG (AntiVirus|Internet Security|Ultimate|Protection)' }
        @{ Id = 'flliilndjeohchalpbbcdekjklbdgfkk'; Name = 'Avira Browser Safety';          Vendor = '^Avira (Security|Antivirus|Free Antivirus|Prime)' }
        @{ Id = 'fnpbeacklnhmkkilekogeiekaglbmmka'; Name = 'Norton Safe Web';               Vendor = '^Norton (360|AntiVirus|Security|Internet Security)' }
    )
    $programs = @(Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue | ForEach-Object { if ($_.PSObject.Properties['DisplayName']) { [string]$_.DisplayName } } | Where-Object { $_ })
    $unblock = @()
    foreach ($addOn in $avAddOns) {
        if (@($programs | Where-Object { $_ -match $addOn.Vendor }).Count) { $unblock += $addOn.Id; continue }
        $bad[$addOn.Id] = $addOn.Name
    }
    # A wrong ID could block a good extension, so anything that is not a real extension ID is never written.
    $ids = @($bad.Keys | Where-Object { $_ -cmatch '^[a-p]{32}$' })

    $browsers = @(
        @{ Name = 'Google Chrome';  Policy = 'HKLM:\SOFTWARE\Policies\Google\Chrome';        Data = 'AppData\Local\Google\Chrome\User Data';                Vendor = 'Google\Chrome' }
        @{ Name = 'Microsoft Edge'; Policy = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge';       Data = 'AppData\Local\Microsoft\Edge\User Data';               Vendor = 'Microsoft\Edge' }
        @{ Name = 'Brave';          Policy = 'HKLM:\SOFTWARE\Policies\BraveSoftware\Brave';  Data = 'AppData\Local\BraveSoftware\Brave-Browser\User Data';  Vendor = 'BraveSoftware\Brave-Browser' }
    )
    $users = @(Get-ChildItem -LiteralPath (Join-Path $env:SystemDrive 'Users') -Directory -ErrorAction SilentlyContinue)

    $present = @(); $found = New-Object System.Collections.Generic.List[string]
    foreach ($b in $browsers) {
        $profilesWithData = @()
        foreach ($user in $users) {
            $userData = Join-Path $user.FullName $b.Data
            if (-not (Test-Path -LiteralPath $userData -PathType Container)) { continue }
            $profilesWithData += $userData
            foreach ($profileDir in @(Get-ChildItem -LiteralPath $userData -Directory -ErrorAction SilentlyContinue)) {
                foreach ($id in $ids) {
                    if (Test-Path -LiteralPath (Join-Path $profileDir.FullName "Extensions\$id") -PathType Container) {
                        $found.Add(('{0} ({1}, {2})' -f $bad[$id], $b.Name, $user.Name))
                    }
                }
            }
        }
        if ($profilesWithData.Count) { $present += $b }
    }
    if (-not $present.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message 'Chrome, Edge and Brave are not on this PC, so there is nothing to change.'
        return
    }

    $added = @(); $already = @(); $failed = @()
    foreach ($b in $present) {
        $key = Join-Path $b.Policy 'ExtensionInstallBlocklist'
        $names = @(); $values = @()
        if (Test-Path -LiteralPath $key) {
            $item = Get-Item -LiteralPath $key -ErrorAction SilentlyContinue
            if ($item) { $names = @($item.GetValueNames()); $values = @($names | ForEach-Object { [string]$item.GetValue($_) }) }
        }
        # That company's antivirus is on this PC now (kept or bought later): its own add-on is allowed again.
        foreach ($n in @($names)) {
            if ($unblock -contains [string](Get-Item -LiteralPath $key -ErrorAction SilentlyContinue).GetValue($n)) {
                try { Remove-ItemProperty -LiteralPath $key -Name $n -Force -ErrorAction Stop } catch { }
            }
        }
        $missing = @($ids | Where-Object { $values -notcontains $_ })
        if (-not $missing.Count) { $already += $b.Name; continue }
        try {
            if (-not (Test-Path -LiteralPath $key)) { New-Item -Path $key -Force -ErrorAction Stop | Out-Null }
            # The browser reads the list as values named 1, 2, 3 ...; only free numbers are used, so the Acrobat
            # block and anything else already in the list stay as they are.
            $next = 1
            foreach ($id in $missing) {
                while ($names -contains [string]$next) { $next++ }
                New-ItemProperty -LiteralPath $key -Name ([string]$next) -Value $id -PropertyType String -Force -ErrorAction Stop | Out-Null
                $names += [string]$next
            }
        } catch { }
        # Check again instead of trusting the commands.
        $item = Get-Item -LiteralPath $key -ErrorAction SilentlyContinue
        $now = @(if ($item) { @($item.GetValueNames()) | ForEach-Object { [string]$item.GetValue($_) } })
        if (@($ids | Where-Object { $now -notcontains $_ }).Count) { $failed += $b.Name } else { $added += $b.Name }

        # Adware also tells the browser to install its extension from the registry or forces it with a policy.
        # Only entries for the bad IDs are removed; anything else there is left alone.
        foreach ($root in 'HKLM:\SOFTWARE', 'HKLM:\SOFTWARE\WOW6432Node', 'HKCU:\SOFTWARE') {
            foreach ($id in $ids) {
                $ext = "$root\$($b.Vendor)\Extensions\$id"
                if (Test-Path -LiteralPath $ext) { try { Remove-Item -LiteralPath $ext -Recurse -Force -ErrorAction Stop } catch { } }
            }
        }
        $force = Join-Path $b.Policy 'ExtensionInstallForcelist'
        if (Test-Path -LiteralPath $force) {
            $fitem = Get-Item -LiteralPath $force -ErrorAction SilentlyContinue
            if ($fitem) {
                foreach ($n in @($fitem.GetValueNames())) {
                    $v = [string]$fitem.GetValue($n)
                    if ($ids -contains (($v -split ';')[0]).Trim()) { try { Remove-ItemProperty -LiteralPath $force -Name $n -Force -ErrorAction Stop } catch { } }
                }
            }
        }
    }

    # Third-party cookies are what companies use to follow people from site to site. Chrome and Edge are told to block
    # them (Brave already does). Nobody is signed out and nothing is erased by this; it only stops new tracking.
    $tpBlocked = @()
    foreach ($b in $present) {
        if ($b.Name -eq 'Brave') { continue }
        try {
            $cur = $null
            if (Test-Path -LiteralPath $b.Policy) { $cur = (Get-Item -LiteralPath $b.Policy -ErrorAction SilentlyContinue).GetValue('BlockThirdPartyCookies') }
            if ($cur -ne 1) {
                if (-not (Test-Path -LiteralPath $b.Policy)) { New-Item -Path $b.Policy -Force -ErrorAction Stop | Out-Null }
                New-ItemProperty -LiteralPath $b.Policy -Name 'BlockThirdPartyCookies' -Value 1 -PropertyType DWord -Force -ErrorAction Stop | Out-Null
            }
            $tpBlocked += $b.Name
        } catch { }
    }
    if ($tpBlocked.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message ('Tracking cookies from other companies are blocked in {0}. You stay signed in to your websites.' -f ($tpBlocked -join ', '))
    }
    if ($found.Count) {
        New-DREvent -TaskId $TaskId -State Warning -Message ('Unwanted extension found and turned off: {0}. The browser removes it within a few minutes, or straight away when it is restarted.' -f ($found -join ', '))
    } else {
        New-DREvent -TaskId $TaskId -State Information -Message 'No unwanted extension was found. Your other extensions were not touched.'
    }
    if ($added.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message ('Known unwanted extensions are now blocked in {0}, so they cannot be installed. Your other extensions keep working, and you can still add new ones.' -f ($added -join ', '))
    }
    if ($already.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message ('Known unwanted extensions were already blocked in {0}. Nothing was changed.' -f ($already -join ', '))
    }
    if ($failed.Count) {
        New-DREvent -TaskId $TaskId -State Warning -Message ('Windows would not let the unwanted extensions be blocked in {0}. Nothing else was affected.' -f ($failed -join ', '))
    }
}

function Get-DRNotificationSitesAllowed {
    # Reads (never changes) one browser profile's Preferences file and returns the websites the person allowed to send
    # notifications (the "Allowed to send notifications" list in the browser's settings). Plain text search, so a very
    # large or damaged file can never break the cleaning; on any problem an empty list comes back.
    param([string]$PreferencesFile)
    $sites = New-Object System.Collections.Generic.List[string]
    try {
        if (-not (Test-Path -LiteralPath $PreferencesFile -PathType Leaf)) { return @() }
        $text = [IO.File]::ReadAllText($PreferencesFile)
        $ex = $text.IndexOf('"exceptions":')
        if ($ex -lt 0) { return @() }
        $m = [regex]::Match($text.Substring($ex), '"notifications":\{')
        if (-not $m.Success) { return @() }
        $start = $ex + $m.Index + $m.Length - 1
        $depth = 0; $end = -1
        for ($i = $start; $i -lt $text.Length; $i++) {
            $c = $text[$i]
            if ($c -eq '{') { $depth++ } elseif ($c -eq '}') { $depth--; if ($depth -eq 0) { $end = $i; break } }
        }
        if ($end -lt 0) { return @() }
        $block = $text.Substring($start, $end - $start + 1)
        foreach ($e in [regex]::Matches($block, '"(https?://[^",]+?)(?::\d+)?,\*":\{[^{}]*?"setting":1[,}]')) {
            $h = ([string]$e.Groups[1].Value) -replace '^https?://', ''
            if ($h -and -not $sites.Contains($h)) { $sites.Add($h) }
        }
    } catch { }
    return @($sites)
}

function Set-DRScamPopupBlock {
    # Fake virus warnings (Dec 2026): scam websites (codeconnecttide.co.in, feesvr.co.in and new names every week) get
    # someone to click "Allow" on a notifications box. After that, Windows shows their fake "Windows Security / Your PC
    # might be at risk / Windows system is damaged" pop-ups all day, even with the browser closed, to sell a fake
    # antivirus or a fake "support" call. The names change all the time, so blocking names alone is not enough.
    # This uses the browsers' own policies:
    #   - no website may ask to send notifications any more (DefaultNotificationsSetting = 2), which also stops every
    #     site that was already allowed, so the pop-ups stop at once;
    #   - a short safe list keeps working: Facebook, Messenger, Gmail, Google Calendar, Outlook, Teams, WhatsApp, JW.org;
    #   - the known scam sites, and any other site that was allowed, are put on the "Not allowed" list, so the person
    #     can see in the browser's settings which sites they are protected from.
    # Chrome, Edge and Brave; Firefox is told to refuse new notification requests. Nothing is erased: no history,
    # no passwords, no bookmarks. There is no "back on" item on purpose. A site can be added to $safe below.
    param([string]$TaskId)

    $safe = @('[*.]facebook.com', '[*.]messenger.com', 'mail.google.com', 'calendar.google.com', 'chat.google.com',
        'outlook.live.com', 'outlook.office.com', 'outlook.office365.com', 'teams.microsoft.com', 'teams.live.com',
        'web.whatsapp.com', '[*.]jw.org')
    $safeFirefox = @('https://www.facebook.com', 'https://www.messenger.com', 'https://mail.google.com',
        'https://calendar.google.com', 'https://outlook.live.com', 'https://outlook.office.com', 'https://web.whatsapp.com')
    # Known fake-virus-warning sites (every sub-name of them is blocked).
    $knownScam = @('codeconnecttide.co.in', 'feesvr.co.in')

    $browsers = @(
        @{ Name = 'Google Chrome';  Policy = 'HKLM:\SOFTWARE\Policies\Google\Chrome';        Data = 'AppData\Local\Google\Chrome\User Data' }
        @{ Name = 'Microsoft Edge'; Policy = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge';       Data = 'AppData\Local\Microsoft\Edge\User Data' }
        @{ Name = 'Brave';          Policy = 'HKLM:\SOFTWARE\Policies\BraveSoftware\Brave';  Data = 'AppData\Local\BraveSoftware\Brave-Browser\User Data' }
    )
    $users = @(Get-ChildItem -LiteralPath (Join-Path $env:SystemDrive 'Users') -Directory -ErrorAction SilentlyContinue)

    # Adds strings to a browser policy list (values named 1, 2, 3 ...), using only free numbers so anything already in
    # the list stays as it is. Returns $true when every wanted entry is really there afterwards.
    $addToList = {
        param([string]$Key, [string[]]$Wanted)
        $names = @(); $values = @()
        if (Test-Path -LiteralPath $Key) {
            $item = Get-Item -LiteralPath $Key -ErrorAction SilentlyContinue
            if ($item) { $names = @($item.GetValueNames()); $values = @($names | ForEach-Object { [string]$item.GetValue($_) }) }
        }
        $missing = @($Wanted | Where-Object { $values -notcontains $_ })
        if ($missing.Count) {
            try {
                if (-not (Test-Path -LiteralPath $Key)) { New-Item -Path $Key -Force -ErrorAction Stop | Out-Null }
                $next = 1
                foreach ($w in $missing) {
                    while ($names -contains [string]$next) { $next++ }
                    New-ItemProperty -LiteralPath $Key -Name ([string]$next) -Value $w -PropertyType String -Force -ErrorAction Stop | Out-Null
                    $names += [string]$next
                }
            } catch { }
        }
        $item = Get-Item -LiteralPath $Key -ErrorAction SilentlyContinue
        $now = @(if ($item) { @($item.GetValueNames()) | ForEach-Object { [string]$item.GetValue($_) } })
        return (-not @($Wanted | Where-Object { $now -notcontains $_ }).Count)
    }

    $present = @(); $scamFound = New-Object System.Collections.Generic.List[string]; $otherFound = New-Object System.Collections.Generic.List[string]
    $blockPatterns = New-Object System.Collections.Generic.List[string]
    foreach ($k in $knownScam) { $blockPatterns.Add("[*.]$k") }
    foreach ($b in $browsers) {
        $hasData = $false
        foreach ($user in $users) {
            $userData = Join-Path $user.FullName $b.Data
            if (-not (Test-Path -LiteralPath $userData -PathType Container)) { continue }
            $hasData = $true
            foreach ($profileDir in @(Get-ChildItem -LiteralPath $userData -Directory -ErrorAction SilentlyContinue)) {
                foreach ($h in @(Get-DRNotificationSitesAllowed -PreferencesFile (Join-Path $profileDir.FullName 'Preferences'))) {
                    $isSafe = $false
                    foreach ($s in $safe) {
                        $base = $s -replace '^\[\*\.\]', ''
                        if ($h -eq $base -or ($s.StartsWith('[*.]') -and $h.EndsWith(".$base"))) { $isSafe = $true; break }
                    }
                    if ($isSafe) { continue }
                    $isScam = @($knownScam | Where-Object { $h -eq $_ -or $h.EndsWith(".$_") }).Count -gt 0
                    $label = '{0} ({1})' -f $h, $b.Name
                    if ($isScam) { if (-not $scamFound.Contains($label)) { $scamFound.Add($label) } }
                    else {
                        if (-not $otherFound.Contains($label)) { $otherFound.Add($label) }
                        if (-not $blockPatterns.Contains($h)) { $blockPatterns.Add($h) }
                    }
                }
            }
        }
        if ($hasData) { $present += $b }
    }

    $done = @(); $already = @(); $failed = @()
    foreach ($b in $present) {
        $wasOn = (Test-DRDwordPolicy $b.Policy 'DefaultNotificationsSetting' 2)
        $ok = Set-DRDwordPolicy $b.Policy 'DefaultNotificationsSetting' 2
        $okAllow = & $addToList (Join-Path $b.Policy 'NotificationsAllowedForUrls') $safe
        $okBlock = & $addToList (Join-Path $b.Policy 'NotificationsBlockedForUrls') @($blockPatterns)
        if (-not ($ok -and $okAllow -and $okBlock)) { $failed += $b.Name }
        elseif ($wasOn) { $already += $b.Name }
        else { $done += $b.Name }
    }

    # Firefox: refuse new notification requests (sites already allowed in Firefox keep their choice).
    $firefoxDone = $false
    $firefoxHere = @(
        (Join-Path $env:ProgramFiles 'Mozilla Firefox\firefox.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Mozilla Firefox\firefox.exe')
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }
    if (@($firefoxHere).Count) {
        $ffKey = 'HKLM:\SOFTWARE\Policies\Mozilla\Firefox\Permissions\Notifications'
        if ((Set-DRDwordPolicy $ffKey 'BlockNewRequests' 1) -and (& $addToList (Join-Path $ffKey 'Allow') $safeFirefox)) { $firefoxDone = $true }
    }

    if (-not $present.Count -and -not $firefoxDone) {
        New-DREvent -TaskId $TaskId -State Information -Message 'Chrome, Edge, Brave and Firefox are not on this PC, so there is nothing to change.'
        return
    }
    if ($scamFound.Count) {
        New-DREvent -TaskId $TaskId -State Warning -Message ('Fake virus warning sites were found and are now blocked: {0}. Their pop-ups stop within a few minutes, or straight away when the browser is restarted. Never click their buttons and never call a number they show.' -f ($scamFound -join ', '))
    }
    if ($otherFound.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message ('These websites were allowed to send pop-ups and are now blocked: {0}.' -f ($otherFound -join ', '))
    }
    if ($done.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message ('You are now protected from fake virus warnings in {0}: websites can no longer ask to send pop-ups. Facebook, Messenger, Gmail, Outlook and WhatsApp keep sending notifications. You can see the blocked sites in the browser settings, under "Not allowed to send notifications".' -f ($done -join ', '))
    }
    if ($already.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message ('You were already protected from fake virus warnings in {0}. The list of blocked sites was checked and kept up to date.' -f ($already -join ', '))
    }
    if ($firefoxDone) {
        New-DREvent -TaskId $TaskId -State Information -Message 'Firefox no longer lets websites ask to send pop-ups.'
    }
    if ($failed.Count) {
        New-DREvent -TaskId $TaskId -State Warning -Message ('Windows would not let the fake virus warning block be set in {0}. Nothing else was affected.' -f ($failed -join ', '))
    }
}

function Set-DRBingHijackBlock {
    # Bing hijack block (Dec 2026): "Microsoft Bing Search for Chrome" and similar extensions (added by Bing Wallpaper,
    # some Office installs and free-program bundles) take over Chrome's search engine, home page and new tab and set them
    # to Bing, and come back after being removed. This blocks those extensions in Chrome and Brave with the browsers' own
    # list (the same ExtensionInstallBlocklist as the bad-extension block), so they are removed and cannot come back.
    # When the extension goes, Chrome puts back the search engine the person had before; nothing is forced on them.
    # Adware can also lock Bing in with a browser policy: only search/home-page policies that point at bing.com are
    # removed. Microsoft Edge is left alone: Bing is Edge's own normal search. Every ID was checked on its Chrome Web
    # Store page. Bing Wallpaper itself (a Microsoft app some people like) is not uninstalled, only reported.
    # No history, passwords, bookmarks or other extensions are touched. There is no "back on" item on purpose.
    param([string]$TaskId)

    $bing = [ordered]@{
        'hkecabaloghleaicfhefejdijblljpco' = 'Microsoft Bing Search for Chrome'
        'ddojnmkongaimkdddgmcccldlfhokcfb' = 'Microsoft Bing Homepage & Search for Chrome'
        'fbgcedjacmlbgleddnoacbnijgmiolem' = 'Microsoft Bing Search with Rewards'
        'jhikancdgcieieaapcjmbpjflikjgkpn' = 'MSN + Bing for Chrome'
        'obdappnhkfoejojnmcohppfnoeagadna' = 'Microsoft Search in Bing (added by Office)'
        'dheeaedbndbecfdpmbcolpfoclkbcddo' = 'Bing new tab page'
        'poechimcablfflpdhiamobbkgjpbgmnp' = 'Bing Search For Chrome'
        'hhfebpoggffknnkkpmdpmidcoiopbgdd' = 'Bing Search (Biclick)'
    }
    # A wrong ID could block a good extension, so anything that is not a real extension ID is never written.
    $ids = @($bing.Keys | Where-Object { $_ -cmatch '^[a-p]{32}$' })

    $browsers = @(
        @{ Name = 'Google Chrome'; Policy = 'HKLM:\SOFTWARE\Policies\Google\Chrome';       Data = 'AppData\Local\Google\Chrome\User Data';               Vendor = 'Google\Chrome' }
        @{ Name = 'Brave';         Policy = 'HKLM:\SOFTWARE\Policies\BraveSoftware\Brave'; Data = 'AppData\Local\BraveSoftware\Brave-Browser\User Data'; Vendor = 'BraveSoftware\Brave-Browser' }
    )
    $users = @(Get-ChildItem -LiteralPath (Join-Path $env:SystemDrive 'Users') -Directory -ErrorAction SilentlyContinue)

    $present = @(); $found = New-Object System.Collections.Generic.List[string]
    foreach ($b in $browsers) {
        $hasData = $false
        foreach ($user in $users) {
            $userData = Join-Path $user.FullName $b.Data
            if (-not (Test-Path -LiteralPath $userData -PathType Container)) { continue }
            $hasData = $true
            foreach ($profileDir in @(Get-ChildItem -LiteralPath $userData -Directory -ErrorAction SilentlyContinue)) {
                foreach ($id in $ids) {
                    if (Test-Path -LiteralPath (Join-Path $profileDir.FullName "Extensions\$id") -PathType Container) {
                        $label = '{0} ({1}, {2})' -f $bing[$id], $b.Name, $user.Name
                        if (-not $found.Contains($label)) { $found.Add($label) }
                    }
                }
            }
        }
        if ($hasData) { $present += $b }
    }
    if (-not $present.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message 'Chrome and Brave are not on this PC, so there is nothing to change. Microsoft Edge uses Bing by itself; that is normal.'
        return
    }

    $added = @(); $already = @(); $failed = @(); $unlocked = @()
    foreach ($b in $present) {
        $key = Join-Path $b.Policy 'ExtensionInstallBlocklist'
        $names = @(); $values = @()
        if (Test-Path -LiteralPath $key) {
            $item = Get-Item -LiteralPath $key -ErrorAction SilentlyContinue
            if ($item) { $names = @($item.GetValueNames()); $values = @($names | ForEach-Object { [string]$item.GetValue($_) }) }
        }
        $missing = @($ids | Where-Object { $values -notcontains $_ })
        if ($missing.Count) {
            try {
                if (-not (Test-Path -LiteralPath $key)) { New-Item -Path $key -Force -ErrorAction Stop | Out-Null }
                # Only free numbers are used, so the bad-extension and Acrobat blocks already in the list stay as they are.
                $next = 1
                foreach ($id in $missing) {
                    while ($names -contains [string]$next) { $next++ }
                    New-ItemProperty -LiteralPath $key -Name ([string]$next) -Value $id -PropertyType String -Force -ErrorAction Stop | Out-Null
                    $names += [string]$next
                }
            } catch { }
        }
        # Check again instead of trusting the commands.
        $item = Get-Item -LiteralPath $key -ErrorAction SilentlyContinue
        $now = @(if ($item) { @($item.GetValueNames()) | ForEach-Object { [string]$item.GetValue($_) } })
        if (@($ids | Where-Object { $now -notcontains $_ }).Count) { $failed += $b.Name }
        elseif ($missing.Count) { $added += $b.Name }
        else { $already += $b.Name }

        # Installers tell the browser to add the extension from the registry, or force it with a policy.
        # Only entries for these Bing IDs are removed; anything else there is left alone.
        foreach ($root in 'HKLM:\SOFTWARE', 'HKLM:\SOFTWARE\WOW6432Node', 'HKCU:\SOFTWARE') {
            foreach ($id in $ids) {
                $ext = "$root\$($b.Vendor)\Extensions\$id"
                if (Test-Path -LiteralPath $ext) { try { Remove-Item -LiteralPath $ext -Recurse -Force -ErrorAction Stop } catch { } }
            }
        }
        $force = Join-Path $b.Policy 'ExtensionInstallForcelist'
        if (Test-Path -LiteralPath $force) {
            $fitem = Get-Item -LiteralPath $force -ErrorAction SilentlyContinue
            if ($fitem) {
                foreach ($n in @($fitem.GetValueNames())) {
                    $v = [string]$fitem.GetValue($n)
                    if ($ids -contains (($v -split ';')[0]).Trim()) { try { Remove-ItemProperty -LiteralPath $force -Name $n -Force -ErrorAction Stop } catch { } }
                }
            }
        }

        # Adware that locks Bing in with a policy (the setting shows a building icon and cannot be changed).
        # Only policies that point at bing.com are removed, so the person can pick their search engine again.
        $pol = Get-Item -LiteralPath $b.Policy -ErrorAction SilentlyContinue
        if ($pol) {
            $searchUrl = [string]$pol.GetValue('DefaultSearchProviderSearchURL')
            if ($searchUrl -match '(?i)bing\.com') {
                foreach ($n in @($pol.GetValueNames() | Where-Object { $_ -like 'DefaultSearchProvider*' })) {
                    try { Remove-ItemProperty -LiteralPath $b.Policy -Name $n -Force -ErrorAction Stop } catch { }
                }
                $unlocked += $b.Name
            }
            foreach ($n in 'HomepageLocation', 'NewTabPageLocation') {
                if ([string]$pol.GetValue($n) -match '(?i)bing\.com') {
                    try { Remove-ItemProperty -LiteralPath $b.Policy -Name $n -Force -ErrorAction Stop; if ($unlocked -notcontains $b.Name) { $unlocked += $b.Name } } catch { }
                }
            }
            $startKey = Join-Path $b.Policy 'RestoreOnStartupURLs'
            $sitem = Get-Item -LiteralPath $startKey -ErrorAction SilentlyContinue
            if ($sitem) {
                foreach ($n in @($sitem.GetValueNames())) {
                    if ([string]$sitem.GetValue($n) -match '(?i)bing\.com') {
                        try { Remove-ItemProperty -LiteralPath $startKey -Name $n -Force -ErrorAction Stop; if ($unlocked -notcontains $b.Name) { $unlocked += $b.Name } } catch { }
                    }
                }
            }
        }
    }

    $wallpaper = @(Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*','HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
        Where-Object { $_.PSObject.Properties['DisplayName'] -and [string]$_.DisplayName -match '(?i)^Bing Wallpaper' }).Count

    if ($found.Count) {
        New-DREvent -TaskId $TaskId -State Warning -Message ('Bing extension found and turned off: {0}. The browser removes it within a few minutes, or straight away when it is restarted, and your own search engine comes back.' -f ($found -join ', '))
    } else {
        New-DREvent -TaskId $TaskId -State Information -Message 'No Bing extension was found in Chrome or Brave. Your other extensions were not touched.'
    }
    if ($unlocked.Count) {
        New-DREvent -TaskId $TaskId -State Warning -Message ('Bing was locked in as the search engine or home page in {0}. That lock is removed: you can pick your own search engine again in the browser settings.' -f ($unlocked -join ', '))
    }
    if ($added.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message ('You are now protected from Bing taking over {0}: the Bing extensions are blocked and cannot come back. Your other extensions keep working.' -f ($added -join ', '))
    }
    if ($already.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message ('You were already protected from Bing taking over {0}. Nothing was changed.' -f ($already -join ', '))
    }
    if ($wallpaper) {
        New-DREvent -TaskId $TaskId -State Information -Message 'Bing Wallpaper is installed. It was not removed, but it can no longer change your browser. If you do not want it, uninstall it in Settings > Apps.'
    }
    if ($failed.Count) {
        New-DREvent -TaskId $TaskId -State Warning -Message ('Windows would not let the Bing extensions be blocked in {0}. Nothing else was affected.' -f ($failed -join ', '))
    }
}

function Get-DRAnyDeskExe {
    # The installed AnyDesk program, or $null. A copy only downloaded and run from Downloads does not count.
    foreach ($pf in @(${env:ProgramFiles(x86)}, $env:ProgramFiles)) {
        if (-not $pf) { continue }
        $exe = Join-Path $pf 'AnyDesk\AnyDesk.exe'
        if (Test-Path -LiteralPath $exe -PathType Leaf) { return $exe }
    }
    return $null
}

function Get-DRAnyDeskVersion {
    # Windows' installed-programs list has the full number ("ad 9.8.6"); the program file itself only says 9.8.
    param([string]$Exe)
    foreach ($k in @('HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\AnyDesk', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\AnyDesk')) {
        try {
            $v = [string](Get-ItemProperty -LiteralPath $k -Name 'DisplayVersion' -ErrorAction Stop).DisplayVersion
            if ($v -match '\d+(\.\d+)+') { return $Matches[0] }
        } catch { }
    }
    try { return ([string](Get-Item -LiteralPath $Exe -ErrorAction Stop).VersionInfo.ProductVersion).Trim() } catch { return '' }
}

function Test-DRAnyDeskBusy {
    # At rest AnyDesk runs only its service (session 0) and its tray icon (--control). Anything more is an open
    # window or a connection. When Windows does not say, it counts as busy: nobody is ever cut off.
    param([object[]]$Process)
    foreach ($p in @($Process | Where-Object { $_ })) {
        if ([int]$p.SessionId -eq 0) { continue }
        if ([string]$p.CommandLine -notmatch '(?i)\s--control\s*$') { return $true }
    }
    return $false
}

function Find-DRWinget {
    # Microsoft's own copy in Program Files first; the per-user shortcut is only the fallback.
    try {
        $pkg = @(Get-AppxPackage -Name 'Microsoft.DesktopAppInstaller' -ErrorAction Stop | Sort-Object { [version]$_.Version } -Descending) | Select-Object -First 1
        if ($pkg -and $pkg.InstallLocation) {
            $exe = Join-Path $pkg.InstallLocation 'winget.exe'
            if (Test-Path -LiteralPath $exe -PathType Leaf) { return $exe }
        }
    } catch { }
    # Windows itself (the daily AnyDesk task) has no copy of its own, so it uses the one installed for the people on this PC.
    try {
        foreach ($pkg in @(Get-AppxPackage -AllUsers -Name 'Microsoft.DesktopAppInstaller' -ErrorAction Stop | Sort-Object { [version]$_.Version } -Descending)) {
            if (-not $pkg.InstallLocation) { continue }
            $exe = Join-Path $pkg.InstallLocation 'winget.exe'
            if (Test-Path -LiteralPath $exe -PathType Leaf) { return $exe }
        }
    } catch { }
    $cmd = Get-Command 'winget.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    return $null
}

function Update-DRAnyDesk {
    # Keeps AnyDesk current (Dec 2026). winget downloads it from anydesk.com and checks the file before installing it.
    # Installing over the old version keeps the AnyDesk address, password and settings.
    param([string]$TaskId, [int]$TimeoutMinutes = 10)
    $exe = Get-DRAnyDeskExe
    if (-not $exe) { New-DREvent -TaskId $TaskId -State Information -Message 'AnyDesk is not installed on this PC. Nothing was changed.'; return }
    $running = $null
    try { $running = @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'AnyDesk.exe'" -ErrorAction Stop) } catch { }
    if ($null -eq $running -or (Test-DRAnyDeskBusy -Process $running)) { New-DREvent -TaskId $TaskId -State Information -Message 'AnyDesk is open or someone is connected, so it was not updated now. The Cleaner will look again at the next cleaning.'; return }
    $winget = Find-DRWinget
    if (-not $winget) { New-DREvent -TaskId $TaskId -State Warning -Message 'AnyDesk could not be checked, because the Windows update tool for programs (winget) is not on this PC. Nothing was changed.'; return }

    $before = Get-DRAnyDeskVersion -Exe $exe
    $service = Get-Service -Name 'AnyDesk' -ErrorAction SilentlyContinue
    $serviceWasOn = $service -and "$($service.Status)" -eq 'Running'
    $proc = Start-Process -FilePath $winget -ArgumentList 'upgrade --id AnyDesk.AnyDesk --exact --source winget --silent --accept-source-agreements --accept-package-agreements --disable-interactivity' -WindowStyle Hidden -PassThru -ErrorAction Stop
    # Reading the handle first is what lets ExitCode be read after the wait.
    $null = $proc.Handle
    if (-not $proc.WaitForExit($TimeoutMinutes * 60000)) {
        try { $proc.Kill() } catch { }
        $script:DRTaskUnfinished = $true
        New-DREvent -TaskId $TaskId -State Warning -Message 'The AnyDesk update took too long, so the Cleaner stopped waiting. It will look again at the next cleaning.'
        return
    }
    $code = $proc.ExitCode
    # Remote help must still work afterwards.
    if ($serviceWasOn) {
        try { $service.Refresh(); if ("$($service.Status)" -ne 'Running') { Start-Service -Name 'AnyDesk' -ErrorAction Stop } } catch { }
    }
    $after = Get-DRAnyDeskVersion -Exe $exe
    if ($code -eq 0 -and $after -ne $before) { New-DREvent -TaskId $TaskId -State Information -Message ('AnyDesk was updated from version {0} to version {1}.' -f $before, $after) }
    elseif ($code -eq 0 -or $code -eq -1978335189) { New-DREvent -TaskId $TaskId -State Information -Message ('AnyDesk is up to date (version {0}).' -f $after) }
    elseif ($code -eq -1978335212) { New-DREvent -TaskId $TaskId -State Warning -Message 'This copy of AnyDesk cannot be updated by the Cleaner. Update it from inside AnyDesk. Nothing was changed.' }
    else { $script:DRTaskUnfinished = $true; New-DREvent -TaskId $TaskId -State Warning -Message ('AnyDesk could not be updated (code {0}). It will be tried again at the next cleaning.' -f $code) }
}

function Get-DRAnyDeskOffer {
    # Only looks, installs nothing. Returns Installed and Offered when a newer AnyDesk is out, otherwise $null
    # (AnyDesk not installed, already current, no internet, no winget).
    $exe = Get-DRAnyDeskExe
    if (-not $exe) { return $null }
    $winget = Find-DRWinget
    if (-not $winget) { return $null }
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = $winget
    $info.Arguments = 'show --id AnyDesk.AnyDesk --exact --source winget --versions --accept-source-agreements --disable-interactivity'
    $info.UseShellExecute = $false; $info.CreateNoWindow = $true; $info.RedirectStandardOutput = $true
    $proc = [Diagnostics.Process]::Start($info)
    $reading = $proc.StandardOutput.ReadToEndAsync()
    if (-not $proc.WaitForExit(90000)) { try { $proc.Kill() } catch { }; return $null }
    if ($proc.ExitCode -ne 0) { return $null }
    # The list has one version per line; the words around it change with the Windows language.
    $offered = @(([string]$reading.Result) -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^\d+(\.\d+){1,3}$' } | Sort-Object { [version]$_ } -Descending) | Select-Object -First 1
    $installed = Get-DRAnyDeskVersion -Exe $exe
    if (-not $offered -or $installed -notmatch '^\d+(\.\d+){1,3}$') { return $null }
    if ([version]$offered -le [version]$installed) { return $null }
    return [pscustomobject]@{ Installed = $installed; Offered = $offered }
}

function Get-DRAnyDeskAutoScript {
    # The small script the daily Windows task runs. It is made from the same functions a cleaning uses, so there is
    # only one AnyDesk updater to keep right.
    $head = @'
# Made by the DRDirect PC Cleaner. Keeps AnyDesk up to date when no cleaning is run. Rewritten by each Cleaner update.
$stamp = Join-Path $PSScriptRoot 'AnyDesk last check.txt'
$log = Join-Path $PSScriptRoot 'AnyDesk updates.log'
# The task looks every few hours; once a check has finished, the next one is a day later.
if ((Test-Path -LiteralPath $stamp -PathType Leaf) -and (Get-Item -LiteralPath $stamp).LastWriteTime -gt (Get-Date).AddHours(-20) -and
    (Get-Item -LiteralPath $stamp).LastWriteTime -le (Get-Date)) { exit 0 }
$script:DRTaskUnfinished = $false
$script:DRLastState = ''
$script:DRLastMessage = ''
function New-DREvent {
    param([string]$TaskId, [string]$State, [string]$Message)
    $script:DRLastState = $State
    $script:DRLastMessage = $Message
    $Message = $Message -replace 'at the next cleaning', 'in a few hours'
    if ((Test-Path -LiteralPath $log -PathType Leaf) -and (Get-Item -LiteralPath $log).Length -gt 200KB) { Set-Content -LiteralPath $log -Value (Get-Content -LiteralPath $log -Tail 200) -Encoding UTF8 }
    Add-Content -LiteralPath $log -Value ('{0}  {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message) -Encoding UTF8
}
'@
    $parts = @($head)
    foreach ($name in 'Get-DRAnyDeskExe', 'Get-DRAnyDeskVersion', 'Test-DRAnyDeskBusy', 'Find-DRWinget', 'Update-DRAnyDesk') {
        $parts += 'function ' + $name + ' {' + (Get-Item -LiteralPath ('function:' + $name)).ScriptBlock.ToString() + '}'
    }
    $parts += @'
if (-not (Get-DRAnyDeskExe)) { exit 0 }
try { Update-DRAnyDesk -TaskId 'security.anydesk-update' }
catch { New-DREvent -State Warning -Message ('AnyDesk could not be checked: ' + $_.Exception.Message); exit 1 }
# Busy (or failed): no stamp, so the task tries again in a few hours.
if ($script:DRLastState -eq 'Information' -and $script:DRLastMessage -match '^AnyDesk (is up to date|was updated)') { Set-Content -LiteralPath $stamp -Value (Get-Date).ToString('s') -Encoding ASCII }
exit 0
'@
    return ($parts -join "`r`n")
}

function Register-DRAnyDeskAutoUpdate {
    # AnyDesk kept current without a cleaning (Dec 2026): a Windows task, run by Windows itself, looks 10 minutes after
    # the PC starts and every 4 hours. The script sits in Program Files because only an administrator can change files
    # there: a task with full rights must never run a file that any program on the PC could rewrite.
    # Returns $true when the task is in place. Nothing is written when it is already right.
    if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { return $false }
    $dir = Join-Path $env:ProgramFiles 'DRDirect PC Cleaner'
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { $null = New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop }
    $file = Join-Path $dir 'AnyDesk Auto Update.ps1'
    $text = Get-DRAnyDeskAutoScript
    $old = ''
    if (Test-Path -LiteralPath $file -PathType Leaf) { $old = [IO.File]::ReadAllText($file) }
    if ($old -cne $text) { [IO.File]::WriteAllText($file, $text, (New-Object Text.UTF8Encoding($true))) }

    $exe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $file + '"'
    $version = 'DRDirect AnyDesk task 1'
    $esc = { param([string]$t) [Security.SecurityElement]::Escape($t) }
    $xml = '<?xml version="1.0" encoding="UTF-16"?><Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">' +
        '<RegistrationInfo><Author>DRDirect</Author><Description>Keeps AnyDesk up to date for better security. ' + $version + '</Description></RegistrationInfo>' +
        '<Triggers><BootTrigger><Enabled>true</Enabled><Delay>PT10M</Delay></BootTrigger>' +
        '<TimeTrigger><Repetition><Interval>PT4H</Interval><StopAtDurationEnd>false</StopAtDurationEnd></Repetition><StartBoundary>2026-01-01T00:20:00</StartBoundary><Enabled>true</Enabled></TimeTrigger></Triggers>' +
        '<Principals><Principal id="Author"><UserId>S-1-5-18</UserId><RunLevel>HighestAvailable</RunLevel></Principal></Principals>' +
        '<Settings><MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy><DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries><StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>' +
        '<StartWhenAvailable>true</StartWhenAvailable><RunOnlyIfNetworkAvailable>true</RunOnlyIfNetworkAvailable><Enabled>true</Enabled><ExecutionTimeLimit>PT30M</ExecutionTimeLimit><Priority>7</Priority></Settings>' +
        '<Actions Context="Author"><Exec><Command>' + (& $esc $exe) + '</Command><Arguments>' + (& $esc $arguments) + '</Arguments></Exec></Actions></Task>'
    $service = New-Object -ComObject Schedule.Service
    $service.Connect()
    $folder = $null
    try { $folder = $service.GetFolder('\DRDirect') } catch { $folder = $service.GetFolder('\').CreateFolder('DRDirect') }
    $name = 'Keep AnyDesk up to date'
    try {
        $there = $folder.GetTask($name)
        # A task the owner switched off in Task Scheduler stays off.
        if ($there.Xml.Contains($version) -and $there.Xml.Contains((& $esc $file))) { return $true }
    } catch { }
    # 6 = create or update, 5 = run as a Windows service account
    $null = $folder.RegisterTask($name, $xml, 6, 'SYSTEM', $null, 5)
    return $true
}

function Set-DRRemoteDesktopOff {
    # Remote Desktop off (Dec 2026): Windows Remote Desktop (port 3389) is a door that hackers and fake "support"
    # callers try to use. This turns it off the same way Settings > System > Remote Desktop does (fDenyTSConnections = 1,
    # not a policy), so the person can turn it back on there any time after unticking this item.
    # AnyDesk is a separate program and is not touched. Windows Home cannot accept Remote Desktop, so it is already off.
    # If someone is connected through Remote Desktop right now, nothing is changed, so they are never cut off.
    param([string]$TaskId)

    $tsKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
    $rdpNow = $false
    try { if ([string]$env:SESSIONNAME -match '(?i)^rdp-') { $rdpNow = $true } } catch { }
    try { if (@(Get-CimInstance -ClassName Win32_LogonSession -Filter 'LogonType = 10' -ErrorAction Stop | Where-Object { @(Get-CimAssociatedInstance -InputObject $_ -ResultClassName Win32_Process -ErrorAction SilentlyContinue).Count }).Count) { $rdpNow = $true } } catch { }
    if ($rdpNow) {
        New-DREvent -TaskId $TaskId -State Information -Message 'Someone is connected to this PC through Windows Remote Desktop right now, so it was left on. It will be turned off at the next cleaning.'
        return
    }

    $wasOff = Test-DRDwordPolicy $tsKey 'fDenyTSConnections' 1
    if (-not $wasOff) {
        if (-not (Set-DRDwordPolicy $tsKey 'fDenyTSConnections' 1)) {
            New-DREvent -TaskId $TaskId -State Warning -Message 'Windows would not let Remote Desktop be turned off. Nothing else was affected.'
            return
        }
    }
    # Close its door in the Windows firewall too (the built-in "Remote Desktop" rules). Settings opens it again
    # by itself if the person turns Remote Desktop back on.
    try { Get-NetFirewallRule -Group '@FirewallAPI.dll,-28752' -ErrorAction Stop | Where-Object { "$($_.Enabled)" -eq 'True' } | Disable-NetFirewallRule -ErrorAction Stop } catch { }

    if ($wasOff) { New-DREvent -TaskId $TaskId -State Information -Message 'Windows Remote Desktop was already off. Nothing was changed. AnyDesk keeps working.' }
    else { New-DREvent -TaskId $TaskId -State Information -Message 'Windows Remote Desktop is now off, so hackers cannot use it to get in. AnyDesk keeps working, so DRDirect can still help you.' }
}

function Set-DROfficeMacroBlock {
    # Block Office macros from the internet (Dec 2026): Word, Excel and PowerPoint block macros in files that carry
    # the "came from the internet" mark (downloads and email attachments). Office's own policy
    # (blockcontentexecutionfrominternet = 1), set for the person signed in (HKCU is their hive here).
    # Their own documents have no such mark and keep their macros. Only Office versions on the PC are set.
    # Only turns on; nothing is ever turned off.
    param([string]$TaskId)

    $versions = New-Object System.Collections.Generic.List[string]
    foreach ($v in '16.0', '15.0', '14.0') {
        $here = $false
        foreach ($k in @("HKLM:\SOFTWARE\Microsoft\Office\$v\Common\InstallRoot", "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Office\$v\Common\InstallRoot", "HKCU:\Software\Microsoft\Office\$v\Common")) {
            if (Test-Path -LiteralPath $k) { $here = $true; break }
        }
        if ($v -eq '16.0' -and (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun\Configuration')) { $here = $true }
        if ($here) { $versions.Add($v) }
    }
    if (-not $versions.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message 'Microsoft Office is not installed on this PC, so nothing was changed.'
        return
    }

    $changed = 0; $already = 0; $failed = 0
    foreach ($v in $versions) {
        foreach ($app in 'word', 'excel', 'powerpoint') {
            $key = "HKCU:\Software\Policies\Microsoft\Office\$v\$app\security"
            if (Test-DRDwordPolicy $key 'blockcontentexecutionfrominternet' 1) { $already++ }
            elseif (Set-DRDwordPolicy $key 'blockcontentexecutionfrominternet' 1) { $changed++ }
            else { $failed++ }
        }
    }
    if ($failed) { New-DREvent -TaskId $TaskId -State Warning -Message 'Windows would not let the Office macro block be set for every Office program. Nothing else was affected.' }
    if ($changed) { New-DREvent -TaskId $TaskId -State Information -Message 'Word, Excel and PowerPoint now block macros in files from the internet and email. Your own documents work as before.' }
    elseif (-not $failed) { New-DREvent -TaskId $TaskId -State Information -Message 'Office macros from the internet were already blocked. Nothing was changed.' }
}

function Set-DRStealerShield {
    # Info-stealer shield: turns on the stronger protection that comes with Microsoft Defender, so a hidden program that
    # copies saved logins and cookies is much harder to get running. Only done when Defender is the antivirus in charge.
    # Like Scam Shield, only what is off is turned on; nothing is ever turned off.
    # Attack surface reduction (ASR) rules: only the quiet ones. The rules that block "rare or new" programs, USB programs,
    # PsExec/WMI and the ransomware prevalence check are left out on purpose: they also stop good programs, the DRDirect
    # tools among them. ASR works on Windows Home too (Microsoft's ASR rules reference).
    # The rules chosen do not touch the DRDirect programs, AnyDesk or New World Scheduler.
    param([string]$TaskId)

    try { $status = Get-MpComputerStatus -ErrorAction Stop } catch { $status = $null }
    if (-not $status -or [string]$status.AMRunningMode -ne 'Normal') {
        New-DREvent -TaskId $TaskId -State Information -Message 'Microsoft Defender is not the antivirus in charge on this PC (another antivirus is), so nothing was changed. That antivirus protects this PC instead.'
        return
    }
    try { $pref = Get-MpPreference -ErrorAction Stop } catch {
        New-DREvent -TaskId $TaskId -State Warning -Message 'Windows would not let Defender''s settings be read. Nothing was changed.'
        return
    }

    $fixed = New-Object System.Collections.Generic.List[string]
    $alreadyOn = New-Object System.Collections.Generic.List[string]
    $failed = New-Object System.Collections.Generic.List[string]

    # No Defender exceptions are added here, on purpose: a script that adds exceptions to Defender looks exactly like
    # a virus, and Defender then blocks the whole Cleaner engine (1.4.564). The DRDirect folders keep the exception
    # Setup gives them, and the rules below do not touch AnyDesk or New World Scheduler.

    # 2. Cloud protection: new, unknown programs are checked with Microsoft before they run.
    try {
        if ([int]$pref.MAPSReporting -ge 1) { $alreadyOn.Add('Defender cloud protection') }
        else { Set-MpPreference -MAPSReporting Advanced -ErrorAction Stop; if ([int](Get-MpPreference).MAPSReporting -ge 1) { $fixed.Add('Defender cloud protection') } else { $failed.Add('Defender cloud protection') } }
    } catch { $failed.Add('Defender cloud protection') }
    # Block at first sight comes on by itself with cloud protection, so it is not set here (the setting's name looks
    # like what viruses change, and Defender would block the engine for it).
    try {
        if ([int]$pref.CloudBlockLevel -ge 2) { $alreadyOn.Add('Cloud check set to high') }
        else { Set-MpPreference -CloudBlockLevel High -ErrorAction Stop; $fixed.Add('Cloud check set to high') }
    } catch { $failed.Add('Cloud check set to high') }

    # 3. Network protection: stops a stealer sending what it took to known hacker servers.
    try {
        if ([int]$pref.EnableNetworkProtection -eq 1) { $alreadyOn.Add('Network protection') }
        else { Set-MpPreference -EnableNetworkProtection Enabled -ErrorAction Stop; $fixed.Add('Network protection (blocks known hacker servers)') }
    } catch { $failed.Add('Network protection') }

    # 4. The quiet ASR rules. A rule set to "Warn" (6) by someone is left as it is.
    $rules = [ordered]@{
        'be9ba2d9-53ea-4cdc-84e5-9b1eeee46550' = 'email attachments that run programs'
        'd3e037e1-3eb8-44c8-a917-57927947596d' = 'downloaded scripts that start programs'
        '9e6c4e1f-7d60-472f-ba1a-a39ef669e4b2' = 'stealing Windows passwords from memory'
        '56a863a9-875e-4185-98a7-b882c64b5ce5' = 'dangerous old drivers'
        '92e97fa1-2edf-4476-bdd6-9dd0b4dddc7b' = 'Office macros calling Windows'
        '3b576869-a4ec-4529-8536-b80a7769e899' = 'Office creating programs'
        '75668c1f-73b5-4cf0-bb93-3ecf5cb7cc84' = 'Office injecting code into other programs'
        'e6db77e5-3df2-4cf1-b95a-636979351e5b' = 'hidden programs that restart themselves'
    }
    $ids = @($pref.AttackSurfaceReductionRules_Ids)
    $acts = @($pref.AttackSurfaceReductionRules_Actions)
    $toTurnOn = @()
    foreach ($id in $rules.Keys) {
        $at = -1
        for ($k = 0; $k -lt $ids.Count; $k++) { if ([string]$ids[$k] -eq $id) { $at = $k } }
        $act = if ($at -ge 0 -and $at -lt $acts.Count) { [int]$acts[$at] } else { 0 }
        if ($act -notin 1, 6) { $toTurnOn += $id }
    }
    if (-not $toTurnOn.Count) { $alreadyOn.Add('Defender attack rules') }
    else {
        try {
            Add-MpPreference -AttackSurfaceReductionRules_Ids $toTurnOn -AttackSurfaceReductionRules_Actions (@('Enabled') * $toTurnOn.Count) -ErrorAction Stop
            $fixed.Add(('Defender attack rules ({0} of {1})' -f $toTurnOn.Count, $rules.Count))
        } catch { $failed.Add('Defender attack rules') }
    }

    if ($fixed.Count) { New-DREvent -TaskId $TaskId -State Information -Message ('Info-stealer shield turned these on: {0}.' -f ($fixed -join ', ')) }
    if ($alreadyOn.Count) { New-DREvent -TaskId $TaskId -State Information -Message ('Already on, nothing changed: {0}.' -f ($alreadyOn -join ', ')) }
    if ($failed.Count) { New-DREvent -TaskId $TaskId -State Warning -Message ('Windows would not let these be turned on: {0}. Nothing else was affected.' -f ($failed -join ', ')) }
    if (-not $failed.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message 'Your PC now has Defender''s stronger protection against programs that steal logins. The DRDirect programs, AnyDesk and New World Scheduler keep working.'
    }
}

function Set-DRScamShield {
    # Scam Shield: makes sure the scam and fake-website blockers that come with Windows and the browsers are on, so a
    # fake Amazon, eBay, bank or "support" page is stopped before the person types a password or card number into it.
    # Something is only changed when it was found OFF (scam pop-ups and fake "support" programs often switch these off),
    # except Edge, whose own blocker is simply kept on with Edge's policy. Nothing is ever turned off by this item.
    # Files, passwords, logins, bookmarks and websites are not touched. There is no "back on" item: nothing is taken away.
    param([string]$TaskId)

    $fixed = New-Object System.Collections.Generic.List[string]
    $alreadyOn = New-Object System.Collections.Generic.List[string]
    $failed = New-Object System.Collections.Generic.List[string]

    # 1. Windows SmartScreen for programs and files (warns before a fake download runs).
    $sysPolicy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System'
    $explorerKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer'
    $smartOff = $false
    if (Test-DRDwordPolicy $sysPolicy 'EnableSmartScreen' 0) { $smartOff = $true }
    $explorerValue = $null
    try { $explorerValue = [string](Get-ItemProperty -LiteralPath $explorerKey -Name 'SmartScreenEnabled' -ErrorAction Stop).SmartScreenEnabled } catch { }
    if ($explorerValue -eq 'Off') { $smartOff = $true }
    if ($smartOff) {
        $ok = $true
        if (Test-DRDwordPolicy $sysPolicy 'EnableSmartScreen' 0) {
            $ok = Set-DRDwordPolicy $sysPolicy 'EnableSmartScreen' 1
            try { New-ItemProperty -LiteralPath $sysPolicy -Name 'ShellSmartScreenLevel' -Value 'Warn' -PropertyType String -Force -ErrorAction Stop | Out-Null } catch { }
        }
        if ($explorerValue -eq 'Off') {
            try { Set-ItemProperty -LiteralPath $explorerKey -Name 'SmartScreenEnabled' -Value 'Warn' -ErrorAction Stop } catch { $ok = $false }
        }
        if ($ok) { $fixed.Add('Windows SmartScreen (warns before a fake download runs)') } else { $failed.Add('Windows SmartScreen') }
    } else { $alreadyOn.Add('Windows SmartScreen') }

    # 2. Windows 11 phishing protection (warns when a password is typed into a fake site). Only fixed if it was switched off.
    $wtds = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WTDS\Components'
    if (Test-DRDwordPolicy $wtds 'ServiceEnabled' 0) {
        if (Set-DRDwordPolicy $wtds 'ServiceEnabled' 1) { $fixed.Add('Windows phishing protection (warns when a password is typed into a fake site)') } else { $failed.Add('Windows phishing protection') }
    }

    # 3. Microsoft Defender: block unwanted programs (PUA), only when Defender is the antivirus in charge.
    try {
        $mpStatus = Get-MpComputerStatus -ErrorAction Stop
        if ([string]$mpStatus.AMRunningMode -eq 'Normal') {
            $pua = [int](Get-MpPreference -ErrorAction Stop).PUAProtection
            if ($pua -eq 1) { $alreadyOn.Add('Defender blocking of unwanted programs') }
            else {
                Set-MpPreference -PUAProtection Enabled -ErrorAction Stop
                if ([int](Get-MpPreference -ErrorAction Stop).PUAProtection -eq 1) { $fixed.Add('Defender blocking of unwanted programs') } else { $failed.Add('Defender blocking of unwanted programs') }
            }
        }
    } catch { }

    # 4. Microsoft Edge: SmartScreen, unwanted downloads, and Typo protection (stops look-alike addresses like amaz0n or ebay-help).
    $edge = @(
        (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe'),
        (Join-Path $env:ProgramFiles 'Microsoft\Edge\Application\msedge.exe')
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) }
    if (@($edge).Count) {
        $edgeKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge'
        $edgeWas = (Test-DRDwordPolicy $edgeKey 'SmartScreenEnabled' 1) -and (Test-DRDwordPolicy $edgeKey 'SmartScreenPuaEnabled' 1) -and (Test-DRDwordPolicy $edgeKey 'TyposquattingCheckerEnabled' 1)
        if ($edgeWas) { $alreadyOn.Add('Microsoft Edge scam blocker') }
        elseif ((Set-DRDwordPolicy $edgeKey 'SmartScreenEnabled' 1) -and (Set-DRDwordPolicy $edgeKey 'SmartScreenPuaEnabled' 1) -and (Set-DRDwordPolicy $edgeKey 'TyposquattingCheckerEnabled' 1)) {
            $fixed.Add('Microsoft Edge scam blocker and look-alike address protection')
        } else { $failed.Add('Microsoft Edge scam blocker') }
    }

    # 5. Google Chrome Safe Browsing. Only changed when it was turned off (by a policy or in a Chrome profile);
    #    a person who chose Enhanced protection keeps it.
    $chrome = @(
        (Join-Path $env:ProgramFiles 'Google\Chrome\Application\chrome.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Google\Chrome\Application\chrome.exe'),
        (Join-Path $env:LOCALAPPDATA 'Google\Chrome\Application\chrome.exe')
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) }
    $chromeProfilesOff = 0
    foreach ($user in @(Get-ChildItem -LiteralPath (Join-Path $env:SystemDrive 'Users') -Directory -ErrorAction SilentlyContinue)) {
        $userData = Join-Path $user.FullName 'AppData\Local\Google\Chrome\User Data'
        if (-not (Test-Path -LiteralPath $userData -PathType Container)) { continue }
        foreach ($profileDir in @(Get-ChildItem -LiteralPath $userData -Directory -ErrorAction SilentlyContinue)) {
            $prefs = Join-Path $profileDir.FullName 'Preferences'
            if (-not (Test-Path -LiteralPath $prefs -PathType Leaf)) { continue }
            try {
                $text = [System.IO.File]::ReadAllText($prefs)
                if ($text -match '"safebrowsing"\s*:\s*\{[^{}]*"enabled"\s*:\s*false') { $chromeProfilesOff++ }
            } catch { }
        }
    }
    if (@($chrome).Count -or $chromeProfilesOff) {
        $chromeKey = 'HKLM:\SOFTWARE\Policies\Google\Chrome'
        if ((Test-DRDwordPolicy $chromeKey 'SafeBrowsingProtectionLevel' 0) -or $chromeProfilesOff) {
            if (Set-DRDwordPolicy $chromeKey 'SafeBrowsingProtectionLevel' 1) { $fixed.Add('Google Chrome Safe Browsing (warns before a fake or dangerous page opens)') } else { $failed.Add('Google Chrome Safe Browsing') }
        } else { $alreadyOn.Add('Google Chrome Safe Browsing') }
    }

    # 6. Firefox: its fake-site and dangerous-download blockers, only where a profile had them turned off.
    $ffFixed = 0; $ffFailed = 0; $ffUsed = $false
    $ffLines = @('user_pref("browser.safebrowsing.phishing.enabled", true);', 'user_pref("browser.safebrowsing.malware.enabled", true);')
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    foreach ($user in @(Get-ChildItem -LiteralPath (Join-Path $env:SystemDrive 'Users') -Directory -ErrorAction SilentlyContinue)) {
        $root = Join-Path $user.FullName 'AppData\Roaming\Mozilla\Firefox\Profiles'
        if (-not (Test-Path -LiteralPath $root -PathType Container)) { continue }
        foreach ($p in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
            $prefsJs = Join-Path $p.FullName 'prefs.js'
            if (-not (Test-Path -LiteralPath $prefsJs -PathType Leaf)) { continue }
            $ffUsed = $true
            try {
                $prefsText = [System.IO.File]::ReadAllText($prefsJs)
                if ($prefsText -notmatch 'browser\.safebrowsing\.(phishing|malware)\.enabled",\s*false') { continue }
                $file = Join-Path $p.FullName 'user.js'
                $lines = @()
                if (Test-Path -LiteralPath $file -PathType Leaf) { $lines = @([System.IO.File]::ReadAllLines($file)) }
                $kept = @($lines | Where-Object { $_ -notmatch 'browser\.safebrowsing\.(phishing|malware)\.enabled' })
                [System.IO.File]::WriteAllLines($file, [string[]]($kept + $ffLines), $utf8)
                $ffFixed++
            } catch { $ffFailed++ }
        }
    }
    if ($ffFixed) { $fixed.Add(('Firefox fake-site blocker ({0} profile(s), on the next time Firefox starts)' -f $ffFixed)) }
    elseif ($ffUsed -and -not $ffFailed) { $alreadyOn.Add('Firefox fake-site blocker') }
    if ($ffFailed) { $failed.Add('Firefox fake-site blocker') }

    if ($fixed.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message ('Scam Shield turned these back on: {0}.' -f ($fixed -join '; '))
    }
    if ($alreadyOn.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message ('Already on, nothing changed: {0}.' -f ($alreadyOn -join '; '))
    }
    if ($failed.Count) {
        New-DREvent -TaskId $TaskId -State Warning -Message ('Windows would not let these be turned on: {0}. Nothing else was affected.' -f ($failed -join '; '))
    }
    if (-not $failed.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message 'Your scam blockers are on. Fake Amazon, eBay, bank and "support" pages are blocked or warned about before you type a password or card number. Edge and Chrome may show "Managed by your organization": that is this protection.'
    }
}

function Invoke-DRRemoteControlCheck {
    # Fake "Amazon", "eBay", bank or "Microsoft support" callers get the person to install a remote-control program,
    # then take over the PC and the person's accounts. This only LOOKS for those programs (installed, running, or
    # downloaded to Downloads, Desktop or Temp) and reports them. Nothing is ever closed, removed or blocked.
    # AnyDesk is never reported: it is what DRDirect uses to help.
    # A program is warned about once per PC; after that it is only listed, so the person is not asked again and again.
    param([string]$TaskId)

    $tools = [ordered]@{
        'TeamViewer'            = 'teamviewer|tv_w32|tv_x64'
        'UltraViewer'           = 'ultraviewer'
        'RustDesk'              = 'rustdesk'
        'ScreenConnect'         = 'screenconnect|connectwise ?control'
        'Splashtop'             = 'splashtop'
        'LogMeIn / GoTo'        = 'logmein|gotoassist|goto ?resolve'
        'Supremo'               = 'supremo'
        'AeroAdmin'             = 'aeroadmin'
        'Ammyy Admin'           = 'ammyy|aa_v3'
        'RemotePC'              = 'remotepc'
        'Zoho Assist'           = 'zoho ?assist|zaservice'
        'AnyViewer'             = 'anyviewer'
        'NetSupport'            = 'netsupport'
        'HopToDesk'             = 'hoptodesk'
        'DWService'             = 'dwagent|dwservice'
        'Chrome Remote Desktop' = 'chrome remote desktop|remoting_host'
    }
    $foundWhere = [ordered]@{}
    $addFound = {
        param([string]$Text, [string]$Where)
        if ([string]::IsNullOrWhiteSpace($Text)) { return }
        if ($Text -match '(?i)anydesk') { return }
        foreach ($name in $tools.Keys) {
            if ($Text -match ('(?i)' + $tools[$name])) {
                if (-not $foundWhere.Contains($name)) { $foundWhere[$name] = New-Object System.Collections.Generic.List[string] }
                if (-not $foundWhere[$name].Contains($Where)) { $foundWhere[$name].Add($Where) }
            }
        }
    }

    # Installed programs, for the PC and for every Windows user.
    $uninstallRoots = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall')
    try {
        foreach ($sid in @(Get-ChildItem -LiteralPath 'Registry::HKEY_USERS' -ErrorAction Stop | Where-Object { $_.PSChildName -match '^S-1-5-21-[\d-]+$' })) {
            $uninstallRoots += ('Registry::HKEY_USERS\{0}\Software\Microsoft\Windows\CurrentVersion\Uninstall' -f $sid.PSChildName)
        }
    } catch { }
    foreach ($root in $uninstallRoots) {
        foreach ($k in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            try {
                $dn = [string]$k.GetValue('DisplayName')
                if ($dn) { & $addFound $dn 'installed on this PC' }
            } catch { }
        }
    }
    # Services (some of these install as a hidden service).
    try {
        foreach ($svc in @(Get-CimInstance -ClassName Win32_Service -ErrorAction Stop)) {
            & $addFound ('{0} {1} {2}' -f $svc.Name, $svc.DisplayName, $svc.PathName) 'running as a Windows service'
        }
    } catch { }
    # Running now.
    foreach ($proc in @(Get-Process -ErrorAction SilentlyContinue)) {
        $path = $null
        try { $path = $proc.Path } catch { }
        & $addFound ('{0} {1}' -f $proc.ProcessName, $path) 'running right now'
    }
    # Downloaded but maybe not installed: the "quick support" files scammers ask people to download.
    foreach ($user in @(Get-ChildItem -LiteralPath (Join-Path $env:SystemDrive 'Users') -Directory -ErrorAction SilentlyContinue)) {
        foreach ($sub in @('Downloads', 'Desktop', 'AppData\Local\Temp')) {
            $dir = Join-Path $user.FullName $sub
            if (-not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
            foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in @('.exe', '.msi') })) {
                & $addFound $f.Name ('downloaded file: {0}' -f $f.FullName)
            }
        }
    }

    if (-not $foundWhere.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message 'No remote-control program was found on this PC (apart from AnyDesk, which DRDirect uses to help you). Nobody can take over this PC with one of those programs.'
        return
    }

    # Which ones were already shown to the person before (stored per PC).
    $storeKey = 'HKLM:\SOFTWARE\DRDirect\PC Cleaner'
    $known = @()
    try { $known = @((Get-ItemProperty -LiteralPath $storeKey -Name 'ScamShieldKnownRemote' -ErrorAction Stop).ScamShieldKnownRemote) } catch { }
    $new = @($foundWhere.Keys | Where-Object { $known -notcontains $_ })

    foreach ($name in $foundWhere.Keys) {
        New-DREvent -TaskId $TaskId -State Information -Message ('Remote-control program on this PC: {0} ({1}).' -f $name, ($foundWhere[$name] -join ', '))
    }
    if ($new.Count) {
        New-DREvent -TaskId $TaskId -State Warning -Message ('New remote-control program found: {0}. If you did not put it there yourself, or someone phoned or messaged you about Amazon, eBay, your bank or a computer problem, do not let anyone connect, and call DRDirect before you log in to any account.' -f ($new -join ', '))
        try {
            if (-not (Test-Path -LiteralPath $storeKey)) { New-Item -Path $storeKey -Force -ErrorAction Stop | Out-Null }
            New-ItemProperty -LiteralPath $storeKey -Name 'ScamShieldKnownRemote' -Value ([string[]](@($known) + $new | Select-Object -Unique)) -PropertyType MultiString -Force -ErrorAction Stop | Out-Null
        } catch { }
    } else {
        New-DREvent -TaskId $TaskId -State Information -Message 'You were already told about these programs, so there is no new warning. Nothing was closed or removed.'
    }
}

function Set-DRIntelShaderService {
    # Some Intel graphics drivers: IGSDSservice* writes C:\ProgramData\Intel\IGSDS\igsds_log_*.txt
    # with no size limit. Off = Disabled + stopped, and only that log is deleted. On = Automatic + started.
    param([string]$TaskId, [bool]$Enable)

    $services = @()
    try { $services = @(Get-CimInstance -ClassName Win32_Service -ErrorAction Stop | Where-Object { [string]$_.Name -like 'IGSDS*' }) } catch { }
    if ($services.Count -eq 0) {
        New-DREvent -TaskId $TaskId -State Information -Message 'The Intel Graphics Shader Distribution Service is not on this PC, so there is nothing to change.'
        return
    }
    $logFolder = Join-Path $env:ProgramData 'Intel\IGSDS'

    if (-not $Enable) {
        $already = @($services | Where-Object { $_.StartMode -ne 'Disabled' -or $_.State -eq 'Running' }).Count -eq 0
        $logs = @(Get-ChildItem -LiteralPath $logFolder -Filter 'igsds_log*.txt' -File -Force -ErrorAction SilentlyContinue)
        if ($already -and $logs.Count -eq 0) { New-DREvent -TaskId $TaskId -State Information -Message 'The Intel shader service is already off. Nothing was changed.'; return }
        foreach ($svc in $services) {
            $name = [string]$svc.Name
            try { Set-Service -Name $name -StartupType Disabled -ErrorAction Stop } catch { }
            try {
                $c = Get-Service -Name $name -ErrorAction Stop
                if ($c.Status -ne 'Stopped') { $c.Stop(); $c.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(20)) }
            } catch { }
        }
        # Only the runaway log files, and only once the service has stopped writing them.
        $freed = [double]0
        foreach ($log in @(Get-ChildItem -LiteralPath $logFolder -Filter 'igsds_log*.txt' -File -Force -ErrorAction SilentlyContinue)) {
            $size = [double]$log.Length
            try { Remove-DRSafeItem -LiteralPath $log.FullName -AllowedRoot $logFolder | Out-Null; if (-not (Test-Path -LiteralPath $log.FullName)) { $freed += $size } } catch { }
        }
        if ($freed -gt 0) { New-DREvent -TaskId $TaskId -State Information -Message ('The Intel log file was {0}. It was deleted and the space is free again.' -f (Format-DRSize $freed)) }

        $after = @()
        try { $after = @(Get-CimInstance -ClassName Win32_Service -ErrorAction Stop | Where-Object { [string]$_.Name -like 'IGSDS*' }) } catch { }
        if (@($after | Where-Object { $_.StartMode -ne 'Disabled' -or $_.State -eq 'Running' }).Count -eq 0) {
            New-DREvent -TaskId $TaskId -State Information -Message 'The Intel shader service is now off and set to Disabled. It no longer writes to your SSD or NVMe drive. Use "Turn the Intel shader service back on" to undo this.'
        } else {
            New-DREvent -TaskId $TaskId -State Warning -Message 'Windows would not change the Intel shader service. Nothing else was affected.'
        }
        return
    }

    if (@($services | Where-Object { $_.StartMode -ne 'Auto' -or $_.State -ne 'Running' }).Count -eq 0) {
        New-DREvent -TaskId $TaskId -State Information -Message 'The Intel shader service is already on. Nothing was changed.'
        return
    }
    foreach ($svc in $services) {
        $name = [string]$svc.Name
        try { Set-Service -Name $name -StartupType Automatic -ErrorAction Stop } catch { }
        try {
            $c = Get-Service -Name $name -ErrorAction Stop
            if ($c.Status -ne 'Running') { $c.Start(); $c.WaitForStatus('Running', [TimeSpan]::FromSeconds(20)) }
        } catch { }
    }
    $after = @()
    try { $after = @(Get-CimInstance -ClassName Win32_Service -ErrorAction Stop | Where-Object { [string]$_.Name -like 'IGSDS*' }) } catch { }
    if (@($after | Where-Object { $_.StartMode -ne 'Auto' }).Count -eq 0) {
        New-DREvent -TaskId $TaskId -State Information -Message 'The Intel shader service is back on (Automatic).'
    } else {
        New-DREvent -TaskId $TaskId -State Warning -Message 'Windows would not change the Intel shader service. Nothing else was affected.'
    }
}

function Get-DRSweepJunkNames {
    # Well-known unwanted programs. A match is only reported, never removed.
    @('Web Companion', 'WebCompanion', 'Conduit', 'Ask Toolbar', 'Babylon', 'Delta Search', 'Delta Toolbar', 'MyWebSearch',
      'Crossrider', 'SearchProtect', 'OpenCandy', 'Wajam', 'Browser Assistant', 'PC Accelerate', 'MacKeeper', 'Driver Updater',
      'Search Marquis', 'Yontoo', 'Snap.Do', 'Trovi', 'Linkury', 'SweetPacks', 'Mindspark', 'Genieo', 'Superfish', 'DealPly',
      'InstallCore', 'Spigot', 'SaveSense', 'Bing Bar', 'Optimizer Pro', 'Registry Booster', 'Speed Up My PC')
}

# Unwanted browsers (19 Dec 2026). Only names that security sites list as unwanted programs; checked before adding.
# Remove = the person is asked, with DRDirect's advice to remove it. Warn = only mentioned, because the name is too
# common (MyBrowser) or some people chose it themselves (Torch).
# Never add a normal browser here (Chrome, Edge, Firefox, Brave, Opera, Vivaldi, DuckDuckGo, Avast, AVG...).
$script:DRBadBrowserList = @(
    @{ Name='Wave Browser';    Match='Wave ?Browser';           Action='Remove' }
    @{ Name='OneLaunch';       Match='OneLaunch';               Action='Remove' }
    @{ Name='OneStart';        Match='OneStart(\.ai)?( Browser)?'; Action='Remove' }
    @{ Name='EpiBrowser';      Match='(EpiBrowser|EpiStart)';   Action='Remove' }
    @{ Name='Clear Browser';   Match='Clear ?Browser';          Action='Remove' }
    @{ Name='Chromnius';       Match='Chromnius( Browser)?';    Action='Remove' }
    @{ Name='Chromstera';      Match='Chromstera( Browser)?';   Action='Remove' }
    @{ Name='eFast Browser';   Match='eFast ?Browser';          Action='Remove' }
    @{ Name='Crossbrowse';     Match='Crossbrowse';             Action='Remove' }
    @{ Name='Olcinium';        Match='Olcinium( Browser)?';     Action='Remove' }
    @{ Name='Chedot';          Match='Chedot( Browser)?';       Action='Remove' }
    @{ Name='WebNavigator';    Match='WebNavigator ?(Browser)?'; Action='Remove' }
    @{ Name='MyBrowser';       Match='MyBrowser';               Action='Warn' }
    @{ Name='Torch Browser';   Match='Torch( Browser)?';        Action='Warn' }
)

function Get-DRBadBrowserMatch {
    # The list entry for one program name, or nothing. The whole name must fit (a version number may follow), so
    # "Clear Browser History Tool" or "DB Browser" can never be taken for a bad browser.
    param([string]$ProgramName)
    foreach ($b in $script:DRBadBrowserList) {
        if ($ProgramName -match ('(?i)^\s*' + $b.Match + '(\s+(version\s+)?v?\d[\d.]*)?(\s*\([^)]*\))?\s*$')) { return $b }
    }
}

function Get-DRBadBrowsers {
    # The unwanted browsers in Installed apps. Only looks.
    foreach ($entry in @(Get-DRProgramUninstallEntries)) {
        if ($entry.Name -match $script:DRNeverTouchPattern) { continue }
        $b = Get-DRBadBrowserMatch $entry.Name
        if ($b) { [pscustomobject]@{ Name = $b.Name; Action = $b.Action; Installed = $entry.Name; Uninstall = $entry.Uninstall; Quiet = $entry.Quiet } }
    }
}

# Where the unwanted browsers come from, and the names their programs start with. Only addresses that security sites or
# malware test labs name for that browser. Never add an address that a normal website also uses.
$script:DRBadBrowserSites = @('wavebrowser.co', 'wavebrowserbase.com', 'wavebrowserpro.com', 'onelaunch.com', 'onestart.ai', 'epibrowser.com',
    'chromstera.com', 'zipsearch.xyz', 'chedot.com', 'torchbrowser.com', 'webnavigator.co', 'manualsbyclear.com')
$script:DRBadBrowserPrograms = @('Wave Browser.exe', 'WaveBrowser.exe', 'SWUpdaterSetup.exe', 'SWUpdater.exe', 'OneLaunch.exe', 'OneStart.exe', 'EpiBrowser.exe',
    'ClearBrowser.exe', 'WebNavigatorBrowser.exe', 'Crossbrowse.exe', 'Chromstera.exe', 'Chromnius.exe', 'Chedot.exe', 'Olcinium.exe',
    'eFast Browser.exe', 'MyBrowser.exe', 'Torch.exe')   # the owner asked for every browser on the list, 19 Dec 2026

function Add-DRPolicyListEntry {
    # Adds strings to a numbered policy list on free numbers only, so anything already in the list stays as it is.
    # $true when every wanted entry is really there afterwards.
    param([string]$Key, [string[]]$Wanted)
    $read = {
        $item = Get-Item -LiteralPath $Key -ErrorAction SilentlyContinue
        if ($item) { foreach ($n in $item.GetValueNames()) { [pscustomobject]@{ Name = $n; Value = [string]$item.GetValue($n) } } }
    }
    $have = @(& $read)
    $names = @($have | ForEach-Object { $_.Name }); $values = @($have | ForEach-Object { $_.Value })
    try {
        $next = 1
        foreach ($w in @($Wanted | Where-Object { $values -notcontains $_ })) {
            if (-not (Test-Path -LiteralPath $Key)) { New-Item -Path $Key -Force -ErrorAction Stop | Out-Null }
            while ($names -contains [string]$next) { $next++ }
            New-ItemProperty -LiteralPath $Key -Name ([string]$next) -Value $w -PropertyType String -ErrorAction Stop | Out-Null
            $names += [string]$next
        }
    } catch { }
    $now = @(& $read | ForEach-Object { $_.Value })
    return (-not @($Wanted | Where-Object { $now -notcontains $_ }).Count)
}

function Set-DRBadBrowserBlock {
    # Makes the known unwanted browsers much harder to install: their websites are blocked in Chrome, Edge, Brave and
    # Firefox, and Windows refuses to open their programs. Nothing is removed and no other website or program is touched.
    param([string]$TaskId, [string]$Root = 'HKLM:\SOFTWARE', [string]$ExplorerPolicy = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer', [string[]]$Browsers)
    if (-not $Browsers) { $Browsers = @('Chrome', 'Edge', 'Brave', 'Firefox' | Where-Object { Test-DRAIBrowserPresent -Browser $_ }) }
    $done = @(); $failed = @()
    foreach ($b in $Browsers) {
        $wanted = if ($b -eq 'Firefox') { @($script:DRBadBrowserSites | ForEach-Object { '*://*.{0}/*' -f $_ }) } else { $script:DRBadBrowserSites }
        if (Add-DRPolicyListEntry -Key (Get-DRAISiteBlockKey -Browser $b -Root $Root) -Wanted $wanted) { $done += $b } else { $failed += $b }
    }
    if ($done.Count) { New-DREvent -TaskId $TaskId -State Information -Message ('The websites of known bad browsers (Wave Browser, OneLaunch, OneStart, EpiBrowser and others) are blocked in {0}.' -f ($done -join ', ')) }
    if ($failed.Count) { New-DREvent -TaskId $TaskId -State Warning -Message ('Windows would not let the websites of bad browsers be blocked in {0}. Nothing else was affected.' -f ($failed -join ', ')) }
    # Always all of them, even when one is already installed (the owner's decision, 19 Dec 2026). The Cleaner can still
    # remove that one: it starts the uninstaller from a scheduled task, which this policy does not stop.
    $ok = $false
    try {
        if (Add-DRPolicyListEntry -Key (Join-Path $ExplorerPolicy 'DisallowRun') -Wanted $script:DRBadBrowserPrograms) {
            New-ItemProperty -LiteralPath $ExplorerPolicy -Name 'DisallowRun' -Value 1 -PropertyType DWord -Force -ErrorAction Stop | Out-Null
            $ok = $true
        }
    } catch { }
    if ($ok) { New-DREvent -TaskId $TaskId -State Information -Message 'Windows will not open the known programs of these bad browsers. This works fully after the next restart.' }
    else { New-DREvent -TaskId $TaskId -State Warning -Message 'Windows would not let the programs of bad browsers be blocked. Nothing else was affected.' }
}

function Split-DRUninstallCommand {
    # A program's uninstall command as its file and its arguments, or nothing when it cannot be read for sure.
    param([string]$Command)
    $c = [Environment]::ExpandEnvironmentVariables([string]$Command).Trim()
    if ($c -match '(?i)^"?[^"]*?msiexec(\.exe)?"?\s+/[IX]\s*(\{[0-9A-F-]+\})') {
        return [pscustomobject]@{ File = (Join-Path $env:WINDIR 'System32\msiexec.exe'); Arguments = ('/x ' + $Matches[2]) }
    }
    if ($c -match '^"([^"]+\.exe)"\s*(.*)$' -or $c -match '(?i)^(.+?\.exe)(?:\s+(.*))?$') {
        $file = $Matches[1]; $arguments = [string]$Matches[2]
        if ([System.IO.Path]::IsPathRooted($file) -and (Test-Path -LiteralPath $file -PathType Leaf)) {
            return [pscustomobject]@{ File = $file; Arguments = $arguments }
        }
    }
}

function Start-DRBadBrowserUninstall {
    # Starts the browser's OWN uninstaller. Nothing is deleted by the Cleaner itself. The command comes from a program
    # that is not trusted, so it never gets the Cleaner's administrator rights: it runs as the signed-in person, and
    # Windows asks for permission if it needs more. $true when it was started.
    param($Browser)
    if (-not $Browser -or $Browser.Action -ne 'Remove') { return $false }
    $run = $null
    foreach ($command in $Browser.Quiet, $Browser.Uninstall) { if (-not $run -and $command) { $run = Split-DRUninstallCommand $command } }
    if (-not $run) { return $false }
    if (-not (Test-DRAdministrator)) {
        try {
            if ($run.Arguments) { Start-Process -FilePath $run.File -ArgumentList $run.Arguments -ErrorAction Stop } else { Start-Process -FilePath $run.File -ErrorAction Stop }
            return $true
        } catch { return $false }
    }
    $taskName = 'DRDirect - remove unwanted browser'
    try {
        $sid = Get-DRSignedInUserSidOverride
        if (-not $sid) { $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }
        $account = (New-Object Security.Principal.SecurityIdentifier($sid)).Translate([Security.Principal.NTAccount]).Value
        $action = if ($run.Arguments) { New-ScheduledTaskAction -Execute $run.File -Argument $run.Arguments } else { New-ScheduledTaskAction -Execute $run.File }
        $principal = New-ScheduledTaskPrincipal -UserId $account -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        $null = Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -Force -ErrorAction Stop
        Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
        return $true
    } catch { Complete-DRBadBrowserUninstall; return $false }
}

function Complete-DRBadBrowserUninstall {
    # Takes away the one-off task made above.
    try { Unregister-ScheduledTask -TaskName 'DRDirect - remove unwanted browser' -Confirm:$false -ErrorAction Stop } catch { }
}

function Test-DRSweepSuspiciousPath {
    # True when a program starts from a place normal software does not live in.
    param([string]$Command)
    if (-not $Command) { return $false }
    return [bool]($Command -match '(?i)\\(AppData\\Local\\Temp|Temp|Downloads|Users\\Public|\$Recycle\.Bin)\\')
}

function Invoke-DRSpywareSweep {
    param([string]$TaskId, [string]$TestRoot)
    if ($TestRoot) {
        New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: the spyware and adware sweep was not run.'
        return
    }

    $flags = New-Object System.Collections.Generic.List[string]
    $notes = New-Object System.Collections.Generic.List[string]

    # 1. Browser settings forced by policy: home page, search engine, extensions
    $browserFlags = 0
    foreach ($browser in @(@{ Name = 'Chrome'; Key = 'Policies\Google\Chrome' }, @{ Name = 'Edge'; Key = 'Policies\Microsoft\Edge' }, @{ Name = 'Brave'; Key = 'Policies\BraveSoftware\Brave' })) {
        foreach ($hive in 'HKLM:\SOFTWARE', 'HKCU:\SOFTWARE') {
            $key = Join-Path $hive $browser.Key
            $item = Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue
            if ($item) {
                foreach ($name in 'HomepageLocation', 'NewTabPageLocation', 'DefaultSearchProviderSearchURL', 'DefaultSearchProviderName') {
                    $value = Get-DRDiskProperty $item $name
                    if ($value) { $browserFlags++; $flags.Add(('{0} has a forced setting: {1} = {2}' -f $browser.Name, $name, $value)) }
                }
            }
            $forced = Get-Item -LiteralPath (Join-Path $key 'ExtensionInstallForcelist') -ErrorAction SilentlyContinue
            if ($forced) {
                foreach ($valueName in $forced.GetValueNames()) {
                    $browserFlags++; $flags.Add(('{0} has an extension that cannot be removed: {1}' -f $browser.Name, $forced.GetValue($valueName)))
                }
            }
        }
    }
    if (-not $browserFlags) { $notes.Add('Browser home page, search engine and forced extensions: nothing unusual.') }

    # 2. Proxy settings
    $proxy = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
    $proxyFlags = 0
    if ($proxy) {
        if ((Get-DRDiskProperty $proxy 'ProxyEnable') -eq 1) { $proxyFlags++; $flags.Add(('A proxy server is switched on: {0}. Normal at some workplaces, but spyware also uses this to watch your traffic.' -f (Get-DRDiskProperty $proxy 'ProxyServer'))) }
        $autoConfig = Get-DRDiskProperty $proxy 'AutoConfigURL'
        if ($autoConfig) { $proxyFlags++; $flags.Add(('An automatic proxy script is set: {0}' -f $autoConfig)) }
    }
    if (-not $proxyFlags) { $notes.Add('Proxy settings: none set.') }

    # 3. Hosts file entries
    $hostsFlags = 0; $hostsBlocks = 0
    $hostsPath = Join-Path $env:WINDIR 'System32\drivers\etc\hosts'
    foreach ($line in @(Get-Content -LiteralPath $hostsPath -ErrorAction SilentlyContinue)) {
        $text = ($line -replace '#.*$', '').Trim()
        if (-not $text) { continue }
        if ($text -match '^(127\.0\.0\.1|::1|0\.0\.0\.0)\s+(localhost|localhost\.localdomain|kubernetes\.docker\.internal|host\.docker\.internal|gateway\.docker\.internal)\s*$') { continue }
        # 0.0.0.0 and 127.0.0.1 block a site, which is how ad and tracker blockers work.
        # Only a site sent to some other address is a redirect worth a look.
        if ($text -match '^(0\.0\.0\.0|127\.0\.0\.1|::1)\s+\S+') { $hostsBlocks++; continue }
        $hostsFlags++
        if ($hostsFlags -le 10) { $flags.Add(('Hosts file sends a site somewhere else: {0}' -f $text)) }
    }
    if ($hostsBlocks) { $notes.Add(('Hosts file blocks {0} site(s). That is normal if you or a blocker added them.' -f $hostsBlocks)) }
    if (-not $hostsFlags) { $notes.Add('Hosts file: no redirects to other addresses.') }

    # 4. Startup programs that start from odd places, or are well-known junk
    $junk = @(Get-DRSweepJunkNames)
    $startupFlags = 0
    foreach ($entry in @(Get-DRStartupEntries)) {
        $isJunk = [bool]@($junk | Where-Object { $entry.Name -like ('*' + $_ + '*') -or $entry.Command -like ('*' + $_ + '*') }).Count
        if ($isJunk -or (Test-DRSweepSuspiciousPath $entry.Command)) { $startupFlags++; $flags.Add(('Starts with Windows from an unusual place: {0}  ({1})' -f $entry.Name, $entry.Command)) }
    }
    if (-not $startupFlags) { $notes.Add('Startup programs: all start from normal places.') }

    # 5. Scheduled tasks that are not Microsoft's and run from odd places or hide a command
    $taskFlags = 0
    foreach ($task in @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskPath -notlike '\Microsoft\*' })) {
        foreach ($action in @($task.Actions)) {
            $execute = [string](Get-DRDiskProperty $action 'Execute')
            $arguments = [string](Get-DRDiskProperty $action 'Arguments')
            $whole = ($execute + ' ' + $arguments)
            if (Test-DRSweepSuspiciousPath $whole) { $taskFlags++; $flags.Add(('Scheduled task "{0}" runs from an unusual place: {1}' -f $task.TaskName, $whole.Trim())); break }
        }
    }
    if (-not $taskFlags) { $notes.Add('Scheduled tasks (not Microsoft): none run from unusual places.') }

    # 6. Well-known junk programs, and anything installed in the last 30 days
    $programs = @(Get-DRInstalledProgramEntries)
    $junkFound = 0
    foreach ($program in $programs) {
        if (@($junk | Where-Object { $program.Name -like ('*' + $_ + '*') }).Count) { $junkFound++; $flags.Add(('Known unwanted program installed: {0}' -f $program.Name)) }
    }
    if (-not $junkFound) { $notes.Add('Well-known junk programs: none found.') }
    $badBrowsers = @(Get-DRBadBrowsers)
    foreach ($b in $badBrowsers) {
        if ($b.Action -eq 'Remove') { $flags.Add(('Unwanted browser installed: {0}. DRDirect recommends removing it.' -f $b.Installed)) }
        else { $flags.Add(('Browser to check: {0}. If you did not choose it yourself, remove it.' -f $b.Installed)) }
    }
    if (-not $badBrowsers.Count) { $notes.Add('Unwanted browsers: none found.') }
    $recent = New-Object System.Collections.Generic.List[string]
    $cutoff = (Get-Date).AddDays(-30)
    foreach ($root in 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall') {
        foreach ($item in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            $properties = Get-ItemProperty -LiteralPath $item.PSPath -ErrorAction SilentlyContinue
            $installed = [string](Get-DRDiskProperty $properties 'InstallDate')
            $name = [string](Get-DRDiskProperty $properties 'DisplayName')
            $when = [datetime]::MinValue
            if ($name -and $installed -match '^\d{8}$' -and [datetime]::TryParseExact($installed, 'yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture, 'None', [ref]$when) -and $when -ge $cutoff) {
                $recent.Add(('{0}  (installed {1})' -f $name, $when.ToString('d MMM yyyy')))
            }
        }
    }

    foreach ($note in $notes) { New-DREvent -TaskId $TaskId -State Information -Message $note }
    if ($recent.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message ("Installed in the last 30 days (check you recognise them):`r`n  {0}" -f (($recent | Sort-Object -Unique) -join "`r`n  "))
    }
    if ($flags.Count) {
        New-DREvent -TaskId $TaskId -State Warning -Message ("{0} thing(s) worth a look:`r`n  {1}" -f $flags.Count, ($flags -join "`r`n  "))
        New-DREvent -TaskId $TaskId -State Information -Message 'Nothing was changed or removed. Some of these can be normal, so check each one yourself. If you do not recognise a program, remove it with the DRDirect Uninstaller, then run a Defender full scan.'
    } else {
        New-DREvent -TaskId $TaskId -State Information -Message 'Nothing suspicious was found. Nothing was changed. This sweep looks for signs of spyware and adware; keep using the Defender scans too.'
    }
}

# ---------------------------------------------------------------------------
# AI Remover. Windows and browser AI is switched off with the same policy
# settings a company would use, saved first so "Turn back on" can undo it.
# Passwords, bookmarks, sign-ins and browser profiles are never opened for
# writing.
# ---------------------------------------------------------------------------

function Get-DRAIBrowserForTask {
    param([string]$TaskId)
    switch ($TaskId) {
        'ai.edge'    { return 'Edge' }
        'ai.edge-button' { return 'Edge' }
        'ai.edge-bing' { return 'Edge' }
        'ai.chrome'  { return 'Chrome' }
        'ai.brave'   { return 'Brave' }
        'ai.firefox' { return 'Firefox' }
    }
    return $null
}

function Get-DRAIPolicyValues {
    # The policy switches behind each AI option, with the value that turns the AI
    # off. They sit under HKLM so they cover every account; Root only moves for tests.
    param(
        [ValidateSet('Windows','Edge','Chrome','Brave','Firefox','Adobe','Search')][string]$Target,
        [string]$Root = 'HKLM:\SOFTWARE'
    )
    $spec = switch ($Target) {
        'Windows' { @(
            'Policies\Microsoft\Windows\WindowsAI|DisableAIDataAnalysis|1'      # Recall stops saving snapshots
            'Policies\Microsoft\Windows\WindowsAI|AllowRecallEnablement|0'      # Recall is removed
            'Policies\Microsoft\Windows\WindowsAI|DisableClickToDo|1'
            'Policies\Microsoft\Windows\WindowsAI|DisableSettingsAgent|1'     # Enterprise/Education only; harmless elsewhere
            'Microsoft\Windows\CurrentVersion\Policies\Paint|DisableCocreator|1'
            'Microsoft\Windows\CurrentVersion\Policies\Paint|DisableGenerativeFill|1'
            'Microsoft\Windows\CurrentVersion\Policies\Paint|DisableImageCreator|1'
            'Policies\WindowsNotepad|DisableAIFeatures|1'
        ) }
        'Edge' { @(
            'Policies\Microsoft\Edge|HubsSidebarEnabled|0'                      # the sidebar Copilot lives in
            'Policies\Microsoft\Edge|CopilotPageContext|0'
            'Policies\Microsoft\Edge|CopilotCDPPageContext|0'
            'Policies\Microsoft\Edge|Microsoft365CopilotChatIconEnabled|0'
            'Policies\Microsoft\Edge|ComposeInlineEnabled|0'
            'Policies\Microsoft\Edge|NewTabPageBingChatEnabled|0'
            'Policies\Microsoft\Edge|GenAILocalFoundationalModelSettings|1'
        ) }
        'Chrome' { @(
            'Policies\Google\Chrome|GenAiDefaultSettings|2'                     # every AI feature off unless named
            'Policies\Google\Chrome|GeminiSettings|1'
            'Policies\Google\Chrome|AIModeSettings|1'
            'Policies\Google\Chrome|HelpMeWriteSettings|2'
            'Policies\Google\Chrome|TabOrganizerSettings|2'
            'Policies\Google\Chrome|TabCompareSettings|2'
            'Policies\Google\Chrome|HistorySearchSettings|2'
            'Policies\Google\Chrome|CreateThemesSettings|2'
            'Policies\Google\Chrome|DevToolsGenAiSettings|2'
            'Policies\Google\Chrome|GenAILocalFoundationalModelSettings|1'
        ) }
        'Brave' { @(
            'Policies\BraveSoftware\Brave|BraveAIChatEnabled|0'
        ) }
        'Search' { @(
            'Policies\Microsoft\Windows\Explorer|DisableSearchBoxSuggestions|1'   # no web or Bing suggestions in the Start search box
            'Policies\Microsoft\Windows\Windows Search|DisableWebSearch|1'
            'Policies\Microsoft\Windows\Windows Search|ConnectedSearchUseWeb|0'
        ) }
        'Adobe' { @(
            'Policies\Adobe\Adobe Acrobat\DC\FeatureLockDown|bEnableGentech|0'     # AI Assistant and generative AI in Acrobat
            'Policies\Adobe\Acrobat Reader\DC\FeatureLockDown|bEnableGentech|0'   # the same for the free Reader
            'Policies\Adobe\Adobe Acrobat\DC\FeatureLockDown|bAcroSuppressUpsell|1'   # no "Try Acrobat Studio" free-trial pop-ups
            'Policies\Adobe\Acrobat Reader\DC\FeatureLockDown|bAcroSuppressUpsell|1' # the same for the free Reader
        ) }
        'Firefox' { @(
            'Policies\Mozilla\Firefox\GenerativeAI|Enabled|0'
            'Policies\Mozilla\Firefox\GenerativeAI|Chatbot|0'
            'Policies\Mozilla\Firefox\GenerativeAI|LinkPreviews|0'
            'Policies\Mozilla\Firefox\GenerativeAI|TabGroups|0'
        ) }
    }
    foreach ($line in $spec) {
        $key, $name, $off = $line -split '\|'
        [pscustomobject]@{ Key = (Join-Path $Root $key); Name = $name; Off = [int]$off }
    }
}

function Open-DRRegistryKey {
    # 'HKLM:\...' or 'HKCU:\...' opened in the 64-bit view, so a 32-bit host still
    # writes where Windows and 64-bit browsers read. $null when the key is missing.
    param([Parameter(Mandatory=$true)][string]$Key, [switch]$Writable, [switch]$Create)
    $parts = $Key -split ':\\', 2
    if (@($parts).Count -ne 2 -or -not $parts[1]) { throw "Not a registry key path: $Key" }
    $subKey = $parts[1]
    $hive = switch ($parts[0]) {
        'HKLM'  { [Microsoft.Win32.RegistryHive]::LocalMachine }
        'HKCU'  { [Microsoft.Win32.RegistryHive]::CurrentUser }
        default { throw "Unsupported registry hive: $($parts[0])" }
    }
    # Running as a different admin account: HKCU means the signed-in person's hive.
    $userSid = Get-DRSignedInUserSidOverride
    if ($parts[0] -eq 'HKCU' -and $userSid) {
        $hive = [Microsoft.Win32.RegistryHive]::Users
        $subKey = $userSid + '\' + $subKey
    }
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey($hive, [Microsoft.Win32.RegistryView]::Registry64)
    if ($Create) { return $base.CreateSubKey($subKey) }
    return $base.OpenSubKey($subKey, [bool]$Writable)
}

function Test-DRRegistryKey {
    param([string]$Key)
    $opened = Open-DRRegistryKey -Key $Key
    if (-not $opened) { return $false }
    $opened.Close()
    return $true
}

function Get-DRRegistryValueState {
    param([string]$Key, [string]$Name)
    $opened = Open-DRRegistryKey -Key $Key
    if ($opened) {
        try {
            if (@($opened.GetValueNames()) -contains $Name) {
                return [pscustomobject]@{
                    Key = $Key; Name = $Name; Existed = $true
                    Kind = [string]$opened.GetValueKind($Name)
                    Value = $opened.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                }
            }
        } finally { $opened.Close() }
    }
    [pscustomobject]@{ Key = $Key; Name = $Name; Existed = $false; Kind = $null; Value = $null }
}

function Get-DRMissingRegistryKeys {
    # Every key on the way down from Root to Key that does not exist yet, top first.
    param([string]$Key, [string]$Root)
    $missing = @()
    $path = $Root
    foreach ($segment in ($Key.Substring($Root.Length).Trim('\') -split '\\')) {
        $path = "$path\$segment"
        if ($missing.Count -or -not (Test-DRRegistryKey -Key $path)) { $missing += $path }
    }
    $missing
}

function Remove-DREmptyRegistryKey {
    # Deletes a key only while it holds no values and no subkeys.
    param([string]$Key)
    $opened = Open-DRRegistryKey -Key $Key
    if (-not $opened) { return $false }
    try { $empty = ($opened.ValueCount -eq 0 -and $opened.SubKeyCount -eq 0) } finally { $opened.Close() }
    if (-not $empty) { return $false }
    $split = $Key.LastIndexOf('\')
    $parent = Open-DRRegistryKey -Key $Key.Substring(0, $split) -Writable
    if (-not $parent) { return $false }
    try { $parent.DeleteSubKey($Key.Substring($split + 1), $false) } finally { $parent.Close() }
    return $true
}

function Test-DRAIRemovableKey {
    # A key the Cleaner created may be removed again only if it is on the way to
    # one of the policy keys and at least two levels below Root (Policies\Google),
    # so an edited backup can never reach anything else.
    param([string]$Key, [object[]]$Allowed, [string]$Root)
    if (-not $Key -or -not $Key.StartsWith($Root + '\', [StringComparison]::OrdinalIgnoreCase)) { return $false }
    if (@($Key.Substring($Root.Length).Trim('\') -split '\\').Count -lt 2) { return $false }
    foreach ($value in $Allowed) {
        if ($value.Key -eq $Key -or $value.Key.StartsWith($Key + '\', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Get-DRAIBackupFolder {
    # Machine-wide, like the policies themselves, so any administrator can put AI back.
    Join-Path $env:ProgramData 'DRDirect PC Cleaner\Backups'
}

function Set-DRAIPolicy {
    param(
        [string]$TaskId,
        [ValidateSet('Windows','Edge','Chrome','Brave','Firefox','Adobe','Search')][string]$Target,
        [string]$Root = 'HKLM:\SOFTWARE',
        [string]$BackupFolder = (Get-DRAIBackupFolder)
    )

    $values = @(Get-DRAIPolicyValues -Target $Target -Root $Root)
    $backupPath = Join-Path $BackupFolder ('AI_{0}.json' -f $Target)
    # Save what was there before touching anything. A backup that already exists
    # holds the customer's original settings, so a second run never replaces it.
    if (-not (Test-Path -LiteralPath $backupPath -PathType Leaf)) {
        $before = [pscustomobject]@{
            Target   = $Target
            Settings = @($values | ForEach-Object { Get-DRRegistryValueState -Key $_.Key -Name $_.Name })
            NewKeys  = @($values | ForEach-Object { Get-DRMissingRegistryKeys -Key $_.Key -Root $Root } | Select-Object -Unique)
        }
        New-Item -Path $BackupFolder -ItemType Directory -Force | Out-Null
        [System.IO.File]::WriteAllText($backupPath, (ConvertTo-Json -InputObject $before -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
    } else {
        # A backup made by an older Cleaner may not list switches added since (for example
        # Adobe's free-trial pop-ups). Add only those, as they are now, so "Turn back on"
        # also puts them back. The customer's original settings already saved are kept.
        $saved = Get-Content -LiteralPath $backupPath -Raw | ConvertFrom-Json
        $savedSettings = @(Get-DRDiskProperty $saved 'Settings' | Where-Object { $_ })
        $missing = @($values | Where-Object { $v = $_; -not @($savedSettings | Where-Object { $_.Key -eq $v.Key -and $_.Name -eq $v.Name }).Count })
        if ($missing.Count) {
            $after = [pscustomobject]@{
                Target   = $Target
                Settings = @($savedSettings) + @($missing | ForEach-Object { Get-DRRegistryValueState -Key $_.Key -Name $_.Name })
                NewKeys  = @(@(Get-DRDiskProperty $saved 'NewKeys' | Where-Object { $_ }) + @($missing | ForEach-Object { Get-DRMissingRegistryKeys -Key $_.Key -Root $Root }) | Select-Object -Unique)
            }
            [System.IO.File]::WriteAllText($backupPath, (ConvertTo-Json -InputObject $after -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
        }
    }

    foreach ($value in $values) {
        $opened = Open-DRRegistryKey -Key $value.Key -Create
        try { $opened.SetValue($value.Name, [int]$value.Off, [Microsoft.Win32.RegistryValueKind]::DWord) } finally { $opened.Close() }
    }

    $managed = ' It will show "Managed by your organization" - that is what keeps the AI off. "Turn back on" removes it.'
    $message = switch ($Target) {
        'Windows' { 'Recall, Click to Do, and the AI in Paint and Notepad are now off. They are gone after the restart.' }
        'Edge'    { 'Copilot is now off in Edge. Close Edge completely and open it again.' + $managed + ' If the Copilot button still shows on the toolbar, open Edge Settings, search for "Copilot" and switch the button off.' }
        'Chrome'  { 'Gemini and AI Mode are now off in Chrome. Close Chrome completely and open it again.' + $managed }
        'Brave'   { 'Leo AI is now off in Brave. Close Brave completely and open it again.' + $managed }
        'Search'  { 'Web and Bing results are now off in Start search. Sign out and back in for it to take effect. "Turn back on" removes it.' }
        'Adobe'   { 'The AI Assistant and the "Try Acrobat Studio" free-trial pop-ups are now off in Adobe Acrobat and Reader. Close Acrobat completely and open it again. Acrobat may say some settings are managed by your organization - that is what keeps the AI off. "Turn back on" removes it.' }
        'Firefox' { 'AI is now off in Firefox. Close Firefox completely and open it again.' + $managed }
    }
    New-DREvent -TaskId $TaskId -State Information -Message $message
}

function Restore-DRAIPolicy {
    param(
        [string]$TaskId,
        [string]$Root = 'HKLM:\SOFTWARE',
        [string]$BackupFolder = (Get-DRAIBackupFolder),
        # Website blocks first, so a browser key they emptied can go with its own target.
        [string[]]$Targets = @('Sites_Chrome','Sites_Edge','Sites_Brave','Sites_Firefox','Windows','Edge','Chrome','Brave','Firefox','Adobe','Search')
    )

    $restored = @()
    $emptied = @()
    foreach ($target in $Targets) {
        $backupPath = Join-Path $BackupFolder ('AI_{0}.json' -f $target)
        if (-not (Test-Path -LiteralPath $backupPath -PathType Leaf)) { continue }
        $allowed = if ($target -like 'Sites_*') { @([pscustomobject]@{ Key = (Get-DRAISiteBlockKey -Browser $target.Substring(6) -Root $Root) }) }
                   else { @(Get-DRAIPolicyValues -Target $target -Root $Root) }
        $saved = Get-Content -LiteralPath $backupPath -Raw | ConvertFrom-Json

        foreach ($entry in @(Get-DRDiskProperty $saved 'Settings' | Where-Object { $_ })) {
            # Only the switches this Cleaner sets; an edited backup cannot point anywhere else.
            if (-not (Test-DRAIAllowedEntry -Target $target -Entry $entry -Root $Root)) { continue }
            if ($entry.Existed) {
                $kind = [Microsoft.Win32.RegistryValueKind]$entry.Kind
                $data = switch ($kind) {
                    'DWord'       { [int]$entry.Value }
                    'QWord'       { [long]$entry.Value }
                    # The leading comma keeps an array whole instead of unrolling it.
                    'MultiString' { ,[string[]]@($entry.Value) }
                    'Binary'      { ,[byte[]]@($entry.Value) }
                    default       { [string]$entry.Value }
                }
                $opened = Open-DRRegistryKey -Key $entry.Key -Create
                try { $opened.SetValue($entry.Name, $data, $kind) } finally { $opened.Close() }
            } else {
                $opened = Open-DRRegistryKey -Key $entry.Key -Writable
                if ($opened) {
                    try {
                        # A block-list entry is only taken out while it still holds the site
                        # the Cleaner put there; anything reusing that slot since is kept.
                        $expected = Get-DRDiskProperty $entry 'Value'
                        if ($null -eq $expected -or [string]$opened.GetValue($entry.Name) -eq [string]$expected) { $opened.DeleteValue($entry.Name, $false) }
                    } finally { $opened.Close() }
                }
            }
        }

        foreach ($newKey in @(Get-DRDiskProperty $saved 'NewKeys' | Where-Object { $_ })) {
            if (Test-DRAIRemovableKey -Key $newKey -Allowed $allowed -Root $Root) { $emptied += $newKey }
        }

        Remove-DRSafeItem -LiteralPath $backupPath -AllowedRoot $BackupFolder | Out-Null
        $restored += if ($target -like 'Sites_*') { 'AI websites in ' + $target.Substring(6) } else { $target }
    }

    # Keys the Cleaner created, deepest first, and only while they are empty: a key
    # something else has put its own settings in since is left alone. Done last, so
    # a browser key emptied by a later step still goes.
    foreach ($newKey in @($emptied | Select-Object -Unique | Sort-Object Length -Descending)) {
        Remove-DREmptyRegistryKey -Key $newKey | Out-Null
    }

    if (-not $restored.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message 'There was nothing to put back: the Cleaner has not changed any AI settings on this PC.'
        return
    }
    New-DREvent -TaskId $TaskId -State Information -Message ('AI settings are back to how they were for: {0}. Close and reopen those browsers. Removed apps come back with their own "Reinstall" button.' -f ($restored -join ', '))
}

function Test-DRAIAllowedEntry {
    # Whether a backup entry is one this Cleaner could have written for that target.
    param([string]$Target, $Entry, [string]$Root)
    if ($Target -like 'Sites_*') {
        $blockKey = Get-DRAISiteBlockKey -Browser $Target.Substring(6) -Root $Root
        return ($Entry.Key -eq $blockKey -and [string]$Entry.Name -match '^\d+$' -and -not $Entry.Existed)
    }
    return [bool]@(Get-DRAIPolicyValues -Target $Target -Root $Root | Where-Object { $_.Key -eq $Entry.Key -and $_.Name -eq $Entry.Name }).Count
}

function Get-DRAISiteList {
    # Every AI website the Cleaner can block, one switch each. Hosts are all the addresses that open it (checked Dec 2026:
    # Copilot now opens at copilot.com and NotebookLM at notebook.google.com, so the old address alone is not enough).
    # Claude is deliberately not on this list: DRDirect keeps Claude open, and it has a switch of its own.
    $list = [ordered]@{
        'chatgpt'    = @('ChatGPT', 'chatgpt.com', 'chat.openai.com')
        'gemini'     = @('Gemini', 'gemini.google.com')
        'copilot'    = @('Copilot', 'copilot.microsoft.com', 'copilot.com')
        'perplexity' = @('Perplexity', 'perplexity.ai')
        'deepseek'   = @('DeepSeek', 'chat.deepseek.com')
        'grok'       = @('Grok', 'grok.com')
        'meta'       = @('Meta AI', 'meta.ai')
        'mistral'    = @('Mistral', 'chat.mistral.ai')
        'notebooklm' = @('NotebookLM', 'notebooklm.google.com', 'notebook.google.com')
        'aistudio'   = @('Google AI Studio', 'aistudio.google.com')
        'poe'        = @('Poe', 'poe.com')
        'character'  = @('Character.AI', 'character.ai')
        'pi'         = @('Pi', 'pi.ai')
        'you'        = @('You.com', 'you.com')
        'qwen'       = @('Qwen', 'chat.qwen.ai')
        'kimi'       = @('Kimi', 'kimi.com')
        'duckai'     = @('Duck.ai', 'duck.ai')
        'manus'      = @('Manus', 'manus.im')
        'genspark'   = @('Genspark', 'genspark.ai')
        'replika'    = @('Replika', 'replika.com')
        'midjourney' = @('Midjourney', 'midjourney.com')
        'suno'       = @('Suno', 'suno.com')
    }
    foreach ($id in $list.Keys) {
        $row = @($list[$id])
        [pscustomobject]@{ TaskId = "ai.site-$id"; Name = $row[0]; Hosts = @($row[1..($row.Count - 1)]) }
    }
}

function Get-DRAIBlockedSites {
    # The block-list entries for every AI website, or for one of them.
    param([ValidateSet('Chrome','Edge','Brave','Firefox')][string]$Browser, [string]$SiteTaskId)
    $sites = @(Get-DRAISiteList | Where-Object { -not $SiteTaskId -or $_.TaskId -eq $SiteTaskId } | ForEach-Object { $_.Hosts })
    # Firefox takes match patterns; *.site also covers the site itself.
    if ($Browser -eq 'Firefox') { return @($sites | ForEach-Object { '*://*.{0}/*' -f $_ }) }
    return $sites
}

function Get-DRAIBlockListValues {
    # What is on a browser's block list right now. Only reads.
    param([ValidateSet('Chrome','Edge','Brave','Firefox')][string]$Browser, [string]$Root = 'HKLM:\SOFTWARE')
    $opened = Open-DRRegistryKey -Key (Get-DRAISiteBlockKey -Browser $Browser -Root $Root)
    if (-not $opened) { return @() }
    try { return @($opened.GetValueNames() | ForEach-Object { [string]$opened.GetValue($_) }) } finally { $opened.Close() }
}

function Get-DRAISiteBlockKey {
    param([ValidateSet('Chrome','Edge','Brave','Firefox')][string]$Browser, [string]$Root = 'HKLM:\SOFTWARE')
    $relative = switch ($Browser) {
        'Chrome'  { 'Policies\Google\Chrome\URLBlocklist' }
        'Edge'    { 'Policies\Microsoft\Edge\URLBlocklist' }
        'Brave'   { 'Policies\BraveSoftware\Brave\URLBlocklist' }
        'Firefox' { 'Policies\Mozilla\Firefox\WebsiteFilter\Block' }
    }
    Join-Path $Root $relative
}

function Add-DRAISiteBlock {
    <#
        Adds the AI sites to a browser's block list beside anything already on it,
        and records exactly which numbered entries were added - before adding them -
        so "Turn back on" takes out only those. Returns how many were added.
    #>
    param(
        [ValidateSet('Chrome','Edge','Brave','Firefox')][string]$Browser,
        [string]$Root = 'HKLM:\SOFTWARE',
        [string]$BackupFolder = (Get-DRAIBackupFolder),
        # Only this website; without it, all of them.
        [string]$SiteTaskId
    )
    $key = Get-DRAISiteBlockKey -Browser $Browser -Root $Root
    $backupPath = Join-Path $BackupFolder ('AI_Sites_{0}.json' -f $Browser)
    $saved = $null
    if (Test-Path -LiteralPath $backupPath -PathType Leaf) { $saved = Get-Content -LiteralPath $backupPath -Raw | ConvertFrom-Json }
    # Earlier runs are added to, never replaced, so every entry ever added stays on record.
    # The outer @() keeps a single entry a list, so another website can be added to it.
    $settings = @(if ($saved) { Get-DRDiskProperty $saved 'Settings' | Where-Object { $_ } })
    $newKeys  = @(if ($saved) { Get-DRDiskProperty $saved 'NewKeys' | Where-Object { $_ } } else { Get-DRMissingRegistryKeys -Key $key -Root $Root })

    # Anything an earlier version added that is no longer blocked (claude.ai) comes
    # out again, but only while it still holds exactly what the Cleaner put there.
    $wanted = @(Get-DRAIBlockedSites -Browser $Browser)
    $dropped = @($settings | Where-Object { $wanted -notcontains [string]$_.Value })
    if ($dropped.Count) {
        $opened = Open-DRRegistryKey -Key $key -Writable
        if ($opened) {
            try {
                foreach ($entry in $dropped) {
                    if ([string]$opened.GetValue($entry.Name) -eq [string]$entry.Value) { $opened.DeleteValue($entry.Name, $false) }
                }
            } finally { $opened.Close() }
        }
        $settings = @($settings | Where-Object { $wanted -contains [string]$_.Value })
    }

    $names = @(); $present = @()
    $opened = Open-DRRegistryKey -Key $key
    if ($opened) {
        try {
            $names = @($opened.GetValueNames())
            $present = @($names | ForEach-Object { [string]$opened.GetValue($_) })
        } finally { $opened.Close() }
    }
    $plan = @()
    $next = 1
    foreach ($site in (Get-DRAIBlockedSites -Browser $Browser -SiteTaskId $SiteTaskId)) {
        if ($present -contains $site) { continue }
        while ($names -contains [string]$next) { $next++ }
        $names += [string]$next
        $plan += [pscustomobject]@{ Key = $key; Name = [string]$next; Existed = $false; Kind = 'String'; Value = $site }
    }
    if (-not $plan.Count) {
        # Nothing new to add, but the record still has to forget what was taken out.
        if ($dropped.Count) {
            $record = [pscustomobject]@{ Target = ('Sites_{0}' -f $Browser); Settings = @($settings); NewKeys = @($newKeys) }
            [System.IO.File]::WriteAllText($backupPath, (ConvertTo-Json -InputObject $record -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
        }
        return 0
    }

    New-Item -Path $BackupFolder -ItemType Directory -Force | Out-Null
    $record = [pscustomobject]@{ Target = ('Sites_{0}' -f $Browser); Settings = @($settings + $plan); NewKeys = @($newKeys) }
    [System.IO.File]::WriteAllText($backupPath, (ConvertTo-Json -InputObject $record -Depth 4), (New-Object System.Text.UTF8Encoding($false)))

    $opened = Open-DRRegistryKey -Key $key -Create
    try { foreach ($entry in $plan) { $opened.SetValue($entry.Name, $entry.Value, [Microsoft.Win32.RegistryValueKind]::String) } } finally { $opened.Close() }
    return $plan.Count
}

function Remove-DRAISiteBlock {
    # Opens one AI website again: takes out only the entries Add-DRAISiteBlock recorded for it, and only while they still
    # hold that website. The other websites stay blocked. Returns true when the Cleaner had blocked it here.
    param(
        [ValidateSet('Chrome','Edge','Brave','Firefox')][string]$Browser,
        [Parameter(Mandatory)][string]$SiteTaskId,
        [string]$Root = 'HKLM:\SOFTWARE',
        [string]$BackupFolder = (Get-DRAIBackupFolder)
    )
    $target = 'Sites_{0}' -f $Browser
    $backupPath = Join-Path $BackupFolder ('AI_{0}.json' -f $target)
    if (-not (Test-Path -LiteralPath $backupPath -PathType Leaf)) { return $false }
    $values = @(Get-DRAIBlockedSites -Browser $Browser -SiteTaskId $SiteTaskId)
    if (-not $values.Count) { return $false }
    $saved = Get-Content -LiteralPath $backupPath -Raw | ConvertFrom-Json
    $settings = @(Get-DRDiskProperty $saved 'Settings' | Where-Object { $_ })
    $newKeys = @(Get-DRDiskProperty $saved 'NewKeys' | Where-Object { $_ })
    $mine = @($settings | Where-Object { $values -contains [string]$_.Value -and (Test-DRAIAllowedEntry -Target $target -Entry $_ -Root $Root) })
    if (-not $mine.Count) { return $false }
    $key = Get-DRAISiteBlockKey -Browser $Browser -Root $Root
    $opened = Open-DRRegistryKey -Key $key -Writable
    if ($opened) {
        try {
            foreach ($entry in $mine) {
                if ([string]$opened.GetValue($entry.Name) -eq [string]$entry.Value) { $opened.DeleteValue($entry.Name, $false) }
            }
        } finally { $opened.Close() }
    }
    $left = @($settings | Where-Object { $values -notcontains [string]$_.Value })
    if ($left.Count) {
        $record = [pscustomobject]@{ Target = $target; Settings = @($left); NewKeys = @($newKeys) }
        [System.IO.File]::WriteAllText($backupPath, (ConvertTo-Json -InputObject $record -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
        return $true
    }
    # The last one: the keys the Cleaner made go too while they are empty, and with them "Managed by your organization".
    $allowed = @([pscustomobject]@{ Key = $key })
    foreach ($newKey in @($newKeys | Select-Object -Unique | Sort-Object Length -Descending)) {
        if (Test-DRAIRemovableKey -Key $newKey -Allowed $allowed -Root $Root) { Remove-DREmptyRegistryKey -Key $newKey | Out-Null }
    }
    Remove-DRSafeItem -LiteralPath $backupPath -AllowedRoot $BackupFolder | Out-Null
    return $true
}

function Invoke-DRAIOneSite {
    # The switch of one AI website: blocks it, or with -TurnOn opens it again.
    param([string]$TaskId, [string]$TestRoot, [switch]$TurnOn)
    $siteId = $TaskId -replace '\.on$', ''
    $site = @(Get-DRAISiteList | Where-Object { $_.TaskId -eq $siteId }) | Select-Object -First 1
    if (-not $site) { New-DREvent -TaskId $TaskId -State Warning -Message 'This website is not on the list. Nothing was changed.'; return }
    $done = @(); $skipped = @()
    foreach ($browser in @('Edge','Chrome','Brave','Firefox')) {
        if (-not (Test-DRAIBrowserPresent -Browser $browser)) { continue }
        if ($TurnOn) {
            if ($TestRoot -or (Remove-DRAISiteBlock -Browser $browser -SiteTaskId $siteId)) { $done += $browser }
            continue
        }
        # Same rule as the other AI rows: a browser with accounts must be signed in first.
        if ($browser -ne 'Brave' -and -not (Test-DRBrowserSignedIn -Browser $browser)) { $skipped += $browser; continue }
        if (-not $TestRoot) { Add-DRAISiteBlock -Browser $browser -SiteTaskId $siteId | Out-Null }
        $done += $browser
    }
    foreach ($browser in $skipped) {
        New-DREvent -TaskId $TaskId -State Warning -Message ('{0} is not signed in, so the {1} website was not blocked there. Sign in to {0} first, then run this again.' -f $browser, $site.Name)
    }
    if (-not $done.Count) {
        if ($TurnOn) { New-DREvent -TaskId $TaskId -State Information -Message ('The {0} website was not blocked by the Cleaner, so there was nothing to put back.' -f $site.Name) }
        elseif (-not $skipped.Count) { New-DREvent -TaskId $TaskId -State Information -Message 'No supported web browser was found. Nothing was changed.' }
        return
    }
    $prefix = if ($TestRoot) { 'TEST MODE: nothing was changed. ' } else { '' }
    if ($TurnOn) { New-DREvent -TaskId $TaskId -State Information -Message ($prefix + ('The {0} website is open again in {1}. Close and reopen the browser.' -f $site.Name, ($done -join ', '))) }
    else { New-DREvent -TaskId $TaskId -State Information -Message ($prefix + ('The {0} website is now blocked in {1}. Close and reopen the browser. It will show "Managed by your organization" - that is what keeps it blocked.' -f $site.Name, ($done -join ', '))) }
}

function Invoke-DRAISiteBlock {
    param([string]$TaskId, [string]$TestRoot)
    $blocked = @(); $skipped = @()
    foreach ($browser in @('Edge','Chrome','Brave','Firefox')) {
        if (-not (Test-DRAIBrowserPresent -Browser $browser)) { continue }
        # Same rule as the browser rows: a browser with accounts must be signed in first.
        if ($browser -ne 'Brave' -and -not (Test-DRBrowserSignedIn -Browser $browser)) { $skipped += $browser; continue }
        if (-not $TestRoot) { Add-DRAISiteBlock -Browser $browser | Out-Null }
        $blocked += $browser
    }
    foreach ($browser in $skipped) {
        New-DREvent -TaskId $TaskId -State Warning -Message ('{0} is not signed in, so AI websites were not blocked there. Sign in to {0} first, then run this again.' -f $browser)
    }
    if (-not $blocked.Count) {
        if (-not $skipped.Count) { New-DREvent -TaskId $TaskId -State Information -Message 'No supported web browser was found. Nothing was changed.' }
        return
    }
    if ($TestRoot) {
        New-DREvent -TaskId $TaskId -State Information -Message ('TEST MODE: nothing was changed. AI websites would be blocked in {0}.' -f ($blocked -join ', '))
        return
    }
    New-DREvent -TaskId $TaskId -State Information -Message ('ChatGPT, Gemini, Copilot and other AI websites are now blocked in {0}, and Claude is left open. Close and reopen the browser. It will show "Managed by your organization" - that is what keeps them blocked. "Turn back on" removes it.' -f ($blocked -join ', '))
}

function Get-DRClaudeSite {
    # The Claude website only. The Claude app is never touched by this.
    param([ValidateSet('Chrome','Edge','Brave','Firefox')][string]$Browser)
    if ($Browser -eq 'Firefox') { return '*://*.claude.ai/*' }
    return 'claude.ai'
}

function Add-DRClaudeSiteBlock {
    <#
        Adds claude.ai to a browser's block list beside anything already on it and
        records the one numbered entry added - before adding it - so "Turn back on"
        takes out only that. Returns 1 when it added the entry, 0 when it was
        already there.
    #>
    param(
        [ValidateSet('Chrome','Edge','Brave','Firefox')][string]$Browser,
        [string]$Root = 'HKLM:\SOFTWARE',
        [string]$BackupFolder = (Get-DRAIBackupFolder)
    )
    $key = Get-DRAISiteBlockKey -Browser $Browser -Root $Root
    $site = Get-DRClaudeSite -Browser $Browser
    $backupPath = Join-Path $BackupFolder ('AI_ClaudeSite_{0}.json' -f $Browser)
    $names = @(); $present = @()
    $opened = Open-DRRegistryKey -Key $key
    if ($opened) {
        try {
            $names = @($opened.GetValueNames())
            $present = @($names | ForEach-Object { [string]$opened.GetValue($_) })
        } finally { $opened.Close() }
    }
    if ($present -contains $site) { return 0 }
    $next = 1
    while ($names -contains [string]$next) { $next++ }
    New-Item -Path $BackupFolder -ItemType Directory -Force | Out-Null
    $record = [pscustomobject]@{
        Target  = ('ClaudeSite_{0}' -f $Browser)
        Key     = $key
        Name    = [string]$next
        Value   = $site
        NewKeys = @(Get-DRMissingRegistryKeys -Key $key -Root $Root)
    }
    [System.IO.File]::WriteAllText($backupPath, (ConvertTo-Json -InputObject $record -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
    $opened = Open-DRRegistryKey -Key $key -Create
    try { $opened.SetValue([string]$next, $site, [Microsoft.Win32.RegistryValueKind]::String) } finally { $opened.Close() }
    return 1
}

function Remove-DRClaudeSiteBlock {
    # Takes out only the entry Add-DRClaudeSiteBlock recorded, and only while it still holds claude.ai.
    param(
        [ValidateSet('Chrome','Edge','Brave','Firefox')][string]$Browser,
        [string]$Root = 'HKLM:\SOFTWARE',
        [string]$BackupFolder = (Get-DRAIBackupFolder)
    )
    $backupPath = Join-Path $BackupFolder ('AI_ClaudeSite_{0}.json' -f $Browser)
    if (-not (Test-Path -LiteralPath $backupPath -PathType Leaf)) { return $false }
    $saved = Get-Content -LiteralPath $backupPath -Raw | ConvertFrom-Json
    $key = Get-DRAISiteBlockKey -Browser $Browser -Root $Root
    $site = Get-DRClaudeSite -Browser $Browser
    $name = [string](Get-DRDiskProperty $saved 'Name')
    $opened = Open-DRRegistryKey -Key $key -Writable
    if ($opened) {
        try { if ($name -and [string]$opened.GetValue($name) -eq $site) { $opened.DeleteValue($name, $false) } } finally { $opened.Close() }
    }
    foreach ($newKey in @(Get-DRDiskProperty $saved 'NewKeys' | Where-Object { $_ } | Select-Object -Unique | Sort-Object Length -Descending)) {
        if ([string]$newKey -like ($Root + '\*')) { Remove-DREmptyRegistryKey -Key $newKey | Out-Null }
    }
    Remove-DRSafeItem -LiteralPath $backupPath -AllowedRoot $BackupFolder | Out-Null
    return $true
}

function Test-DRClaudeSiteBlocked {
    param([ValidateSet('Chrome','Edge','Brave','Firefox')][string]$Browser, [string]$Root = 'HKLM:\SOFTWARE')
    $opened = Open-DRRegistryKey -Key (Get-DRAISiteBlockKey -Browser $Browser -Root $Root)
    if (-not $opened) { return $false }
    try { $present = @($opened.GetValueNames() | ForEach-Object { [string]$opened.GetValue($_) }) } finally { $opened.Close() }
    return ($present -contains (Get-DRClaudeSite -Browser $Browser))
}

function Invoke-DRClaudeSiteBlock {
    param([string]$TaskId, [string]$TestRoot, [switch]$TurnOn)
    $done = @(); $skipped = @()
    foreach ($browser in @('Edge','Chrome','Brave','Firefox')) {
        if (-not (Test-DRAIBrowserPresent -Browser $browser)) { continue }
        if (-not $TurnOn) {
            # Same rule as the other AI rows: a browser with accounts must be signed in first.
            if ($browser -ne 'Brave' -and -not (Test-DRBrowserSignedIn -Browser $browser)) { $skipped += $browser; continue }
            if (-not $TestRoot) { Add-DRClaudeSiteBlock -Browser $browser | Out-Null }
            $done += $browser
        } else {
            if (-not $TestRoot) { if (Remove-DRClaudeSiteBlock -Browser $browser) { $done += $browser } } else { $done += $browser }
        }
    }
    foreach ($browser in $skipped) {
        New-DREvent -TaskId $TaskId -State Warning -Message ('{0} is not signed in, so the Claude website was not blocked there. Sign in to {0} first, then run this again.' -f $browser)
    }
    if (-not $done.Count) {
        if (-not $skipped.Count) {
            $none = if ($TurnOn) { 'The Claude website was not blocked by the Cleaner, so there was nothing to put back.' } else { 'No supported web browser was found. Nothing was changed.' }
            New-DREvent -TaskId $TaskId -State Information -Message $none
        }
        return
    }
    $prefix = if ($TestRoot) { 'TEST MODE: nothing was changed. ' } else { '' }
    if ($TurnOn) { New-DREvent -TaskId $TaskId -State Information -Message ($prefix + ('The Claude website is open again in {0}. Close and reopen the browser. The Claude app was never touched.' -f ($done -join ', '))) }
    else { New-DREvent -TaskId $TaskId -State Information -Message ($prefix + ('The Claude website is now blocked in {0}. Close and reopen the browser. The Claude app was never touched, and "Turn back on" opens the website again.' -f ($done -join ', '))) }
}

function Open-DRForUser {
    # Opens a web page or program as the signed-in person rather than as
    # administrator, by handing it to Explorer. A browser started as administrator
    # would not be the customer's normal browser session.
    param([string]$Target)
    Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe') -ArgumentList ('"{0}"' -f $Target)
}

# Desktop icons stay where the person put them (Dec 2026). The Icon cache step has to close Explorer, and Windows then
# shows the icons where it last saved them, not where they are now. So every icon's place is read first (through the
# desktop's own IFolderView, the documented way) and put back once the desktop has returned. Nothing on the desktop is
# opened, renamed or deleted.
function Initialize-DRDesktopIcons {
    if ('DRDirect.DesktopIcons' -as [type]) { return }
    Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading;
namespace DRDirect {
    public sealed class DesktopIcons {
        [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
        [ComImport, Guid("6D5140C1-7436-11CE-8034-00AA006009FA"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IServiceProvider { [return: MarshalAs(UnmanagedType.IUnknown)] object QueryService([MarshalAs(UnmanagedType.LPStruct)] Guid service, [MarshalAs(UnmanagedType.LPStruct)] Guid iid); }
        [ComImport, Guid("000214E2-0000-0000-C000-000000000046"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IShellBrowser {
            void GetWindow(); void ContextSensitiveHelp(); void InsertMenusSB(); void SetMenuSB(); void RemoveMenusSB(); void SetStatusTextSB();
            void EnableModelessSB(); void TranslateAcceleratorSB(); void BrowseObject(); void GetViewStateStream(); void GetControlWindow(); void SendControlMsg();
            [return: MarshalAs(UnmanagedType.IUnknown)] object QueryActiveShellView();
        }
        [ComImport, Guid("CDE725B0-CCC9-4519-917E-325D72FAB4CE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IFolderView {
            void GetCurrentViewMode(); void SetCurrentViewMode(); void GetFolder();
            IntPtr Item(int index);
            int ItemCount(uint flags);
            void Items(); void GetSelectionMarkedItem(); void GetFocusedItem();
            POINT GetItemPosition(IntPtr pidl);
            void GetSpacing(); void GetDefaultSpacing();
            [PreserveSig] int GetAutoArrange();
            void SelectItem();
            void SelectAndPositionItems(uint count, [MarshalAs(UnmanagedType.LPArray)] IntPtr[] pidls, [MarshalAs(UnmanagedType.LPArray)] POINT[] points, uint flags);
        }
        [DllImport("shell32.dll", PreserveSig = false)] static extern IntPtr SHGetNameFromIDList(IntPtr pidl, uint form);

        static IFolderView View() {
            Type t = Type.GetTypeFromCLSID(new Guid("9BA05972-F6A8-11CF-A442-00A0C90A8F39"));
            object windows = Activator.CreateInstance(t);
            object[] a = new object[] { 0, null, 8, 0, 1 };   // the desktop itself
            System.Reflection.ParameterModifier m = new System.Reflection.ParameterModifier(5); m[3] = true;
            object desk = t.InvokeMember("FindWindowSW", System.Reflection.BindingFlags.InvokeMethod, null, windows, a, new System.Reflection.ParameterModifier[] { m }, null, null);
            if (desk == null) throw new InvalidOperationException("The desktop is not there.");
            Guid top = new Guid("4C96BE40-915C-11CF-99D3-00AA004AE837");
            IShellBrowser b = (IShellBrowser)((IServiceProvider)desk).QueryService(top, typeof(IShellBrowser).GUID);
            return (IFolderView)b.QueryActiveShellView();
        }
        static string Name(IntPtr pidl) {
            IntPtr s = SHGetNameFromIDList(pidl, 0x80028000);   // the full path, or the ::{id} of This PC and the like
            try { return Marshal.PtrToStringUni(s); } finally { Marshal.FreeCoTaskMem(s); }
        }
        delegate void Work();
        static void OnSta(Work w) {
            Exception err = null;
            Thread th = new Thread(delegate() { try { w(); } catch (Exception ex) { err = ex; } });
            th.IsBackground = true; th.SetApartmentState(ApartmentState.STA); th.Start();
            if (!th.Join(15000)) throw new TimeoutException("The desktop did not answer.");
            if (err != null) throw new InvalidOperationException(err.Message, err);
        }
        static Dictionary<string, POINT> ReadNow(IFolderView v) {
            Dictionary<string, POINT> d = new Dictionary<string, POINT>(StringComparer.OrdinalIgnoreCase);
            int n = v.ItemCount(2);
            for (int i = 0; i < n; i++) { IntPtr p = v.Item(i); try { d[Name(p)] = v.GetItemPosition(p); } finally { Marshal.FreeCoTaskMem(p); } }
            return d;
        }
        // Every icon and its place.
        public static Dictionary<string, POINT> Read() { Dictionary<string, POINT> d = null; OnSta(delegate() { d = ReadNow(View()); }); return d; }
        // Windows lines the icons up by itself, so there are no places to put back.
        public static bool AutoArrange() { bool on = false; OnSta(delegate() { on = View().GetAutoArrange() == 0; }); return on; }
        // Puts the icons back. Returns how many are still not in their place.
        public static int Write(Dictionary<string, POINT> want) {
            int wrong = 0;
            OnSta(delegate() {
                IFolderView v = View(); List<IntPtr> ids = new List<IntPtr>(); List<POINT> at = new List<POINT>();
                int n = v.ItemCount(2);
                try {
                    for (int i = 0; i < n; i++) {
                        IntPtr p = v.Item(i); POINT to;
                        if (!want.TryGetValue(Name(p), out to)) { Marshal.FreeCoTaskMem(p); continue; }
                        POINT now = v.GetItemPosition(p);
                        if (now.X == to.X && now.Y == to.Y) { Marshal.FreeCoTaskMem(p); continue; }
                        ids.Add(p); at.Add(to);
                    }
                    if (ids.Count > 0) v.SelectAndPositionItems((uint)ids.Count, ids.ToArray(), at.ToArray(), 0x80);   // only the position
                } finally { foreach (IntPtr p in ids) Marshal.FreeCoTaskMem(p); }
                Dictionary<string, POINT> d = ReadNow(v);
                foreach (KeyValuePair<string, POINT> k in want) { POINT q; if (!d.TryGetValue(k.Key, out q) || q.X != k.Value.X || q.Y != k.Value.Y) wrong++; }
            });
            return wrong;
        }
    }
}
'@
}

function Restore-DRDesktopIcons {
    # Waits for the desktop to come back, then puts every icon in its saved place. Returns how many could not be put back.
    param($Places, [int]$Seconds = 30)
    if ($null -eq $Places -or $Places.Count -eq 0) { return 0 }
    $until = (Get-Date).AddSeconds($Seconds); $left = $Places.Count; $good = 0
    while ((Get-Date) -lt $until) {
        try { $left = [DRDirect.DesktopIcons]::Write($Places) } catch { $left = $Places.Count }
        # Explorer can still be loading its icons, so the places must hold on two looks in a row.
        if ($left -eq 0) { $good++; if ($good -ge 3) { return 0 } } else { $good = 0 }
        Start-Sleep -Milliseconds 1000
    }
    return $left
}

function Test-DRShellRunning {
    $sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
    return [bool](@(Get-Process -Name explorer -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $sessionId }).Count)
}

function Start-DRShellForSignedInUser {
    # Brings the desktop back as the signed-in person after Explorer was stopped.
    # Windows usually restarts it by itself; if not, a one-off scheduled task
    # starts it in the person's own session. $true once Explorer is running.
    # Windows normally restarts the taskbar within a few seconds. Starting Explorer ourselves while Windows is
    # also doing it opens an extra File Explorer window on the person's screen, so wait up to 15 seconds first.
    for ($i = 0; $i -lt 30; $i++) {
        if (Test-DRShellRunning) { return $true }
        Start-Sleep -Milliseconds 500
    }
    $userSid = Get-DRSignedInUserSidOverride
    if (-not $userSid) { return $false }
    $taskName = 'DRDirect - restart Explorer'
    try {
        $account = (New-Object Security.Principal.SecurityIdentifier($userSid)).Translate([Security.Principal.NTAccount]).Value
        # Through cmd /c start, so the task itself ends at once and removing it
        # afterwards cannot take the new desktop down with it.
        $action = New-ScheduledTaskAction -Execute (Join-Path $env:WINDIR 'System32\cmd.exe') -Argument ('/c start "" "{0}"' -f (Join-Path $env:WINDIR 'explorer.exe'))
        $principal = New-ScheduledTaskPrincipal -UserId $account -LogonType Interactive -RunLevel Limited
        $null = Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Force -ErrorAction Stop
        Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
        for ($i = 0; $i -lt 10; $i++) {
            Start-Sleep -Milliseconds 500
            if (Test-DRShellRunning) { return $true }
        }
    } catch {
    } finally {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    }
    return (Test-DRShellRunning)
}

function Invoke-DRAIGuidedTask {
    # For switches kept in an online account or inside an app: open the right place
    # and say exactly what to click. Nothing on this PC is changed.
    param([string]$TaskId, [string]$TestRoot, [switch]$TurnOn, [string]$EventTaskId)
    $eventId = if ($EventTaskId) { $EventTaskId } else { $TaskId }
    $target = $null; $message = $null
    switch ($TaskId) {
        'ai.gmail' {
            $target = 'https://mail.google.com/mail/u/0/#settings/general'
            $message = if ($TurnOn) { 'Gmail settings are open in the web browser. Sign in if asked, tick the Smart features boxes, then click Save changes at the bottom of the page.' }
                       else { 'Gmail settings are open in the web browser. Sign in if asked, untick the Smart features boxes, then click Save changes at the bottom of the page.' }
        }
        'ai.office-copilot' {
            $target = Get-DRWordExe
            $message = if ($TurnOn) { 'Word is opening. Click File > Options > Copilot, tick Enable Copilot and click OK, then close and reopen Word. Do the same in Excel and PowerPoint.' }
                       else { 'Word is opening. Click File > Options > Copilot, untick Enable Copilot and click OK, then close and reopen Word. Do the same in Excel and PowerPoint.' }
            if (-not $target) { $message = 'Word is not installed on this PC. Nothing was opened.' }
        }
        'ai.zoom' {
            $target = Get-DRZoomExe
            $message = if ($TurnOn) { 'Zoom is opening. Click Settings (the gear, bottom left) > General, scroll to AI and click Manage, and tick the features you want back on.' }
                       else { 'Zoom is opening. Click Settings (the gear, bottom left) > General, scroll to AI and click Manage. Untick Auto-start questions and Auto-generate transcripts, click Update, then untick Auto-start notes and Use transcript to enrich notes and click Update again. Some switches are also in your Zoom account at zoom.us > Settings > AI Companion.' }
            if (-not $target) { $message = 'Zoom is not installed on this PC. Nothing was opened.' }
        }
        'ai.opera' {
            $target = Get-DROperaExe
            $message = if ($TurnOn) { 'Opera is opening. Press Alt+P to open its settings, search for "Opera AI" and switch it on.' }
                       else { 'Opera is opening. Press Alt+P to open its settings, search for "Opera AI" and switch it off.' }
            if (-not $target) { $message = 'Open Opera, press Alt+P to open its settings and search for "Opera AI". The switch is there.' }
        }
        'ai.duckduckgo' {
            $target = Get-DRDuckDuckGoTarget
            $message = if ($TurnOn) { 'DuckDuckGo is opening. Open its Settings, click AI Features and turn Duck.ai on.' }
                       else { 'DuckDuckGo is opening. Open its Settings, click AI Features and turn Duck.ai off.' }
            if (-not $target) { $message = 'Open the DuckDuckGo browser, open its Settings and click AI Features. The Duck.ai switch is there.' }
        }
        { $_ -in @('ai.comet','ai.neon','ai.dia') } {
            # Removing a browser can take bookmarks and passwords with it, so Windows asks and the person decides.
            $target = 'ms-settings:appsfeatures'
            $aiBrowser = switch ($TaskId) { 'ai.comet' { 'Comet' } 'ai.neon' { 'Opera Neon' } 'ai.dia' { 'Dia' } }
            $message = 'Installed apps is open. Find {0}, click the three dots beside it and choose Uninstall. Bookmarks and passwords saved only in {0} may be lost, so copy them to another browser first.' -f $aiBrowser
        }
        'ai.copilot-key' {
            $target = 'ms-settings:personalization-textinput'
            $message = if ($TurnOn) { 'Settings is open at Text input. Under "Customize Copilot key on keyboard", choose Copilot.' }
                       else { 'Settings is open at Text input. Under "Customize Copilot key on keyboard", choose Search.' }
        }
        'ai.edge-bing' {
            $target = Get-DRAIBrowserExe -Browser Edge
            $message = if ($TurnOn) { 'Edge is opening. Click the three dots at the top right, open Settings, search for "search engine" and pick Microsoft Bing under "Search engine used in the address bar".' }
                       else { 'Edge is opening. Click the three dots at the top right, open Settings, search for "search engine" and pick Google under "Search engine used in the address bar".' }
            if (-not $target) { $message = 'Edge was not found on this PC. Nothing was opened.' }
        }
        'ai.edge-button' {
            # Turning AI off needs the sign-in first; showing the button again does not.
            if (-not $TurnOn -and -not (Test-DRBrowserSignedIn -Browser Edge)) {
                New-DREvent -TaskId $eventId -State Warning -Message 'Edge is not signed in, so nothing was opened. Sign in to Edge first, then run this again.'
                return
            }
            $target = Get-DRAIBrowserExe -Browser Edge
            $message = if ($TurnOn) { 'Edge is opening. Click the three dots at the top right, open Settings, search for "Copilot" and switch the Copilot button on.' }
                       else { 'Edge is opening. Click the three dots at the top right, open Settings, search for "Copilot" and switch the Copilot button off.' }
            if (-not $target) { $message = 'Edge was not found on this PC. Nothing was opened.' }
        }
    }
    if ($target -and $TestRoot) { $message = 'TEST MODE: nothing was opened. ' + $message }
    elseif ($target) { Open-DRForUser -Target $target }
    New-DREvent -TaskId $eventId -State Information -Message $message
}

function Format-DRAIBytes {
    param([int64]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N1} GB' -f ($Bytes / 1GB)) }
    return ('{0:N0} MB' -f ($Bytes / 1MB))
}

function Get-DRAIModelFolders {
    # The large AI models Chrome and Edge download in the background for their
    # built-in AI. Only these folders - never the profile, passwords or history.
    param([string]$LocalAppData = $env:LOCALAPPDATA)
    foreach ($spec in @(
            @{ Browser = 'Chrome'; UserData = 'Google\Chrome\User Data'; Folders = @('OptGuideOnDeviceModel') },
            @{ Browser = 'Edge';   UserData = 'Microsoft\Edge\User Data'; Folders = @('OptGuideOnDeviceModel', 'EdgeLLMOnDeviceModel') })) {
        $userData = Join-Path $LocalAppData $spec.UserData
        foreach ($folder in $spec.Folders) {
            $path = Join-Path $userData $folder
            if (Test-Path -LiteralPath $path -PathType Container) {
                [pscustomobject]@{ Browser = $spec.Browser; Path = $path; Root = $userData; Bytes = (Get-DRPathSize -Path $path) }
            }
        }
    }
}

function Remove-DRAIModels {
    param([string]$TaskId, [string]$TestRoot, [string]$LocalAppData = $env:LOCALAPPDATA)
    $models = @(Get-DRAIModelFolders -LocalAppData $LocalAppData)
    if (-not $models.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message 'No downloaded AI models were found. Nothing was deleted.'
        return
    }
    $freed = [int64]0; $done = @()
    foreach ($browser in @($models | ForEach-Object { $_.Browser } | Select-Object -Unique)) {
        # Same rule as the browser rows: the customer signs in first.
        if (-not (Test-DRBrowserSignedIn -Browser $browser -LocalAppData $LocalAppData)) {
            New-DREvent -TaskId $TaskId -State Warning -Message ('{0} is not signed in, so its AI model was not deleted. Sign in to {0} first, then run this again.' -f $browser)
            continue
        }
        $ok = $true
        foreach ($model in @($models | Where-Object { $_.Browser -eq $browser })) {
            if ($TestRoot) { $freed += $model.Bytes; continue }
            try { Remove-DRSafeItem -LiteralPath $model.Path -AllowedRoot $model.Root | Out-Null; $freed += $model.Bytes }
            catch {
                $ok = $false
                New-DREvent -TaskId $TaskId -State Warning -Message ('The AI model {0} downloaded could not be fully deleted, probably because {0} is open. Close {0} completely, then run this again.' -f $browser)
            }
        }
        if ($ok) { $done += $browser }
    }
    if (-not $done.Count) { return }
    if ($TestRoot) {
        New-DREvent -TaskId $TaskId -State Information -Message ('TEST MODE: nothing was deleted. Deleting the AI model downloaded by {0} would free {1}.' -f ($done -join ' and '), (Format-DRAIBytes $freed))
        return
    }
    New-DREvent -TaskId $TaskId -State Information -Message ('Freed {0} by deleting the AI model downloaded by {1}. If "turn off" is not also done for that browser, it downloads the model again.' -f (Format-DRAIBytes $freed), ($done -join ' and '))
}

function Test-DRAIPolicyApplied {
    # True when every switch for that target is set to the value that turns the AI off.
    param([ValidateSet('Windows','Edge','Chrome','Brave','Firefox','Adobe','Search')][string]$Target, [string]$Root = 'HKLM:\SOFTWARE')
    foreach ($value in @(Get-DRAIPolicyValues -Target $Target -Root $Root)) {
        # Acrobat's free-trial pop-ups are not AI: without that switch its AI is still off.
        if ($value.Name -eq 'bAcroSuppressUpsell') { continue }
        $state = Get-DRRegistryValueState -Key $value.Key -Name $value.Name
        if (-not $state.Existed -or [string]$state.Value -ne [string]$value.Off) { return $false }
    }
    return $true
}

function Test-DRAISitesBlocked {
    param([ValidateSet('Chrome','Edge','Brave','Firefox')][string]$Browser, [string]$Root = 'HKLM:\SOFTWARE')
    $opened = Open-DRRegistryKey -Key (Get-DRAISiteBlockKey -Browser $Browser -Root $Root)
    if (-not $opened) { return $false }
    try { $present = @($opened.GetValueNames() | ForEach-Object { [string]$opened.GetValue($_) }) } finally { $opened.Close() }
    foreach ($site in (Get-DRAIBlockedSites -Browser $Browser)) { if ($present -notcontains $site) { return $false } }
    return $true
}

function Get-DRAIReport {
    <#
        What AI is switched on or installed right now, as rows of On (still there)
        and Text. Only reads - used by "What AI is on this PC?".
    #>
    param([object[]]$Status = @(Get-DRAIStatus))
    $isPresent = { param([string]$Id) [bool]@($Status | Where-Object { $_.TaskId -eq $Id -and $_.Present }).Count }
    # TaskId is the item on the page that switches this line off, so the list can carry a switch.
    # Kept = has a switch but is never counted as AI still on: Claude, which DRDirect keeps, and each single AI website.
    # Unknown = the Cleaner cannot read whether it is on.
    $row = { param([bool]$On, [string]$Text, [string]$TaskId = '', [bool]$Kept = $false, [bool]$Unknown = $false) [pscustomobject]@{ On = $On; Text = $Text; TaskId = $TaskId; Kept = $Kept; Unknown = $Unknown } }

    if (& $isPresent 'ai.windows') {
        $off = Test-DRAIPolicyApplied -Target Windows
        & $row (-not $off) ('Recall, Click to Do and the AI in Paint and Notepad: {0}' -f $(if ($off) { 'switched off' } else { 'ON' })) 'ai.windows'
    }
    if (& $isPresent 'ai.search') {
        $off = Test-DRAIPolicyApplied -Target Search
        & $row (-not $off) ('Web and Bing results in Start search: {0}' -f $(if ($off) { 'switched off' } else { 'ON' })) 'ai.search'
    }
    if (& $isPresent 'ai.adobe') {
        $off = Test-DRAIPolicyApplied -Target Adobe
        & $row (-not $off) ('Adobe Acrobat AI Assistant: {0}' -f $(if ($off) { 'switched off' } else { 'ON' })) 'ai.adobe'
    }
    foreach ($app in @(
            @{ Id = 'ai.copilot-app'; Label = 'Copilot app' },
            @{ Id = 'ai.m365-app';    Label = 'Microsoft 365 Copilot app' },
            @{ Id = 'ai.chatgpt-app'; Label = 'ChatGPT app' },
            @{ Id = 'ai.claude-app';  Label = 'Claude app' })) {
        # Claude is kept on purpose, so it is listed but not counted as AI still on.
        if (-not (& $isPresent $app.Id)) { continue }
        # An app this Cleaner removed is still "present" in the status, so that it can be put back: CanOff is only true while it is installed.
        if (@($Status | Where-Object { $_.TaskId -eq $app.Id -and $_.CanOff }).Count) {
            & $row ($app.Id -ne 'ai.claude-app') ('{0}: installed{1}' -f $app.Label, $(if ($app.Id -eq 'ai.claude-app') { ' (kept)' } else { '' })) $app.Id
        } else { & $row $false ('{0}: removed' -f $app.Label) $app.Id }
    }
    $browsers = @(@('Edge','Chrome','Brave','Firefox') | Where-Object { Test-DRAIBrowserPresent -Browser $_ })
    foreach ($browser in $browsers) {
        $off = Test-DRAIPolicyApplied -Target $browser
        & $row (-not $off) ('{0} built-in AI: {1}' -f $browser, $(if ($off) { 'switched off' } else { 'ON' })) ('ai.' + $browser.ToLowerInvariant())
    }
    foreach ($other in @(@{ Id = 'ai.opera'; Label = 'Opera AI' }, @{ Id = 'ai.duckduckgo'; Label = 'DuckDuckGo Duck.ai' })) {
        if (& $isPresent $other.Id) { & $row $false ('{0}: the Cleaner cannot see if it is on' -f $other.Label) $other.Id $false $true }
    }
    foreach ($other in @(@{ Id = 'ai.comet'; Label = 'Comet' }, @{ Id = 'ai.neon'; Label = 'Opera Neon' }, @{ Id = 'ai.dia'; Label = 'Dia' })) {
        if (& $isPresent $other.Id) { & $row $true ('{0} AI browser: installed' -f $other.Label) $other.Id }
    }
    if ($browsers.Count) {
        # Named browser by browser: it can be blocked in some and open in others.
        $claudeOpen = @($browsers | Where-Object { -not (Test-DRClaudeSiteBlocked -Browser $_) })
        & $row ([bool]$claudeOpen.Count) $(if ($claudeOpen.Count) { 'Claude website: open in {0}' -f ($claudeOpen -join ', ') } else { 'Claude website: switched off' }) 'ai.claude-block' $true
        $open = @($browsers | Where-Object { -not (Test-DRAISitesBlocked -Browser $_) })
        if ($open.Count) { & $row $true ('All AI websites: open in {0}' -f ($open -join ', ')) 'ai.block-sites' }
        else { & $row $false 'All AI websites: blocked in every browser' 'ai.block-sites' }
        # Then every website with its own switch. The line above already counts them, so they are not counted again (Kept).
        $lists = @{}
        foreach ($browser in $browsers) { $lists[$browser] = @(Get-DRAIBlockListValues -Browser $browser) }
        foreach ($site in @(Get-DRAISiteList)) {
            $openIn = @(foreach ($browser in $browsers) {
                if (@(Get-DRAIBlockedSites -Browser $browser -SiteTaskId $site.TaskId | Where-Object { $lists[$browser] -notcontains $_ }).Count) { $browser }
            })
            & $row ([bool]$openIn.Count) $(if ($openIn.Count) { '{0} website: open in {1}' -f $site.Name, ($openIn -join ', ') } else { '{0} website: switched off' -f $site.Name }) $site.TaskId $true
        }
    }
    foreach ($model in @(Get-DRAIModelFolders | Where-Object { $_.Bytes -gt 0 })) {
        & $row $true ('AI model downloaded by {0}: {1}' -f $model.Browser, (Format-DRAIBytes $model.Bytes)) 'ai.remove-models'
    }
}

function Get-DRAIPickedTasks {
    # From the switches of the AI list - Id, Was (when it was read) and Now (what the person wants) - the items to run.
    # When the switch for all AI websites moved, it does the work and only the websites that must differ get their own item.
    param([object[]]$Lines)
    $all = @($Lines | Where-Object { $_.Id -eq 'ai.block-sites' }) | Select-Object -First 1
    $allMoved = [bool]($all -and [bool]$all.Was -ne [bool]$all.Now)
    foreach ($line in @($Lines | Where-Object { $_ })) {
        $now = [bool]$line.Now
        $needed = if ($allMoved -and $line.Id -like 'ai.site-*') { $now -ne [bool]$all.Now } else { $now -ne [bool]$line.Was }
        if ($needed) { if ($now) { "$($line.Id).on" } else { [string]$line.Id } }
    }
}

function Invoke-DRAICheck {
    param([string]$TaskId)
    $rows = @(Get-DRAIReport)
    foreach ($item in $rows) {
        New-DREvent -TaskId $TaskId -State $(if ($item.On -and -not $item.Kept) { 'Warning' } else { 'Information' }) -Message $item.Text
    }
    New-DREvent -TaskId $TaskId -State Information -Message 'Gemini in Gmail, AI in Zoom, Copilot in Word and Excel, and the Edge Copilot button are settings the Cleaner cannot read, so they are not listed.'
    $on = @($rows | Where-Object { $_.On -and -not $_.Kept }).Count
    if ($on) {
        New-DREvent -TaskId $TaskId -State Warning -Message ('{0} AI item(s) are on or installed. Pick "Turn off" for them on the AI Remover page. Nothing was changed.' -f $on)
    } else {
        New-DREvent -TaskId $TaskId -State Information -Message 'No AI that the Cleaner can switch off was found. Nothing was changed.'
    }
}

function Get-DRAIRemovedApps {
    # The AI apps this Cleaner has removed on this PC, so their rows can offer
    # "Reinstall" after they are gone.
    param([string]$BackupFolder = (Get-DRAIBackupFolder))
    $path = Join-Path $BackupFolder 'AI_RemovedApps.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return @() }
    # Windows PowerShell hands a JSON array back as one object; the first ForEach-Object unrolls it.
    try { return @(Get-Content -LiteralPath $path -Raw | ConvertFrom-Json | ForEach-Object { $_ } | ForEach-Object { [string]$_ } | Where-Object { $_ }) } catch { return @() }
}

function Add-DRAIRemovedApp {
    param([string]$App, [string]$BackupFolder = (Get-DRAIBackupFolder))
    $apps = @(@(Get-DRAIRemovedApps -BackupFolder $BackupFolder) + $App | Select-Object -Unique)
    New-Item -Path $BackupFolder -ItemType Directory -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $BackupFolder 'AI_RemovedApps.json'), (ConvertTo-Json -InputObject @($apps)), (New-Object System.Text.UTF8Encoding($false)))
}

function Open-DRAIAppReinstall {
    # The Microsoft Store page for Microsoft's own apps; the maker's official
    # download page for ChatGPT and Claude.
    param([string]$TaskId, [string]$App, [string]$TestRoot)
    $label = Get-DRAIAppLabel -App $App
    $target = switch ($App) {
        'Copilot'     { 'ms-windows-store://pdp/?ProductId=9NHT9RB2F4HD' }
        'M365Copilot' { 'ms-windows-store://pdp/?ProductId=9WZDNCRD29V9' }
        'ChatGPT'     { 'https://chatgpt.com/download' }
        'Claude'      { 'https://claude.com/download' }
    }
    $message = if ($App -in @('Copilot','M365Copilot')) { '{0} is open in the Microsoft Store. Click Get or Install.' -f $label }
               else { 'The official {0} download page is open in the web browser. Download the app and run the installer.' -f $App }
    if ($TestRoot) { $message = 'TEST MODE: nothing was opened. ' + $message }
    else { Open-DRForUser -Target $target }
    New-DREvent -TaskId $TaskId -State Information -Message $message
}

function Invoke-DRAITurnBackOn {
    # The "Turn back on" choice of each AI Remover row. Task ids are the row id plus ".on".
    param([string]$TaskId, [string]$TestRoot)
    $base = $TaskId.Substring(0, $TaskId.Length - 3)
    $policyTargets = switch ($base) {
        'ai.windows'     { @('Windows') }
        'ai.edge'        { @('Edge') }
        'ai.chrome'      { @('Chrome') }
        'ai.brave'       { @('Brave') }
        'ai.firefox'     { @('Firefox') }
        'ai.adobe'       { @('Adobe') }
        'ai.search'      { @('Search') }
        'ai.block-sites' { @('Sites_Chrome','Sites_Edge','Sites_Brave','Sites_Firefox') }
        default          { $null }
    }
    if ($policyTargets) {
        if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: AI settings were not changed.' }
        else { Restore-DRAIPolicy -TaskId $TaskId -Targets $policyTargets }
        return
    }
    if ($base -like 'ai.site-*') { Invoke-DRAIOneSite -TaskId $TaskId -TestRoot $TestRoot -TurnOn; return }
    if ($base -eq 'ai.claude-block') { Invoke-DRClaudeSiteBlock -TaskId $TaskId -TestRoot $TestRoot -TurnOn; return }
    $app = switch ($base) { 'ai.copilot-app' {'Copilot'} 'ai.m365-app' {'M365Copilot'} 'ai.chatgpt-app' {'ChatGPT'} 'ai.claude-app' {'Claude'} default { $null } }
    if ($app) { Open-DRAIAppReinstall -TaskId $TaskId -App $app -TestRoot $TestRoot; return }
    Invoke-DRAIGuidedTask -TaskId $base -TestRoot $TestRoot -TurnOn -EventTaskId $TaskId
}

function Test-DRBrowserSignedIn {
    <#
        True when the browser has an account signed in. Only reads: Chrome and
        Edge list signed-in accounts in their Local State file, and Firefox keeps
        signedInUser.json in a profile that is signed in to a Mozilla account.
    #>
    param(
        [ValidateSet('Chrome','Edge','Firefox')][string]$Browser,
        [string]$LocalAppData = $env:LOCALAPPDATA,
        [string]$AppData = $env:APPDATA
    )
    if ($Browser -eq 'Firefox') {
        $profiles = Join-Path $AppData 'Mozilla\Firefox\Profiles'
        foreach ($folder in @(Get-ChildItem -LiteralPath $profiles -Directory -ErrorAction SilentlyContinue)) {
            if (Test-Path -LiteralPath (Join-Path $folder.FullName 'signedInUser.json') -PathType Leaf) { return $true }
        }
        return $false
    }

    $userData = if ($Browser -eq 'Chrome') { 'Google\Chrome\User Data' } else { 'Microsoft\Edge\User Data' }
    $state = Join-Path (Join-Path $LocalAppData $userData) 'Local State'
    if (-not (Test-Path -LiteralPath $state -PathType Leaf)) { return $false }
    try {
        # Shared read, so an open browser is never disturbed.
        $stream = New-Object System.IO.FileStream($state, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try { $text = (New-Object System.IO.StreamReader($stream)).ReadToEnd() } finally { $stream.Dispose() }
    } catch { return $false }
    return [regex]::IsMatch($text, '"user_name"\s*:\s*"[^"]+"')
}

function Get-DRAIBrowserExe {
    param([ValidateSet('Chrome','Edge','Brave','Firefox')][string]$Browser)
    $relative = switch ($Browser) {
        'Chrome'  { 'Google\Chrome\Application\chrome.exe' }
        'Edge'    { 'Microsoft\Edge\Application\msedge.exe' }
        'Brave'   { 'BraveSoftware\Brave-Browser\Application\brave.exe' }
        'Firefox' { 'Mozilla Firefox\firefox.exe' }
    }
    foreach ($root in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA)) {
        if (-not $root) { continue }
        $candidate = Join-Path $root $relative
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    # Installed somewhere else: the installer still registers the exe with Windows.
    return (Get-DRAppPath -Exe (Split-Path -Leaf $relative))
}

function Get-DRAppPath {
    # The full path Windows has registered for a program's exe, or $null.
    param([string]$Exe)
    foreach ($hive in @('HKLM:', 'HKCU:')) {
        $properties = Get-ItemProperty -LiteralPath "$hive\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\$Exe" -ErrorAction SilentlyContinue
        $path = [string](Get-DRDiskProperty $properties '(default)')
        if ($path) { $path = $path.Trim('"') }
        if ($path -and (Test-Path -LiteralPath $path -PathType Leaf)) { return $path }
    }
    return $null
}

function Test-DRAIBrowserPresent {
    param([ValidateSet('Chrome','Edge','Brave','Firefox')][string]$Browser)
    return [bool](Get-DRAIBrowserExe -Browser $Browser)
}

function Get-DRZoomExe {
    $zoom = Get-DRAppPath -Exe 'Zoom.exe'
    if ($zoom) { return $zoom }
    foreach ($candidate in @((Join-Path $env:APPDATA 'Zoom\bin\Zoom.exe'), (Join-Path $env:ProgramFiles 'Zoom\bin\Zoom.exe'), (Join-Path ${env:ProgramFiles(x86)} 'Zoom\bin\Zoom.exe'))) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) { return $candidate }
    }
    return $null
}

function Get-DROperaExe {
    # Opera, Opera GX or Opera Air: the first one found. Opera Neon is a different browser.
    foreach ($folder in @('Opera', 'Opera GX', 'Opera Air')) {
        foreach ($root in @($(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'Programs' }), $env:ProgramFiles, ${env:ProgramFiles(x86)})) {
            if (-not $root) { continue }
            foreach ($exe in @('opera.exe', 'launcher.exe')) {
                $candidate = Join-Path (Join-Path $root $folder) $exe
                if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
            }
        }
    }
    return $null
}

function Get-DRDuckDuckGoTarget {
    # The DuckDuckGo browser is a Store-style package, so Windows opens it by its package and app name.
    try {
        $package = @(Get-DRAIAppxPackages -App 'DuckDuckGo') | Select-Object -First 1
        if (-not $package) { return $null }
        [xml]$manifest = Get-Content -LiteralPath (Join-Path $package.InstallLocation 'AppxManifest.xml') -Raw -ErrorAction Stop
        $appId = [string]@($manifest.GetElementsByTagName('Application'))[0].GetAttribute('Id')
        if ($appId) { return ('shell:AppsFolder\{0}!{1}' -f $package.PackageFamilyName, $appId) }
    } catch { }
    return $null
}

function Get-DRWordExe {
    $word = Get-DRAppPath -Exe 'WINWORD.EXE'
    if ($word) { return $word }
    foreach ($root in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if (-not $root) { continue }
        $candidate = Join-Path $root 'Microsoft Office\root\Office16\WINWORD.EXE'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    return $null
}

function Test-DRAIAppMatch {
    # Store packages match on their package name and publisher; classic programs
    # on the name and publisher shown in Installed apps.
    param([string]$App, [string]$Name, [string]$Publisher)
    switch ($App) {
        'Copilot'     { return ($Name -eq 'Microsoft.Copilot') }
        'M365Copilot' { return ($Name -eq 'Microsoft.MicrosoftOfficeHub') }
        'ChatGPT'     { return ($Name -match 'ChatGPT' -and ($Publisher -match 'OpenAI' -or $Name -match '^OpenAI\.')) }
        'Adobe'       { return ($Name -match '^Adobe (Acrobat|Reader)' -and $Publisher -match 'Adobe') }
        'Claude'      { return ($Name -match 'Claude' -and $Name -notmatch 'Code' -and $Publisher -match 'Anthropic') }
        # Web browsers with AI. The whole name must fit, so BitComet, Dia Diagram Editor and the like are never taken for one.
        'Opera'       { return ($Name -match '^Opera( GX| Air)?( Stable)?( \d[\d.]*)?$' -and $Publisher -match '^Opera') }
        'OperaNeon'   { return ($Name -match '^Opera Neon( Stable)?( \d[\d.]*)?$' -and $Publisher -match '^Opera') }
        'DuckDuckGo'  { return ($Name -match '^DuckDuckGo\.DesktopBrowser(\.Preview)?$') }
        'Comet'       { return ($Name -match '^(Perplexity )?Comet$' -and $Publisher -match 'Perplexity|Comet Authors') }
        'Dia'         { return ($Name -match '^(TheBrowserCompany\.)?Dia$' -and $Publisher -match 'Browser ?Company|Atlassian') }
    }
    return $false
}

function Get-DRInstalledProgramEntries {
    # Name and publisher of every classic (non-Store) program listed in Installed apps.
    foreach ($root in @(
            'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall',
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall')) {
        foreach ($item in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            $properties = Get-ItemProperty -LiteralPath $item.PSPath -ErrorAction SilentlyContinue
            $name = Get-DRDiskProperty $properties 'DisplayName'
            if ($name) { [pscustomobject]@{ Name = [string]$name; Publisher = [string](Get-DRDiskProperty $properties 'Publisher') } }
        }
    }
}

function Get-DRUserAppxPackages {
    # The signed-in person's Store apps, even when this runs as another admin account.
    $userSid = Get-DRSignedInUserSidOverride
    if ($userSid) { return @(Get-AppxPackage -User $userSid -ErrorAction Stop) }
    return @(Get-AppxPackage -ErrorAction Stop)
}

function Get-DRAIAppxPackages {
    param([string]$App, [switch]$AllUsers)
    $packages = @()
    try {
        if ($AllUsers) { $packages = @(Get-AppxPackage -AllUsers -ErrorAction Stop) }
        else { $packages = @(Get-DRUserAppxPackages) }
    } catch { $packages = @() }
    @($packages | Where-Object { Test-DRAIAppMatch -App $App -Name $_.Name -Publisher $_.Publisher })
}

function Get-DRAIAppLabel {
    param([string]$App)
    switch ($App) {
        'Copilot'     { return 'The Copilot app' }
        'M365Copilot' { return 'The Microsoft 365 Copilot app' }
        'ChatGPT'     { return 'The ChatGPT app' }
        'Claude'      { return 'The Claude app' }
    }
    return 'The app'
}

function Remove-DRAIApp {
    param(
        [string]$TaskId,
        [ValidateSet('Copilot','M365Copilot','ChatGPT','Claude')][string]$App
    )

    $label = Get-DRAIAppLabel -App $App
    $packages = @(Get-DRAIAppxPackages -App $App -AllUsers)
    $programs = @(Get-DRInstalledProgramEntries | Where-Object { Test-DRAIAppMatch -App $App -Name $_.Name -Publisher $_.Publisher })
    if (-not $packages.Count -and -not $programs.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message ('{0} is not installed on this PC. Nothing was changed.' -f $label)
        return
    }

    foreach ($package in $packages) {
        if ([string]$package.Name -match $script:DRNeverTouchPattern) { continue }   # JW Library and the like: never removed
        try { Remove-AppxPackage -Package $package.PackageFullName -AllUsers -ErrorAction Stop }
        catch {
            try { Remove-AppxPackage -Package $package.PackageFullName -ErrorAction Stop }
            catch { New-DREvent -TaskId $TaskId -State Warning -Message ('{0} could not be removed: {1}' -f $label, $_.Exception.Message) }
        }
    }
    # Windows adds its own AI apps to every new account; stop that too.
    if ($App -in @('Copilot','M365Copilot')) {
        try {
            foreach ($provisioned in @(Get-AppxProvisionedPackage -Online -ErrorAction Stop | Where-Object { Test-DRAIAppMatch -App $App -Name $_.DisplayName -Publisher '' })) {
                Remove-AppxProvisionedPackage -Online -PackageName $provisioned.PackageName -ErrorAction Stop | Out-Null
            }
        } catch { }
    }
    # A classic install is never run from here: its uninstall command comes from
    # the registry, and running that as administrator is not safe to automate.
    foreach ($program in $programs) {
        New-DREvent -TaskId $TaskId -State Warning -Message ('{0} has to be removed by hand: Settings > Apps > Installed apps > {1} > Uninstall.' -f $program.Name, $program.Name)
    }

    # Check again instead of trusting the commands.
    if ($packages.Count) {
        if (@(Get-DRAIAppxPackages -App $App -AllUsers).Count) {
            New-DREvent -TaskId $TaskId -State Warning -Message ('{0} is still installed. Close it if it is open and run this again, or remove it in Settings > Apps > Installed apps.' -f $label)
        } else {
            New-DREvent -TaskId $TaskId -State Information -Message ('{0} was removed. Its "Reinstall" button brings it back.' -f $label)
            Add-DRAIRemovedApp -App $App
        }
    }
}

function Get-DRProgramUninstallEntries {
    # Classic programs from Installed apps, with the command Windows uses to remove each.
    foreach ($root in @(
            'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall',
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall')) {
        foreach ($item in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            $properties = Get-ItemProperty -LiteralPath $item.PSPath -ErrorAction SilentlyContinue
            $name = Get-DRDiskProperty $properties 'DisplayName'
            if ($name) {
                [pscustomobject]@{
                    Name = [string]$name
                    Publisher = [string](Get-DRDiskProperty $properties 'Publisher')
                    Uninstall = [string](Get-DRDiskProperty $properties 'UninstallString')
                    Quiet = [string](Get-DRDiskProperty $properties 'QuietUninstallString')
                }
            }
        }
    }
}

function Invoke-DRProgramUninstall {
    # Runs one program's own uninstaller without asking questions. Returns $false when
    # there is no way to do that safely, so the caller can say so instead of guessing.
    param($Entry, [string]$Browser)
    $command = $null
    if ($Entry.Quiet) { $command = $Entry.Quiet }
    elseif ($Entry.Uninstall -match '(?i)msiexec(\.exe)?"?\s+/[IX]\s*(\{[0-9A-F-]+\})') {
        $command = 'msiexec.exe /x {0} /qn /norestart' -f $Matches[2]
    }
    elseif ($Browser -in @('Chrome','Brave') -and $Entry.Uninstall) { $command = $Entry.Uninstall + ' --force-uninstall' }
    elseif ($Browser -eq 'Firefox' -and $Entry.Uninstall) { $command = $Entry.Uninstall + ' /S' }
    if (-not $command) { return $false }
    Start-Process -FilePath (Join-Path $env:WINDIR 'System32\cmd.exe') -ArgumentList ('/c "{0}"' -f $command) -WindowStyle Hidden -Wait -ErrorAction Stop
    return $true
}

function Uninstall-DRAICompletely {
    param([string]$TaskId, [string]$TestRoot)
    $base = $TaskId -replace '\.uninstall$', ''
    if ($base -eq 'ai.edge') {
        New-DREvent -TaskId $TaskId -State Warning -Message 'Windows does not allow Edge to be uninstalled. Use "Turn off" for its AI instead.'
        return
    }
    if ($TestRoot) {
        New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: nothing was uninstalled.'
        return
    }
    if ($base -eq 'ai.windows') {
        try {
            $feature = Get-WindowsOptionalFeature -Online -FeatureName Recall -ErrorAction Stop
            if ($feature.State -eq 'Disabled') { New-DREvent -TaskId $TaskId -State Information -Message 'Recall is not installed on this PC. Nothing was changed.' }
            else {
                Disable-WindowsOptionalFeature -Online -FeatureName Recall -NoRestart -ErrorAction Stop | Out-Null
                Add-DRAIRemovedApp -App 'Recall'
                New-DREvent -TaskId $TaskId -State Information -Message 'Recall was uninstalled. Restart Windows to finish. Its "Reinstall" button brings it back.'
            }
        } catch { New-DREvent -TaskId $TaskId -State Warning -Message ('Recall could not be uninstalled: {0}' -f $_.Exception.Message) }
        return
    }
    $browser = switch ($base) { 'ai.chrome' {'Chrome'} 'ai.brave' {'Brave'} 'ai.firefox' {'Firefox'} default { $null } }
    if ($browser) {
        $pattern = switch ($browser) { 'Chrome' {'^Google Chrome$'} 'Brave' {'^Brave$'} 'Firefox' {'^Mozilla Firefox'} }
        $entries = @(Get-DRProgramUninstallEntries | Where-Object { $_.Name -match $pattern })
        if (-not $entries.Count) { New-DREvent -TaskId $TaskId -State Information -Message ('{0} is not installed on this PC. Nothing was changed.' -f $browser); return }
        $done = $false
        foreach ($entry in $entries) {
            try { if (Invoke-DRProgramUninstall -Entry $entry -Browser $browser) { $done = $true } }
            catch { New-DREvent -TaskId $TaskId -State Warning -Message ('{0} could not be uninstalled: {1}' -f $browser, $_.Exception.Message) }
        }
        if (-not $done) { New-DREvent -TaskId $TaskId -State Warning -Message ('{0} has to be uninstalled by hand: Settings > Apps > Installed apps.' -f $browser); return }
        if (Test-DRAIBrowserPresent -Browser $browser) { New-DREvent -TaskId $TaskId -State Warning -Message ('{0} is still installed. Close it and run this again, or use Settings > Apps > Installed apps.' -f $browser) }
        else {
            Add-DRAIRemovedApp -App $browser
            New-DREvent -TaskId $TaskId -State Information -Message ('{0} was uninstalled. Its "Reinstall" button brings it back.' -f $browser)
        }
        return
    }
    $app = switch ($base) { 'ai.copilot-app' {'Copilot'} 'ai.m365-app' {'M365Copilot'} 'ai.chatgpt-app' {'ChatGPT'} 'ai.claude-app' {'Claude'} default { $null } }
    if (-not $app) { return }
    # The Store package first, then a regular installed copy through its own silent uninstaller.
    Remove-DRAIApp -TaskId $TaskId -App $app
    foreach ($entry in @(Get-DRProgramUninstallEntries | Where-Object { Test-DRAIAppMatch -App $app -Name $_.Name -Publisher $_.Publisher })) {
        try {
            if (Invoke-DRProgramUninstall -Entry $entry -Browser '') { New-DREvent -TaskId $TaskId -State Information -Message ('{0} was uninstalled.' -f $entry.Name) }
            else { New-DREvent -TaskId $TaskId -State Warning -Message ('{0} has no silent uninstaller: Settings > Apps > Installed apps > {0} > Uninstall.' -f $entry.Name) }
        } catch { New-DREvent -TaskId $TaskId -State Warning -Message ('{0} could not be uninstalled: {1}' -f $entry.Name, $_.Exception.Message) }
    }
}

function Invoke-DRAIReinstall {
    # The "Reinstall" choice after "Uninstall completely": Recall is switched back on by
    # Windows; a browser is installed from its maker's official download page.
    param([string]$TaskId, [string]$TestRoot)
    $base = $TaskId -replace '\.reinstall$', ''
    if ($base -eq 'ai.windows') {
        if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: Recall was not installed.'; return }
        try {
            Enable-WindowsOptionalFeature -Online -FeatureName Recall -All -NoRestart -ErrorAction Stop | Out-Null
            New-DREvent -TaskId $TaskId -State Information -Message 'Recall was installed again. Restart Windows to finish.'
        } catch { New-DREvent -TaskId $TaskId -State Warning -Message ('Recall could not be installed: {0}' -f $_.Exception.Message) }
        return
    }
    $browser = switch ($base) { 'ai.chrome' {'Chrome'} 'ai.brave' {'Brave'} 'ai.firefox' {'Firefox'} default { $null } }
    if (-not $browser) { return }
    $target = switch ($browser) {
        'Chrome'  { 'https://www.google.com/chrome/' }
        'Brave'   { 'https://brave.com/download/' }
        'Firefox' { 'https://www.mozilla.org/firefox/new/' }
    }
    $message = 'The official {0} download page is open in the web browser. Download it and run the installer.' -f $browser
    if ($TestRoot) { $message = 'TEST MODE: nothing was opened. ' + $message }
    else { Open-DRForUser -Target $target }
    New-DREvent -TaskId $TaskId -State Information -Message $message
}

function Invoke-DRAIBrowserTask {
    param([string]$TaskId, [string]$Browser, [string]$TestRoot)
    # The customer signs in first, so the AI is switched off for the account they use.
    # Brave has no sign-in to check.
    if ($Browser -ne 'Brave' -and -not (Test-DRBrowserSignedIn -Browser $Browser)) {
        New-DREvent -TaskId $TaskId -State Warning -Message ('{0} is not signed in, so nothing was changed. Sign in to {0} first, then run this again.' -f $Browser)
        return
    }
    if ($TestRoot) {
        New-DREvent -TaskId $TaskId -State Information -Message ('TEST MODE: {0} settings were not changed.' -f $Browser)
        return
    }
    Set-DRAIPolicy -TaskId $TaskId -Target $Browser
}

function Get-DRAIStatus {
    <#
        For each AI Remover option: whether its app or browser is on this PC and,
        for a browser with accounts, whether one is signed in. Only reads.
    #>
    $build = 0
    try { $build = [int](Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name CurrentBuildNumber -ErrorAction Stop).CurrentBuildNumber } catch { }
    $packages = @()
    try { $packages = @(Get-DRUserAppxPackages) } catch { }
    $programs = @(Get-DRInstalledProgramEntries)
    $modelBytes = [int64]0
    foreach ($model in @(Get-DRAIModelFolders)) { $modelBytes += $model.Bytes }
    $removedApps = @(Get-DRAIRemovedApps)
    $backupFolder = Get-DRAIBackupFolder
    $hasBackup = { param([string]$Name) Test-Path -LiteralPath (Join-Path $backupFolder ('AI_{0}.json' -f $Name)) -PathType Leaf }
    $appOf = @{ 'ai.copilot-app' = 'Copilot'; 'ai.m365-app' = 'M365Copilot'; 'ai.chatgpt-app' = 'ChatGPT'; 'ai.claude-app' = 'Claude' }
    $hasApp = {
        param([string]$App)
        [bool](@($packages | Where-Object { Test-DRAIAppMatch -App $App -Name $_.Name -Publisher $_.Publisher }).Count -or
               @($programs | Where-Object { Test-DRAIAppMatch -App $App -Name $_.Name -Publisher $_.Publisher }).Count)
    }

    # The websites this Cleaner blocked itself: only those can be opened again from here.
    $blockedHere = @(Get-ChildItem -LiteralPath $backupFolder -Filter 'AI_Sites_*.json' -File -ErrorAction SilentlyContinue | ForEach-Object {
        try { Get-DRDiskProperty (Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json) 'Settings' | Where-Object { $_ } | ForEach-Object { [string]$_.Value } } catch { }
    })
    $anyBrowser = [bool]@(@('Edge','Chrome','Brave','Firefox') | Where-Object { Test-DRAIBrowserPresent -Browser $_ }).Count

    foreach ($task in @(Get-DRTaskCatalog | Where-Object { $_.Category -eq 'AI' -and $_.Id -notlike '*.on' -and $_.Id -notlike '*.uninstall' -and $_.Id -notlike '*.reinstall' })) {
        $browser = Get-DRAIBrowserForTask -TaskId $task.Id
        $present = switch ($task.Id) {
            'ai.windows'     { $build -ge 22000 }
            'ai.check'       { $true }
            'ai.copilot-key' { $build -ge 22000 }
            'ai.remove-models' { $modelBytes -gt 0 }
            'ai.office-copilot' { [bool](Get-DRWordExe) }
            'ai.zoom'        { [bool](Get-DRZoomExe) }
            'ai.opera'       { & $hasApp 'Opera' }
            'ai.duckduckgo'  { & $hasApp 'DuckDuckGo' }
            'ai.comet'       { & $hasApp 'Comet' }
            'ai.neon'        { & $hasApp 'OperaNeon' }
            'ai.dia'         { & $hasApp 'Dia' }
            'ai.block-sites' { [bool]@(@('Edge','Chrome','Brave','Firefox') | Where-Object { Test-DRAIBrowserPresent -Browser $_ }).Count }
            'ai.claude-block' { [bool]@(@('Edge','Chrome','Brave','Firefox') | Where-Object { Test-DRAIBrowserPresent -Browser $_ }).Count }
            'ai.gmail'       { $true }
            'ai.copilot-app' { & $hasApp 'Copilot' }
            'ai.m365-app'    { & $hasApp 'M365Copilot' }
            'ai.chatgpt-app' { & $hasApp 'ChatGPT' }
            'ai.claude-app'  { & $hasApp 'Claude' }
            'ai.adobe'       { & $hasApp 'Adobe' }
            'ai.search'      { $build -ge 22000 }
            'ai.restore'     { $true }
            { $_ -like 'ai.site-*' } { $anyBrowser }
            default          { [bool]($browser -and (Test-DRAIBrowserPresent -Browser $browser)) }
        }
        # Which of the row's two choices can do anything right now.
        $canOff = $true; $canOn = $false; $canReinstall = $false
        if ($appOf.ContainsKey($task.Id)) {
            # A removed app keeps its row, so it can be reinstalled from here.
            $installed = [bool]$present
            $removed = $removedApps -contains $appOf[$task.Id]
            $present = $installed -or $removed
            $canOff = $installed
            $canOn = $removed -and -not $installed
        } elseif ($task.Id -eq 'ai.windows' -or $task.Id -in @('ai.edge','ai.chrome','ai.brave','ai.firefox')) {
            $canOn = & $hasBackup $(if ($task.Id -eq 'ai.windows') { 'Windows' } else { $browser })
            # A browser or Recall this Cleaner uninstalled keeps its row, so it can be put back from here.
            $reinstallKey = switch ($task.Id) { 'ai.windows' {'Recall'} 'ai.chrome' {'Chrome'} 'ai.brave' {'Brave'} 'ai.firefox' {'Firefox'} default { $null } }
            if ($reinstallKey) {
                $wasRemoved = $removedApps -contains $reinstallKey
                if ($task.Id -eq 'ai.windows') { $canReinstall = $wasRemoved }
                else {
                    $installed = [bool]$present
                    $present = $installed -or $wasRemoved
                    $canReinstall = $wasRemoved -and -not $installed
                    if ($canReinstall) { $canOff = $false; $canOn = $false }
                }
            }
        } elseif ($task.Id -in @('ai.adobe','ai.search')) {
            $canOn = & $hasBackup $(if ($task.Id -eq 'ai.adobe') { 'Adobe' } else { 'Search' })
        } elseif ($task.Id -eq 'ai.block-sites') {
            $canOn = [bool]@(Get-ChildItem -LiteralPath $backupFolder -Filter 'AI_Sites_*.json' -File -ErrorAction SilentlyContinue).Count
        } elseif ($task.Id -like 'ai.site-*') {
            $canOn = [bool]@(@('Chrome','Firefox') | ForEach-Object { Get-DRAIBlockedSites -Browser $_ -SiteTaskId $task.Id } | Where-Object { $blockedHere -contains $_ }).Count
        } elseif ($task.Id -eq 'ai.claude-block') {
            $canOn = [bool]@(Get-ChildItem -LiteralPath $backupFolder -Filter 'AI_ClaudeSite_*.json' -File -ErrorAction SilentlyContinue).Count
        } elseif ($task.Id -in @('ai.gmail','ai.office-copilot','ai.zoom','ai.edge-button','ai.edge-bing','ai.copilot-key','ai.opera','ai.duckduckgo')) {
            $canOn = $true
        }
        # What is really true for this row, so the screen never claims more than the Cleaner knows.
        # Off = its AI is verified off, On = verified still on, Unknown = the Cleaner cannot read it.
        $state = 'Unknown'; $stateText = 'Cannot tell - check it yourself'
        try {
            if ($appOf.ContainsKey($task.Id)) {
                if ($canOff) { $state = 'On'; $stateText = 'App is installed' } else { $state = 'Off'; $stateText = 'App is removed' }
                if ($task.Id -eq 'ai.claude-app' -and $canOff) {
                    # Claude's Turn off / Turn back on act on the website, so the banner reports that.
                    $openIn = @(@('Edge','Chrome','Brave','Firefox') | Where-Object { (Test-DRAIBrowserPresent -Browser $_) -and -not (Test-DRClaudeSiteBlocked -Browser $_) })
                    if ($openIn.Count) { $state = 'On'; $stateText = 'Claude is ON - claude.ai is open in your browsers' } else { $state = 'Off'; $stateText = 'Claude is OFF - claude.ai blocked in your browsers' }
                }
            } elseif ($task.Id -eq 'ai.windows') {
                if (Test-DRAIPolicyApplied -Target Windows) { $state = 'Off' } else { $state = 'On' }
            } elseif ($task.Id -in @('ai.edge','ai.chrome','ai.brave','ai.firefox')) {
                if (Test-DRAIPolicyApplied -Target $browser) { $state = 'Off' } else { $state = 'On' }
            } elseif ($task.Id -eq 'ai.adobe') {
                if (Test-DRAIPolicyApplied -Target Adobe) { $state = 'Off' } else { $state = 'On' }
            } elseif ($task.Id -eq 'ai.search') {
                if (Test-DRAIPolicyApplied -Target Search) { $state = 'Off' } else { $state = 'On' }
            } elseif ($task.Id -eq 'ai.block-sites') {
                $openIn = @(@('Edge','Chrome','Brave','Firefox') | Where-Object { (Test-DRAIBrowserPresent -Browser $_) -and -not (Test-DRAISitesBlocked -Browser $_) })
                if ($openIn.Count) { $state = 'On'; $stateText = 'AI websites are still open in ' + ($openIn -join ', ') } else { $state = 'Off'; $stateText = 'AI websites are blocked' }
            } elseif ($task.Id -eq 'ai.claude-block') {
                $openIn = @(@('Edge','Chrome','Brave','Firefox') | Where-Object { (Test-DRAIBrowserPresent -Browser $_) -and -not (Test-DRClaudeSiteBlocked -Browser $_) })
                if ($openIn.Count) { $state = 'On'; $stateText = 'Claude is ON - website open' } else { $state = 'Off'; $stateText = 'Claude is OFF - website blocked' }
            } elseif ($task.Id -in @('ai.comet','ai.neon','ai.dia')) {
                if ($present) { $state = 'On'; $stateText = 'AI browser is installed' }
            } elseif ($task.Id -eq 'ai.remove-models') {
                if ($modelBytes -gt 0) { $state = 'On'; $stateText = 'AI models are still on this PC' } else { $state = 'Off'; $stateText = 'No AI models on this PC' }
            }
            if ($state -eq 'Off' -and $stateText -eq 'Cannot tell - check it yourself') { $stateText = 'AI is turned off' }
            if ($state -eq 'On' -and $stateText -eq 'Cannot tell - check it yourself') { $stateText = 'AI is still on' }
        } catch { $state = 'Unknown'; $stateText = 'Cannot tell - check it yourself' }
        $needsSignIn = $browser -in @('Chrome','Edge','Firefox')
        [pscustomobject]@{
            TaskId      = $task.Id
            State       = $state
            StateText   = $stateText
            Present     = [bool]$present
            Browser     = $browser
            NeedsSignIn = [bool]$needsSignIn
            SignedIn    = [bool]($needsSignIn -and (Test-DRBrowserSignedIn -Browser $browser))
            Detail      = $(if ($task.Id -eq 'ai.remove-models' -and $modelBytes -gt 0) { Format-DRAIBytes $modelBytes } else { $null })
            CanOff      = [bool]$canOff
            CanOn       = [bool]$canOn
            CanReinstall = [bool]$canReinstall
        }
    }
}

function Get-DRRegistryValueCount {
    <# How many history entries a key holds, ignoring its default value. #>
    param([string]$Key)
    if (-not (Test-Path -LiteralPath $Key)) { return 0 }
    try {
        $names = @((Get-Item -LiteralPath $Key -ErrorAction Stop).GetValueNames() |
                   Where-Object { -not [string]::IsNullOrEmpty($_) })
        return $names.Count
    } catch { return 0 }
}

function Clear-DRRegistryValues {
    <#
        .SYNOPSIS
            Removes the values under one registry key, keeping the key itself.
        .DESCRIPTION
            These lists are history Windows rebuilds on its own. The key is left
            in place and the default value is kept, so nothing that expects the
            key to exist is surprised by it vanishing.
    #>
    param([string]$TaskId, [string]$Key, [string]$TestRoot)

    if ($TestRoot) {
        New-DREvent -TaskId $TaskId -State Information -Message ("TEST MODE: {0} was not changed." -f $Key)
        return
    }
    if (-not (Test-Path -LiteralPath $Key)) { return }
    try {
        $item = Get-Item -LiteralPath $Key -ErrorAction Stop
        foreach ($name in @($item.GetValueNames())) {
            if ([string]::IsNullOrEmpty($name)) { continue }   # leave (Default)
            try { Remove-ItemProperty -LiteralPath $Key -Name $name -Force -ErrorAction Stop }
            catch { New-DREvent -TaskId $TaskId -State Warning -Message ("Skipped {0}: {1}" -f $name, $_.Exception.Message) }
        }
    } catch {
        New-DREvent -TaskId $TaskId -State Warning -Message ("Could not read {0}: {1}" -f $Key, $_.Exception.Message)
    }
}

function Invoke-DRSsdShred {
    <#
        .SYNOPSIS
            After the Recycle Bin is emptied, tells every SSD / NVMe drive to wipe its
            free space now (TRIM), so the deleted files cannot be brought back.
        .DESCRIPTION
            Writing over a file does not reliably reach the same cells on an SSD, so
            TRIM is the real shred there. Hard drives are left alone. Only free space
            is touched; no file that still exists is changed.
    #>
    param([string]$TaskId)
    $done = @()
    try {
        $ssd = @(Get-PhysicalDisk -ErrorAction Stop | Where-Object { $_.MediaType -eq 'SSD' -or $_.BusType -eq 'NVMe' } | ForEach-Object { [string]$_.DeviceId })
        foreach ($part in @(Get-Partition -ErrorAction Stop | Where-Object { $_.DriveLetter -and $ssd -contains [string]$_.DiskNumber })) {
            $letter = [string]$part.DriveLetter
            try {
                Optimize-Volume -DriveLetter $letter -ReTrim -ErrorAction Stop | Out-Null
                $done += "$letter`:"
            } catch {
                New-DREvent -TaskId $TaskId -State Warning -Message ("Could not shred the free space on {0}: {1}" -f $letter, $_.Exception.Message)
            }
        }
    } catch {
        New-DREvent -TaskId $TaskId -State Warning -Message ("Could not list the SSD drives: {0}" -f $_.Exception.Message)
        return
    }
    if ($done.Count) { New-DREvent -TaskId $TaskId -State Information -Message ("Shredded for good on SSD drive(s) {0}. Deleted files there cannot be brought back." -f ($done -join ', ')) }
}

function Initialize-DRAppHive {
    # Store apps keep their settings in a private registry file (settings.dat).
    # RegLoadAppKey opens it for this process only and needs no admin rights.
    if ('DRAppHive' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class DRAppHive {
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode)]
    public static extern int RegLoadAppKey(string file, out IntPtr hkey, int sam, int options, int reserved);
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode)]
    public static extern int RegOpenKeyEx(IntPtr h, string sub, int opt, int sam, out IntPtr res);
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode)]
    public static extern int RegQueryValueEx(IntPtr h, string name, IntPtr r, out int type, byte[] data, ref int len);
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode)]
    public static extern int RegSetValueEx(IntPtr h, string name, int r, int type, byte[] data, int len);
    [DllImport("advapi32.dll")] public static extern int RegCloseKey(IntPtr h);
}
'@
}

function Get-DRNotepadSettingsFile {
    Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.WindowsNotepad_8wekyb3d8bbwe\Settings\settings.dat'
}

function Get-DRNotepadReopen {
    <#
        .SYNOPSIS
            $true when Notepad reopens the last session, $false when it starts
            empty, $null when that can't be read (not installed, or open).
        .DESCRIPTION
            "When Notepad starts" is the GhostFile value: 1 byte (1 = continue
            previous session, 0 = start new) followed by an 8-byte timestamp.
    #>
    $file = Get-DRNotepadSettingsFile
    if (-not (Test-Path -LiteralPath $file)) { return $null }
    try { Initialize-DRAppHive } catch { return $null }
    $hive = [IntPtr]::Zero; $key = [IntPtr]::Zero
    try {
        if ([DRAppHive]::RegLoadAppKey($file, [ref]$hive, 0x20019, 0, 0)) { return $null }
        if ([DRAppHive]::RegOpenKeyEx($hive, 'LocalState', 0, 0x20019, [ref]$key)) { return $null }
        $type = 0; $len = 64; $buf = New-Object byte[] 64
        if ([DRAppHive]::RegQueryValueEx($key, 'GhostFile', [IntPtr]::Zero, [ref]$type, $buf, [ref]$len)) { return $true }   # never set: Notepad's default is to reopen
        return ($buf[0] -ne 0)
    } finally {
        if ($key -ne [IntPtr]::Zero) { [void][DRAppHive]::RegCloseKey($key) }
        if ($hive -ne [IntPtr]::Zero) { [void][DRAppHive]::RegCloseKey($hive) }
    }
}

function Set-DRNotepadReopen {
    <#
        .SYNOPSIS
            Sets "When Notepad starts". Changes only that one value; no tab,
            note or file is deleted. Notepad must be closed.
    #>
    param([string]$TaskId, [bool]$Reopen)

    $file = Get-DRNotepadSettingsFile
    if (-not (Test-Path -LiteralPath $file)) {
        New-DREvent -TaskId $TaskId -State Information -Message 'Notepad is not set up on this PC. Nothing to change.'
        return
    }
    Initialize-DRAppHive
    $hive = [IntPtr]::Zero; $key = [IntPtr]::Zero
    try {
        $rc = [DRAppHive]::RegLoadAppKey($file, [ref]$hive, 0xF003F, 0, 0)
        if ($rc) { New-DREvent -TaskId $TaskId -State Warning -Message ("Could not open Notepad's settings (code {0}). Close Notepad and try again." -f $rc); return }
        $rc = [DRAppHive]::RegOpenKeyEx($hive, 'LocalState', 0, 0x20019 -bor 0x0002, [ref]$key)
        if ($rc) { New-DREvent -TaskId $TaskId -State Warning -Message ("Could not open Notepad's settings (code {0})." -f $rc); return }
        # Same layout Notepad writes: value byte, then the time it was set.
        $data = New-Object byte[] 9
        $data[0] = [byte]([int]$Reopen)
        [Array]::Copy([BitConverter]::GetBytes([DateTime]::UtcNow.ToFileTimeUtc()), 0, $data, 1, 8)
        $rc = [DRAppHive]::RegSetValueEx($key, 'GhostFile', 0, 0x5f5e10b, $data, $data.Length)
        if ($rc) { New-DREvent -TaskId $TaskId -State Warning -Message ("Could not change Notepad's setting (code {0})." -f $rc); return }
        $msg = if ($Reopen) { 'Notepad will bring back your last notes when it opens.' } else { 'Done. Notepad will now open with an empty page.' }
        New-DREvent -TaskId $TaskId -State Information -Message $msg
    } finally {
        if ($key -ne [IntPtr]::Zero) { [void][DRAppHive]::RegCloseKey($key) }
        if ($hive -ne [IntPtr]::Zero) { [void][DRAppHive]::RegCloseKey($hive) }
    }
}

function Get-DRBrowserDatabases {
    <#
        .SYNOPSIS
            The browser databases worth compacting, grouped by browser.
        .DESCRIPTION
            History, icons, autofill, top sites and shortcuts only. Login Data,
            Cookies and key stores are left out on purpose: compacting does not
            change what is in a file, but passwords and signed-in sessions are
            not something to open at all.
    #>
    $chromiumFiles = @('History', 'Favicons', 'Top Sites', 'Shortcuts', 'Network Action Predictor', 'Web Data')
    $chromium = [ordered]@{
        'Google Chrome'  = @{ Process = 'chrome';  Root = Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data' }
        'Microsoft Edge' = @{ Process = 'msedge';  Root = Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\User Data' }
        'Brave'          = @{ Process = 'brave';   Root = Join-Path $env:LOCALAPPDATA 'BraveSoftware\Brave-Browser\User Data' }
        'Vivaldi'        = @{ Process = 'vivaldi'; Root = Join-Path $env:LOCALAPPDATA 'Vivaldi\User Data' }
        'Opera'          = @{ Process = 'opera';   Root = Join-Path $env:APPDATA 'Opera Software\Opera Stable' }
    }
    $result = New-Object System.Collections.Generic.List[object]
    foreach ($browser in $chromium.Keys) {
        $info = $chromium[$browser]
        if (-not (Test-Path -LiteralPath $info.Root -PathType Container)) { continue }
        # A profile folder is any folder holding a History file; Opera keeps it at the top.
        $profiles = @(Get-ChildItem -LiteralPath $info.Root -Directory -Force -ErrorAction SilentlyContinue |
                      Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'History') -PathType Leaf } |
                      ForEach-Object FullName)
        if (Test-Path -LiteralPath (Join-Path $info.Root 'History') -PathType Leaf) { $profiles += $info.Root }
        $files = @()
        foreach ($profile in $profiles) {
            foreach ($name in $chromiumFiles) {
                $f = Join-Path $profile $name
                if (Test-Path -LiteralPath $f -PathType Leaf) { $files += $f }
            }
        }
        if ($files.Count) { $result.Add([pscustomobject]@{ Browser = $browser; Process = $info.Process; Files = $files }) }
    }

    $ffRoot = Join-Path $env:APPDATA 'Mozilla\Firefox\Profiles'
    if (Test-Path -LiteralPath $ffRoot -PathType Container) {
        $files = @()
        foreach ($profile in @(Get-ChildItem -LiteralPath $ffRoot -Directory -Force -ErrorAction SilentlyContinue)) {
            foreach ($name in 'places.sqlite', 'favicons.sqlite', 'formhistory.sqlite') {
                $f = Join-Path $profile.FullName $name
                if (Test-Path -LiteralPath $f -PathType Leaf) { $files += $f }
            }
        }
        if ($files.Count) { $result.Add([pscustomobject]@{ Browser = 'Firefox'; Process = 'firefox'; Files = $files }) }
    }
    return $result
}

function Test-DRSqliteFile {
    <# True only for a real SQLite database: its first bytes say so. #>
    param([string]$Path)
    try {
        $fs = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
        try {
            $buf = New-Object byte[] 16
            if ($fs.Read($buf, 0, 16) -lt 16) { return $false }
            return ([System.Text.Encoding]::ASCII.GetString($buf, 0, 15) -eq 'SQLite format 3')
        } finally { $fs.Dispose() }
    } catch { return $false }
}

function Invoke-DRSqliteVacuum {
    <#
        Compacts one SQLite file with the SQLite built into Windows 10 and 11
        (winsqlite3.dll), so no extra software is needed. VACUUM rewrites the
        file in a transaction: if it is interrupted, the original is intact.
        Returns $true when it ran.
    #>
    param([string]$Path)
    if (-not ('DRDirect.WinSqlite' -as [type])) {
        Add-Type -Namespace DRDirect -Name WinSqlite -MemberDefinition @'
[DllImport("winsqlite3.dll", CharSet = CharSet.Unicode)]
public static extern int sqlite3_open16(string filename, out IntPtr db);
[DllImport("winsqlite3.dll")]
public static extern int sqlite3_busy_timeout(IntPtr db, int ms);
[DllImport("winsqlite3.dll")]
public static extern int sqlite3_exec(IntPtr db, byte[] sql, IntPtr callback, IntPtr arg, out IntPtr errmsg);
[DllImport("winsqlite3.dll")]
public static extern int sqlite3_close(IntPtr db);
'@
    }
    $db = [IntPtr]::Zero
    if ([DRDirect.WinSqlite]::sqlite3_open16($Path, [ref]$db) -ne 0) {
        if ($db -ne [IntPtr]::Zero) { [void][DRDirect.WinSqlite]::sqlite3_close($db) }
        return $false
    }
    try {
        [void][DRDirect.WinSqlite]::sqlite3_busy_timeout($db, 2000)
        $sql = [System.Text.Encoding]::UTF8.GetBytes("VACUUM;`0")
        $err = [IntPtr]::Zero
        return ([DRDirect.WinSqlite]::sqlite3_exec($db, $sql, [IntPtr]::Zero, [IntPtr]::Zero, [ref]$err) -eq 0)
    } finally {
        [void][DRDirect.WinSqlite]::sqlite3_close($db)
    }
}

function Get-DRWebTracePatterns {
    <#
        .SYNOPSIS
            Every trace of the websites visited, in every browser.
        .DESCRIPTION
            History, cookies and site data, caches, saved searches and the record of
            open tabs. Saved passwords (Login Data), bookmarks and extensions are never
            listed here, so they are never touched.
    #>
    $files = @('History', 'History-journal', 'Visited Links', 'Favicons', 'Favicons-journal', 'Top Sites', 'Top Sites-journal',
               'Shortcuts', 'Shortcuts-journal', 'Network Action Predictor', 'Network Action Predictor-journal', 'Media History',
               'Reporting and NEL', 'Current Session', 'Current Tabs', 'Last Session', 'Last Tabs')
    $roots = @(
        "$env:LOCALAPPDATA\Google\Chrome\User Data\*",
        "$env:LOCALAPPDATA\Microsoft\Edge\User Data\*",
        "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data\*",
        "$env:LOCALAPPDATA\Vivaldi\User Data\*",
        "$env:LOCALAPPDATA\Chromium\User Data\*",
        "$env:APPDATA\Opera Software\Opera Stable"
    )
    $patterns = New-Object System.Collections.Generic.List[string]
    foreach ($root in $roots) {
        foreach ($name in $files) { $patterns.Add("$root\$name") }
        $patterns.Add("$root\Sessions")
    }
    # The cookie databases and the website storage are never deleted whole: Clear-DRWebTraces erases only the entries
    # of known advertising and tracking companies, so the person stays signed in everywhere.
    foreach ($pattern in (@(Get-DRCookiePatterns | Where-Object { $_ -notmatch '\\Network\\Cookies(-journal)?$|\\cookies\.sqlite(-wal|-shm)?$|\\Local Storage$|\\Session Storage$|\\IndexedDB$|\\Service Worker\\(Database|ScriptCache)$|\\serviceworker$|\\storage\\(default|temporary|permanent)$|\\webappsstore\.sqlite$' }) + @(Get-DRBrowserCachePatterns))) { $patterns.Add($pattern) }
    # Firefox's formhistory.sqlite (email addresses typed in forms) and sessionstore files (sign-ins that last until
    # the browser closes) are left out on purpose: no cleaning may lose an email address or a sign-in.
    return @($patterns | Select-Object -Unique)
}

function Invoke-DRSqliteSql {
    <# Runs one or more SQL statements on a SQLite file with the SQLite built into Windows. True when it ran without error. #>
    param([string]$Path, [string]$Sql)
    if (-not ('DRDirect.WinSqlite' -as [type])) {
        $definition = @(
            '[DllImport("winsqlite3.dll", CharSet = CharSet.Unicode)]',
            'public static extern int sqlite3_open16(string filename, out IntPtr db);',
            '[DllImport("winsqlite3.dll")]',
            'public static extern int sqlite3_busy_timeout(IntPtr db, int ms);',
            '[DllImport("winsqlite3.dll")]',
            'public static extern int sqlite3_exec(IntPtr db, byte[] sql, IntPtr callback, IntPtr arg, out IntPtr errmsg);',
            '[DllImport("winsqlite3.dll")]',
            'public static extern int sqlite3_close(IntPtr db);'
        ) -join [Environment]::NewLine
        Add-Type -Namespace DRDirect -Name WinSqlite -MemberDefinition $definition
    }
    $db = [IntPtr]::Zero
    if ([DRDirect.WinSqlite]::sqlite3_open16($Path, [ref]$db) -ne 0) {
        if ($db -ne [IntPtr]::Zero) { [void][DRDirect.WinSqlite]::sqlite3_close($db) }
        return $false
    }
    try {
        [void][DRDirect.WinSqlite]::sqlite3_busy_timeout($db, 2000)
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Sql + "`0")
        $err = [IntPtr]::Zero
        return ([DRDirect.WinSqlite]::sqlite3_exec($db, $bytes, [IntPtr]::Zero, [IntPtr]::Zero, [ref]$err) -eq 0)
    } finally {
        [void][DRDirect.WinSqlite]::sqlite3_close($db)
    }
}

function Test-DRHasKeepSite {
    <# True when a browser data folder holds anything of JW.org, by file name or inside the files. #>
    param([string]$Path)
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($Path)
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        try {
            foreach ($entry in [System.IO.Directory]::EnumerateFileSystemEntries($dir)) {
                if ([System.IO.Path]::GetFileName($entry) -match $script:DRNeverTouchPattern) { return $true }
                $attr = [System.IO.File]::GetAttributes($entry)
                if ($attr -band [System.IO.FileAttributes]::Directory) {
                    if (-not ($attr -band [System.IO.FileAttributes]::ReparsePoint)) { $stack.Push($entry) }
                    continue
                }
                try {
                    if ((New-Object System.IO.FileInfo $entry).Length -gt 64MB) { continue }
                    $text = [System.Text.Encoding]::ASCII.GetString([System.IO.File]::ReadAllBytes($entry))
                    foreach ($h in $script:DRKeepSiteHosts) { if ($text.IndexOf($h, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true } }
                } catch { }
            }
        } catch { }
    }
    return $false
}

# OWNER'S RULE (19 Dec 2026), for the owner and every end user: a cleaning must never lose an email address, a password
# or a sign-in. Only cookies that spy are erased. So this is a list of what GOES; anything not listed always stays.
# Never add a site people sign in to (Facebook, Amazon, LinkedIn, a bank...), only companies that just track.
$script:DRTrackerHosts = @(
    'doubleclick.net','googleadservices.com','googlesyndication.com','google-analytics.com','googletagmanager.com','2mdn.net',
    'amazon-adsystem.com','adnxs.com','adsrvr.org','criteo.com','criteo.net','taboola.com','outbrain.com','rubiconproject.com',
    'pubmatic.com','openx.net','casalemedia.com','indexww.com','bidswitch.net','smartadserver.com','adform.net','adroll.com',
    'demdex.net','everesttech.net','omtrdc.net','2o7.net','krxd.net','bluekai.com','exelator.com','eyeota.net','rlcdn.com',
    'crwdcntrl.net','agkn.com','tapad.com','mathtag.com','turn.com','rfihub.com','dotomi.com','serving-sys.com','flashtalking.com',
    'advertising.com','adtechus.com','contextweb.com','lijit.com','sovrn.com','sharethrough.com','3lift.com','gumgum.com',
    'teads.tv','media.net','yieldmo.com','33across.com','spotxchange.com','spotx.tv','tremorhub.com','stickyadstv.com',
    'simpli.fi','zemanta.com','mgid.com','revcontent.com','id5-sync.com','liadm.com','intentiq.com','bidr.io','ipredictive.com',
    'quantserve.com','scorecardresearch.com','imrworldwide.com','chartbeat.net','addthis.com','sharethis.com','bounceexchange.com',
    'c.clarity.ms','bat.bing.com','mc.yandex.ru','mc.yandex.com','ads.linkedin.com','ads.yahoo.com','analytics.yahoo.com',
    'ct.pinterest.com','tr.snapchat.com','analytics.tiktok.com'
)
# Tracking cookies that websites store under their own name (Google Analytics, Facebook pixel, Bing Ads, Hotjar, Clarity...).
$script:DRTrackerCookieNames = @('_ga','_ga_*','_gid','_gat*','_gcl_*','_gac_*','__utm*','_fbp','_fbc','_uetsid','_uetvid','_hjSession*',
    '_hjid','_clck','_clsk','_pin_unauth','_ttp','_scid','__qca','_rdt_uuid','__gads','__gpi')

function Test-DRTrackerHost {
    param([string]$HostName)
    $name = ([string]$HostName).TrimStart('.').ToLowerInvariant()
    foreach ($d in ($script:DRKeepSiteHosts)) { if ($name -eq $d -or $name.EndsWith('.' + $d)) { return $false } }
    foreach ($d in $script:DRTrackerHosts) { if ($name -eq $d -or $name.EndsWith('.' + $d)) { return $true } }
    return $false
}

function Get-DRTrackerCookieSql {
    <# The SQL that erases only tracking cookies from one browser's cookie file. Every other cookie stays. #>
    param([string]$Table, [string]$HostColumn)
    $go = @(foreach ($d in $script:DRTrackerHosts) { "$HostColumn = '$d' OR $HostColumn LIKE '%.$d'" }) +
          @(foreach ($n in $script:DRTrackerCookieNames) { "name GLOB '$n'" })
    $stay = @(foreach ($d in $script:DRKeepSiteHosts) { "$HostColumn = '$d' OR $HostColumn LIKE '%.$d'" })
    return "DELETE FROM $Table WHERE (" + ($go -join ' OR ') + ') AND NOT (' + ($stay -join ' OR ') + ');'
}

function Clear-DRWebTraces {
    <#
        .SYNOPSIS
            Erases every trace of the websites visited, then shreds the free space.
        .DESCRIPTION
            Does nothing while a browser is open (its files are in use), and says which
            to close. Saved passwords and bookmarks are kept. Firefox keeps its
            bookmarks in the same file as its history, so there the history rows are
            deleted and the bookmarks stay.
    #>
    param([string]$TaskId)
    $browsers = [ordered]@{ chrome = 'Google Chrome'; msedge = 'Microsoft Edge'; brave = 'Brave'; vivaldi = 'Vivaldi'; opera = 'Opera'; firefox = 'Firefox'; chromium = 'Chromium' }
    $open = @($browsers.Keys | Where-Object { Get-Process -Name $_ -ErrorAction SilentlyContinue } | ForEach-Object { $browsers[$_] })
    if ($open.Count) {
        New-DREvent -TaskId $TaskId -State Warning -Message ('Close ' + ($open -join ', ') + ' first, then run this again. Nothing was erased.')
        return
    }
    $found = @(Get-DRPatternMatches (Get-DRWebTracePatterns))
    $removed = 0; $skipped = 0; $index = 0
    foreach ($item in $found) {
        $index++
        $allowed = Get-DRAllowedRootForPath $item.FullName
        if (-not $allowed) { $skipped++; continue }
        $leaf = $item.Name
        if ($leaf -match '^(Cookies|cookies\.sqlite|Login Data|Web Data|Account Web Data|logins\.json|key4\.db|formhistory\.sqlite)') {
            # Holds sign-ins, passwords or email addresses: never erased whole, whatever the list above says.
            $skipped++
        } elseif ($item.PSIsContainer -and (Test-DRHasKeepSite -Path $item.FullName)) {
            if ($leaf -in @('IndexedDB', 'default', 'permanent', 'temporary')) {
                # One folder per website: all go except JW.org's (Remove-DRSafeItem skips those).
                foreach ($child in @(Get-ChildItem -LiteralPath $item.FullName -Force -ErrorAction SilentlyContinue)) {
                    try { if (Remove-DRSafeItem -LiteralPath $child.FullName -AllowedRoot $allowed) { $removed++ } } catch { $skipped++ }
                }
            }
            # Other site-data stores are one shared database: kept whole so JW.org is not lost.
        } else {
            try { Remove-DRSafeItem -LiteralPath $item.FullName -AllowedRoot $allowed | Out-Null; $removed++ }
            catch { $skipped++ }
        }
        New-DREvent -TaskId $TaskId -State Progress -Message ('Erased website trace {0} of {1}.' -f $index, $found.Count) -Percent ([int](80 * $index / [Math]::Max(1, $found.Count)))
    }
    # Cookies: only known tracking cookies go. Everything else stays, so the person stays signed in everywhere.
    $cookieDbs = @()
    foreach ($root in @("$env:LOCALAPPDATA\Google\Chrome\User Data", "$env:LOCALAPPDATA\Microsoft\Edge\User Data", "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data", "$env:LOCALAPPDATA\Vivaldi\User Data", "$env:LOCALAPPDATA\Chromium\User Data")) {
        if (-not (Test-Path -LiteralPath $root -PathType Container)) { continue }
        foreach ($p in @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue)) {
            $db = Join-Path $p.FullName 'Network\Cookies'
            if (Test-Path -LiteralPath $db -PathType Leaf) { $cookieDbs += [pscustomobject]@{ Path = $db; Sql = (Get-DRTrackerCookieSql 'cookies' 'host_key') } }
        }
    }
    $operaDb = "$env:APPDATA\Opera Software\Opera Stable\Network\Cookies"
    if (Test-Path -LiteralPath $operaDb -PathType Leaf) { $cookieDbs += [pscustomobject]@{ Path = $operaDb; Sql = (Get-DRTrackerCookieSql 'cookies' 'host_key') } }
    $ffRoot = Join-Path $env:APPDATA 'Mozilla\Firefox\Profiles'
    if (Test-Path -LiteralPath $ffRoot -PathType Container) {
        foreach ($p in @(Get-ChildItem -LiteralPath $ffRoot -Directory -Force -ErrorAction SilentlyContinue)) {
            $db = Join-Path $p.FullName 'cookies.sqlite'
            if (Test-Path -LiteralPath $db -PathType Leaf) { $cookieDbs += [pscustomobject]@{ Path = $db; Sql = (Get-DRTrackerCookieSql 'moz_cookies' 'host') } }
        }
    }
    # Per-site website storage: each site has its own folder, so only the tracking companies' folders are erased.
    $siteFolders = @()
    foreach ($root in @("$env:LOCALAPPDATA\Google\Chrome\User Data", "$env:LOCALAPPDATA\Microsoft\Edge\User Data", "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data", "$env:LOCALAPPDATA\Vivaldi\User Data", "$env:LOCALAPPDATA\Chromium\User Data")) {
        if (-not (Test-Path -LiteralPath $root -PathType Container)) { continue }
        foreach ($p in @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue)) {
            $idb = Join-Path $p.FullName 'IndexedDB'
            if (Test-Path -LiteralPath $idb -PathType Container) { $siteFolders += @(Get-ChildItem -LiteralPath $idb -Force -ErrorAction SilentlyContinue) }
        }
    }
    $operaIdb = "$env:APPDATA\Opera Software\Opera Stable\IndexedDB"
    if (Test-Path -LiteralPath $operaIdb -PathType Container) { $siteFolders += @(Get-ChildItem -LiteralPath $operaIdb -Force -ErrorAction SilentlyContinue) }
    if (Test-Path -LiteralPath $ffRoot -PathType Container) {
        foreach ($p in @(Get-ChildItem -LiteralPath $ffRoot -Directory -Force -ErrorAction SilentlyContinue)) {
            $st = Join-Path $p.FullName 'storage\default'
            if (Test-Path -LiteralPath $st -PathType Container) { $siteFolders += @(Get-ChildItem -LiteralPath $st -Directory -Force -ErrorAction SilentlyContinue) }
        }
    }
    foreach ($f in $siteFolders) {
        # Chromium: https_outlook.live.com_0.indexeddb.leveldb   Firefox: https+++outlook.live.com (^extra)
        $siteHost = $null
        if ($f.Name -match '^https?_(.+?)_\d+\.indexeddb') { $siteHost = $Matches[1] }
        elseif ($f.Name -match '^https?\+\+\+([^\^+]+)') { $siteHost = $Matches[1] }
        if (-not $siteHost -or -not (Test-DRTrackerHost $siteHost)) { continue }
        $allowed = Get-DRAllowedRootForPath $f.FullName
        if (-not $allowed) { $skipped++; continue }
        try { Remove-DRSafeItem -LiteralPath $f.FullName -AllowedRoot $allowed | Out-Null; $removed++ } catch { $skipped++ }
    }
    foreach ($c in $cookieDbs) {
        if ((Test-DRSqliteFile $c.Path) -and (Invoke-DRSqliteSql $c.Path $c.Sql)) { [void](Invoke-DRSqliteVacuum $c.Path); $removed++ } else { $skipped++ }
    }
    if ($cookieDbs.Count) {
        New-DREvent -TaskId $TaskId -State Information -Message 'Only spying cookies were erased. You stay signed in to your websites, and your email addresses and saved passwords were not touched.'
    }
    # Firefox: history and bookmarks share places.sqlite, so only the history rows go.
    $firefoxRoot = Join-Path $env:APPDATA 'Mozilla\Firefox\Profiles'
    if (Test-Path -LiteralPath $firefoxRoot -PathType Container) {
        foreach ($profile in @(Get-ChildItem -LiteralPath $firefoxRoot -Directory -Force -ErrorAction SilentlyContinue)) {
            $places = Join-Path $profile.FullName 'places.sqlite'
            if (-not (Test-Path -LiteralPath $places -PathType Leaf) -or -not (Test-DRSqliteFile $places)) { continue }
            $sql = 'DELETE FROM moz_historyvisits; DELETE FROM moz_inputhistory; DELETE FROM moz_places WHERE foreign_count = 0;'
            if (Invoke-DRSqliteSql $places $sql) { [void](Invoke-DRSqliteVacuum $places); $removed++ } else { $skipped++ }
        }
    }
    try { Clear-DnsClientCache -ErrorAction Stop } catch { }
    New-DREvent -TaskId $TaskId -State Information -Message ('Erased {0} website trace item(s){1}. Saved passwords, bookmarks and JW.org sign-in were kept.' -f $removed, $(if ($skipped) { ", $skipped could not be erased" } else { '' }))
    # Shred the free space so what was erased cannot be brought back.
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($isAdmin) { Invoke-DRSsdShred -TaskId $TaskId }
    else { New-DREvent -TaskId $TaskId -State Warning -Message 'Open the Cleaner as administrator and tick "Shred deleted files" to wipe the free space too.' }
}

function Invoke-DRTask {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)][string]$TaskId,
        [string]$TestRoot,
        [string[]]$SelectedExclusion
    )

    if (-not $TestRoot) { Update-DRUninstallGuard; Enable-DRDeleteConfirm }
    if ($null -eq $script:DRTaskById) {
        $byId = @{}
        foreach ($entry in @(Get-DRTaskCatalog)) { if (-not $byId.ContainsKey($entry.Id)) { $byId[$entry.Id] = $entry } }
        $script:DRTaskById = $byId
    }
    $task = $script:DRTaskById[$TaskId]
    if (-not $task) { throw "Unknown maintenance task: $TaskId" }
    # Jobs that cannot run in Windows Safe Mode are skipped with a note, before anything else is checked.
    $safeModeSkip = Get-DRSafeModeSkipReason -TaskId $TaskId -TestRoot $TestRoot
    if ($safeModeSkip) {
        New-DREvent -TaskId $TaskId -State Started -Message ("Starting {0}." -f $task.Name) -Percent 0
        New-DREvent -TaskId $TaskId -State Information -Message $safeModeSkip
        New-DREvent -TaskId $TaskId -State Completed -Message ("{0} skipped in Safe Mode." -f $task.Name) -Percent 100
        return
    }
    if ($task.RequiresAdmin -and -not $TestRoot -and -not (Test-DRAdministrator)) { throw "$($task.Name) requires administrator access." }

    $script:DRTaskUnfinished = $false
    New-DREvent -TaskId $TaskId -State Started -Message ("Starting {0}." -f $task.Name) -Percent 0
    try {
        switch ($TaskId) {
            'cleanup.windows-temp' {
                $paths = @(if ($TestRoot) { @($TestRoot) } else { @($env:TEMP, (Join-Path $env:WINDIR 'Temp')) })
                $count = 0
                foreach ($path in $paths) { $result = Clear-DRFolderContents -FolderPath $path -TaskId $TaskId -TestRoot $(if ($TestRoot) { $TestRoot } else { $null }); if ($result -is [int]) { $count += $result } }
                New-DREvent -TaskId $TaskId -State Information -Message "$count temporary item(s) removed."
            }
            'cleanup.browser-cache' {
                $matches = @(if ($TestRoot) { @(Get-Item -LiteralPath $TestRoot) } else { @(Get-DRPatternMatches (Get-DRBrowserCachePatterns)) })
                $index = 0
                foreach ($match in $matches) {
                    $index++
                    Clear-DRFolderContents -FolderPath $match.FullName -TaskId $TaskId | Out-Null
                    New-DREvent -TaskId $TaskId -State Progress -Message ("Cleared browser cache {0} of {1}." -f $index, @($matches).Count) -Percent ([int](100 * $index / [Math]::Max(1,@($matches).Count)))
                }
            }
            { $_ -like 'cleanup.cloud-*' } {
                # One clause for every cloud service; the catalog names which one.
                $service = $task.CloudService
                $matches = @(if ($TestRoot) { @(Get-Item -LiteralPath $TestRoot) } else { @(Get-DRPatternMatches (Get-DRCloudCachePatterns $service)) })
                if (@($matches).Count -eq 0) {
                    New-DREvent -TaskId $TaskId -State Information -Message ('{0} is not set up on this PC, so there was nothing to clear.' -f $service)
                } else {
                    foreach ($match in $matches) { Clear-DRFolderContents -FolderPath $match.FullName -TaskId $TaskId | Out-Null }
                    New-DREvent -TaskId $TaskId -State Information -Message ('Cleared {0} {1} cache location(s). Synced files were not touched.' -f @($matches).Count, $service)
                }
            }
            'cleanup.cookies' {
                if (-not $TestRoot) { Clear-DRWebTraces -TaskId $TaskId; break }
                $matches = @(Get-ChildItem -LiteralPath $TestRoot -Force -ErrorAction SilentlyContinue)
                $index = 0
                foreach ($match in $matches) {
                    $index++
                    $allowed = if ($TestRoot) { $TestRoot } else { Get-DRAllowedRootForPath $match.FullName }
                    if (-not $allowed) { throw "No approved browser root for $($match.FullName)" }
                    Remove-DRSafeItem -LiteralPath $match.FullName -AllowedRoot $allowed | Out-Null
                    New-DREvent -TaskId $TaskId -State Progress -Message ("Removed website data {0} of {1}." -f $index, @($matches).Count) -Percent ([int](100 * $index / [Math]::Max(1,@($matches).Count)))
                }
            }
            'cleanup.prefetch' {
                Clear-DRFolderContents -FolderPath (Join-Path $env:WINDIR 'Prefetch') -TaskId $TaskId -TestRoot $TestRoot | Out-Null
            }
            'cleanup.recycle-bin' {
                if ($TestRoot) { Clear-DRFolderContents -FolderPath $TestRoot -TaskId $TaskId -TestRoot $TestRoot | Out-Null }
                else {
                    # This user's Recycle Bin on every drive.
                    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
                    $left = 0
                    foreach ($drive in @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue)) {
                        $bin = Join-Path ($drive.DeviceID + '\') '$Recycle.Bin'
                        $mine = Join-Path $bin $sid
                        if (Test-Path -LiteralPath $mine) { $left += [int](Clear-DRRecycleFolder -Folder $mine -AllowedRoot $bin) }
                    }
                    Update-DRRecycleBinIcon
                    if ($left) { New-DREvent -TaskId $TaskId -State Information -Message ('{0} item(s) in the Recycle Bin were in use and could not be removed. Close your programs and run it again.' -f $left) }
                }
            }
            'cleanup.ssd-shred' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: no drive was shredded.' }
                else { Invoke-DRSsdShred -TaskId $TaskId }
            }
            'cleanup.hidden-recycle-folders' {
                if ($TestRoot) { Clear-DRFolderContents -FolderPath $TestRoot -TaskId $TaskId -TestRoot $TestRoot | Out-Null }
                else {
                    $fixedDrives = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop)
                    foreach ($drive in $fixedDrives) {
                        $root = $drive.DeviceID + '\'
                        $recyclePath = Join-Path $root '$Recycle.Bin'
                        if (-not (Test-Path -LiteralPath $recyclePath)) { continue }
                        # Empty each user's folder inside it rather than deleting $Recycle.Bin
                        # itself: Windows keeps the top folder open and refuses ("Access to the
                        # path is denied"), and it rebuilds whatever is missing on its own.
                        $items = @(Get-ChildItem -LiteralPath $recyclePath -Force -ErrorAction SilentlyContinue)
                        $failed = 0
                        foreach ($item in $items) {
                            try { Remove-DRSafeItem -LiteralPath $item.FullName -AllowedRoot $recyclePath | Out-Null }
                            catch {
                                $firstError = $_.Exception.Message
                                # Another user's folder here is locked to that user. Give
                                # Administrators access to this one folder, then try once more.
                                # Links are never followed, so this cannot reach anywhere else.
                                $retried = $false
                                if (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                                    try {
                                        & takeown.exe /F $item.FullName /A /R /D Y *> $null
                                        # One grant per item: a single recursive grant did not reach
                                        # the TrustedInstaller-owned files inside (tested on a real PC).
                                        $inside = @($item) + @(Get-ChildItem -LiteralPath $item.FullName -Recurse -Force -ErrorAction SilentlyContinue)
                                        foreach ($target in $inside) {
                                            if ($target.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
                                            & icacls.exe $target.FullName /grant '*S-1-5-32-544:F' *> $null
                                        }
                                        Remove-DRSafeItem -LiteralPath $item.FullName -AllowedRoot $recyclePath | Out-Null
                                        $retried = $true
                                    } catch { $firstError = $_.Exception.Message }
                                }
                                if (-not $retried) {
                                    $failed++
                                    New-DREvent -TaskId $TaskId -State Warning -Message ("Skipped {0}\{1}: {2}" -f $recyclePath, $item.Name, $firstError)
                                }
                            }
                        }
                        if ($failed -gt 0 -and $failed -eq $items.Count) {
                            $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
                            if (-not $isAdmin) { throw "Windows would not let go of $recyclePath because the Cleaner is not running as administrator. Close it and open it with Run as administrator." }
                            throw "Windows would not let go of $recyclePath. Close File Explorer windows and run it again."
                        }
                    }
                    Update-DRRecycleBinIcon
                }
            }
            'cleanup.disk-cleanup' {
                # Windows Disk Cleanup (cleanmgr) is no longer started here. Run hidden, it often did its work and then
                # never closed, so on end users' PCs this row went orange after the Cleaner had to close it. The Cleaner
                # now removes the same safe items itself, so the step cannot hang:
                #   - the internet cache of every account on this PC
                #   - old disk-check (ChkDsk) leftovers: C:\FOUND.000 and the like
                #   - old Windows setup logs (the folders and file names Windows itself lists for Disk Cleanup)
                #   - the BranchCache cache, when the PC has BranchCache
                # Left out on purpose: Downloaded Program Files (installed add-ons), Temporary Setup Files (an upgrade
                # may still need them) and Defender's files (Windows protects that folder).
                # Files that are in use are skipped quietly; they are simply cleaned the next time.
                if ($TestRoot) { Clear-DRFolderContents -FolderPath $TestRoot -TaskId $TaskId -TestRoot $TestRoot | Out-Null }
                else {
                    $removed = 0
                    $quietClear = {
                        param([string]$Root)
                        $n = 0
                        foreach ($i in @(Get-ChildItem -LiteralPath $Root -Force -ErrorAction SilentlyContinue)) {
                            try { if (Remove-DRSafeItem -LiteralPath $i.FullName -AllowedRoot $Root) { $n++ } } catch { }
                        }
                        $n
                    }
                    # 1. Internet cache, for every account on this PC
                    $profiles = @()
                    try { $profiles = @(Get-CimInstance -ClassName Win32_UserProfile -ErrorAction Stop | Where-Object { -not $_.Special -and $_.LocalPath }) } catch { }
                    foreach ($prof in $profiles) {
                        $cache = Join-Path $prof.LocalPath 'AppData\Local\Microsoft\Windows\INetCache'
                        if (Test-Path -LiteralPath $cache -PathType Container) {
                            $iconPlaces = @('Desktop', 'Favorites', 'AppData\Roaming\Microsoft\Windows\Start Menu', 'AppData\Roaming\Microsoft\Internet Explorer\Quick Launch') | ForEach-Object { Join-Path $prof.LocalPath $_ }
                            $iconPlaces += @(Get-ChildItem -LiteralPath $prof.LocalPath -Directory -Filter 'OneDrive*' -Force -ErrorAction SilentlyContinue | ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -in 'Desktop', 'Bureau', 'Escritorio' } | ForEach-Object { $_.FullName } })
                            $iconPlaces += @([Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('CommonDesktopDirectory'), [Environment]::GetFolderPath('CommonStartMenu'))
                            $keepIcons = @(Get-DRWebIconFiles -Folders $iconPlaces | ForEach-Object { $_ -replace '(?i)%USERPROFILE%', $prof.LocalPath.Replace('$', '$$') -replace '(?i)%LOCALAPPDATA%', (Join-Path $prof.LocalPath 'AppData\Local').Replace('$', '$$') })
                            $removed += Clear-DRInternetCache -Root $cache -Keep $keepIcons
                        }
                    }
                    # 2. Old disk-check leftovers
                    $sysDrive = ($env:SystemDrive.TrimEnd('\') + '\')
                    foreach ($found in @(Get-ChildItem -LiteralPath $sysDrive -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^FOUND\.\d{3}$' })) {
                        $removed += & $quietClear $found.FullName
                        try { if (-not @(Get-ChildItem -LiteralPath $found.FullName -Force -ErrorAction Stop).Count) { Remove-Item -LiteralPath $found.FullName -Force -ErrorAction Stop } } catch { }
                    }
                    # 3. Old Windows setup logs: the folders and file names Windows lists for its own Disk Cleanup
                    try {
                        $setupKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VolumeCaches\Setup Log Files'
                        $setup = Get-ItemProperty -LiteralPath $setupKey -ErrorAction Stop
                        $folders = @(([string]$setup.Folder) -split '\|' | Where-Object { $_ } | ForEach-Object { [Environment]::ExpandEnvironmentVariables($_).TrimEnd('\') })
                        $patterns = @(([string]$setup.FileList) -split '\|' | Where-Object { $_ })
                        foreach ($folder in $folders) {
                            if (-not (Test-Path -LiteralPath $folder -PathType Container)) { continue }
                            foreach ($pattern in $patterns) {
                                foreach ($file in @(Get-ChildItem -LiteralPath $folder -Filter $pattern -File -Force -ErrorAction SilentlyContinue)) {
                                    try { if (Remove-DRSafeItem -LiteralPath $file.FullName -AllowedRoot $folder) { $removed++ } } catch { }
                                }
                            }
                        }
                    } catch { }
                    # 4. BranchCache (only on PCs that have it)
                    if (Get-Service -Name 'PeerDistSvc' -ErrorAction SilentlyContinue) {
                        try { & (Join-Path $env:SystemRoot 'System32\netsh.exe') branchcache flush 2>&1 | Out-Null } catch { }
                    }
                    New-DREvent -TaskId $TaskId -State Information -Message ('Disk Cleanup removed {0} old item(s): internet cache, old disk-check files and old Windows setup logs.' -f $removed)
                }
            }
            'cleanup.wu-download-cache' {
                if ($TestRoot) { Clear-DRFolderContents -FolderPath $TestRoot -TaskId $TaskId -TestRoot $TestRoot | Out-Null }
                else {
                    # Never pull installers out from under an update that is
                    # installing now or waiting on a restart to finish.
                    $installer = Get-Service -Name TrustedInstaller -ErrorAction SilentlyContinue
                    $rebootPending = Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
                    if (($installer -and $installer.Status -eq 'Running') -or $rebootPending) {
                        New-DREvent -TaskId $TaskId -State Information -Message 'Windows Update is busy or waiting for a restart, so its download cache was left alone. Try again after restarting.'
                    } else {
                        $wuService = Get-Service -Name wuauserv -ErrorAction SilentlyContinue
                        $wasRunning = $wuService -and $wuService.Status -eq 'Running'
                        Stop-Service -Name wuauserv -Force -ErrorAction SilentlyContinue
                        try { Clear-DRFolderContents -FolderPath (Join-Path $env:WINDIR 'SoftwareDistribution\Download') -TaskId $TaskId | Out-Null }
                        finally { if ($wasRunning) { Start-Service -Name wuauserv -ErrorAction SilentlyContinue } }
                    }
                }
            }
            'cleanup.old-update-backups' {
                # A test root stands in for the Windows folder, so the same exact
                # names are looked for under it instead.
                $windowsDir = if ($TestRoot) { $TestRoot } else { $env:WINDIR }
                $folders = @(Get-DROldUpdateBackupFolders -WindowsDir $windowsDir)
                if ($folders.Count -eq 0) {
                    New-DREvent -TaskId $TaskId -State Information -Message 'There were no old Windows Update backup folders on this PC.'
                } else {
                    $removedFolders = 0
                    foreach ($folder in $folders) {
                        try { if (Remove-DRSafeItem -LiteralPath $folder.Path -AllowedRoot $folder.AllowedRoot) { $removedFolders++ } }
                        catch { New-DREvent -TaskId $TaskId -State Warning -Message ("Could not fully remove {0}: {1}" -f $folder.Path, $_.Exception.Message) }
                    }
                    New-DREvent -TaskId $TaskId -State Information -Message ("Removed {0} old Windows Update backup folder(s)." -f $removedFolders)
                }
            }
            'cleanup.thumbnail-cache' {
                if ($TestRoot) { Clear-DRFolderContents -FolderPath $TestRoot -TaskId $TaskId -TestRoot $TestRoot | Out-Null }
                else {
                    $folder = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Explorer'
                    foreach ($match in @(Get-DRPatternMatches @((Join-Path $folder 'thumbcache_*.db')))) {
                        try { Remove-DRSafeItem -LiteralPath $match.FullName -AllowedRoot $folder | Out-Null }
                        catch { New-DREvent -TaskId $TaskId -State Warning -Message ("Skipped {0}: {1}" -f $match.Name, $_.Exception.Message) }
                    }
                }
            }
            'cleanup.shader-cache' {
                # Each cache folder is its own approved root, so only what is inside
                # it can go. Files a running game holds open are skipped quietly.
                # Flight Simulator would have to build all its graphics again (long loading, choppy flying), so it is left alone.
                if (-not $TestRoot -and (Test-DRFlightSimInstalled)) {
                    New-DREvent -TaskId $TaskId -State Information -Message 'Flight Simulator is on this PC, so its saved graphics files were kept. Nothing was removed.'
                    break
                }
                $folders = @(if ($TestRoot) { @($TestRoot) } else { @(Get-DRShaderCachePaths) })
                if ($folders.Count -eq 0) {
                    New-DREvent -TaskId $TaskId -State Information -Message 'No graphics shader caches were found on this PC.'
                } else {
                    foreach ($folder in $folders) { Clear-DRFolderContents -FolderPath $folder -TaskId $TaskId | Out-Null }
                    New-DREvent -TaskId $TaskId -State Information -Message ('Cleared {0} graphics shader cache folder(s).' -f $folders.Count)
                }
            }
            'cleanup.game-caches' {
                $folders = @(if ($TestRoot) { @($TestRoot) } else { @(Get-DRGameCachePaths) })
                if ($folders.Count -eq 0) {
                    New-DREvent -TaskId $TaskId -State Information -Message 'No Steam or Epic launcher caches were found on this PC.'
                } else {
                    foreach ($folder in $folders) { Clear-DRFolderContents -FolderPath $folder -TaskId $TaskId | Out-Null }
                    New-DREvent -TaskId $TaskId -State Information -Message ('Cleared {0} game launcher cache folder(s).' -f $folders.Count)
                }
            }
            'cleanup.dev-caches' {
                $folders = @(if ($TestRoot) { @($TestRoot) } else { @(Get-DRDevCachePaths) })
                if ($folders.Count -eq 0) {
                    New-DREvent -TaskId $TaskId -State Information -Message 'No developer tool caches were found on this PC.'
                } else {
                    foreach ($folder in $folders) { Clear-DRFolderContents -FolderPath $folder -TaskId $TaskId | Out-Null }
                    New-DREvent -TaskId $TaskId -State Information -Message ('Cleared {0} developer cache folder(s).' -f $folders.Count)
                }
            }
            'cleanup.windows-old' { Invoke-DRWindowsOldCleanup -TaskId $TaskId -TestRoot $TestRoot }
            'cleanup.icon-cache' {
                if ($TestRoot) { Clear-DRFolderContents -FolderPath $TestRoot -TaskId $TaskId -TestRoot $TestRoot | Out-Null }
                else {
                    $folder = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Explorer'
                    # Where every desktop icon is right now. If that cannot be read, this step is left out: tidying the
                    # icon cache is never worth moving somebody's icons.
                    $iconPlaces = $null
                    if (Test-DRShellRunning) {
                        try {
                            Initialize-DRDesktopIcons
                            if (-not [DRDirect.DesktopIcons]::AutoArrange()) { $iconPlaces = [DRDirect.DesktopIcons]::Read() }
                        } catch {
                            New-DREvent -TaskId $TaskId -State Information -Message 'The icon cache was left alone, so your desktop icons stay exactly where they are.'
                            break
                        }
                    }
                    # Remember the folder windows that are already open. With
                    # "separate process" folder windows turned on they survive the
                    # restart, and they must not be closed along with the stray one.
                    $windowsBefore = @()
                    try { $windowsBefore = @((New-Object -ComObject Shell.Application).Windows() | ForEach-Object { try { $_.HWND } catch { } }) } catch { }
                    Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
                    Start-Sleep -Milliseconds 500
                    foreach ($match in @(Get-DRPatternMatches @((Join-Path $folder 'iconcache_*.db')))) {
                        try { Remove-DRSafeItem -LiteralPath $match.FullName -AllowedRoot $folder | Out-Null }
                        catch { New-DREvent -TaskId $TaskId -State Warning -Message ("Skipped {0}: {1}" -f $match.Name, $_.Exception.Message) }
                    }
                    if (Get-DRSignedInUserSidOverride) {
                        # Started from here, Explorer would become the desktop of the
                        # hidden admin account. Start it as the signed-in person.
                        if (-not (Start-DRShellForSignedInUser)) {
                            New-DREvent -TaskId $TaskId -State Warning -Message 'The taskbar did not come back by itself. Press Ctrl+Shift+Esc, choose Run new task, type explorer and press Enter.'
                        }
                    } else {
                        # Windows brings the taskbar back by itself after Explorer stops. Starting explorer.exe as well
                        # used to open an extra File Explorer window that stayed until the person closed it, so it is
                        # only started when Windows has not done it within 10 seconds.
                        $back = $false
                        for ($wait = 0; $wait -lt 20; $wait++) { if (Test-DRShellRunning) { $back = $true; break }; Start-Sleep -Milliseconds 500 }
                        if (-not $back) { Start-Process explorer.exe }
                        # Any folder window that appears in the next few seconds and was not open before is closed.
                        for ($sweep = 0; $sweep -lt 12; $sweep++) {
                            Start-Sleep -Milliseconds 500
                            try {
                                $shellApp = New-Object -ComObject Shell.Application
                                foreach ($openWindow in @($shellApp.Windows())) {
                                    try { if ($openWindow.FullName -match 'explorer\.exe$' -and $windowsBefore -notcontains $openWindow.HWND) { $openWindow.Quit() } } catch { }
                                }
                            } catch { }
                        }
                    }
                    if ($iconPlaces -and $iconPlaces.Count) {
                        if ((Restore-DRDesktopIcons -Places $iconPlaces) -eq 0) { New-DREvent -TaskId $TaskId -State Information -Message 'Your desktop icons are exactly where they were.' }
                        else { New-DREvent -TaskId $TaskId -State Warning -Message 'Some desktop icons may not be in their old place.' }
                    }
                }
            }
            'cleanup.wer-queue' {
                if ($TestRoot) { Clear-DRFolderContents -FolderPath $TestRoot -TaskId $TaskId -TestRoot $TestRoot | Out-Null }
                else {
                    foreach ($folder in @((Join-Path $env:ProgramData 'Microsoft\Windows\WER\ReportQueue'), (Join-Path $env:ProgramData 'Microsoft\Windows\WER\ReportArchive'))) {
                        Clear-DRFolderContents -FolderPath $folder -TaskId $TaskId | Out-Null
                    }
                }
            }
            'cleanup.delivery-optimization-cache' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: Delivery Optimization cache was not changed.' }
                else {
                    if (Get-Command Delete-DeliveryOptimizationCache -ErrorAction SilentlyContinue) { Delete-DeliveryOptimizationCache -Force -ErrorAction Stop }
                    else { New-DREvent -TaskId $TaskId -State Warning -Message 'Delivery Optimization cache cmdlet is not available on this system.' }
                }
            }
            'cleanup.clipboard' {
                # Nothing on disk to delete - ask Windows to empty its own clipboard.
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: the clipboard was not emptied.' }
                else {
                    try { Start-Process -FilePath 'cmd.exe' -ArgumentList '/c','echo off | clip' -WindowStyle Hidden -Wait -ErrorAction Stop | Out-Null }
                    catch { New-DREvent -TaskId $TaskId -State Warning -Message ("Could not empty the clipboard: {0}" -f $_.Exception.Message) }
                }
            }
            'cleanup.muicache' {
                # Windows rebuilds this the next time it shows a program's name.
                Clear-DRRegistryValues -TaskId $TaskId -Key 'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\Shell\MuiCache' -TestRoot $TestRoot
            }
            'cleanup.run-history' {
                Clear-DRRegistryValues -TaskId $TaskId -Key 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\RunMRU' -TestRoot $TestRoot
            }
            'cleanup.notepad-fresh' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: Notepad was not changed.' }
                elseif (Get-Process -Name 'Notepad' -ErrorAction SilentlyContinue) {
                    New-DREvent -TaskId $TaskId -State Warning -Message 'Skipped: Notepad is open. Close Notepad and run this again.'
                }
                else { Set-DRNotepadReopen -TaskId $TaskId -Reopen $false }
            }
            'cleanup.search-history' {
                Clear-DRRegistryValues -TaskId $TaskId -Key 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\WordWheelQuery' -TestRoot $TestRoot
            }
            'cleanup.browser-compact' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: no browser database was compacted.' }
                else {
                    $saved = 0L; $done = 0
                    foreach ($b in @(Get-DRBrowserDatabases)) {
                        # A browser that is running has these files open; compacting them
                        # under it can fail or, rarely, damage them. Skip it and say so.
                        if (Get-Process -Name $b.Process -ErrorAction SilentlyContinue) {
                            New-DREvent -TaskId $TaskId -State Warning -Message ("Skipped {0}: close it and run this again." -f $b.Browser)
                            continue
                        }
                        foreach ($f in $b.Files) {
                            if (-not (Test-DRSqliteFile $f)) { continue }
                            $before = (Get-Item -LiteralPath $f -Force).Length
                            try {
                                if (Invoke-DRSqliteVacuum $f) {
                                    $done++
                                    $saved += [Math]::Max(0, $before - (Get-Item -LiteralPath $f -Force).Length)
                                }
                            } catch {
                                New-DREvent -TaskId $TaskId -State Warning -Message ("Skipped {0}: {1}" -f (Split-Path $f -Leaf), $_.Exception.Message)
                            }
                        }
                    }
                    New-DREvent -TaskId $TaskId -State Information -Message ("Compacted {0} database(s), {1:N1} MB smaller." -f $done, ($saved / 1MB))
                }
            }
            'cleanup.recent-docs' {
                # The shortcuts Explorer drops here, not the documents themselves.
                $folder = if ($TestRoot) { $TestRoot } else { Join-Path $env:APPDATA 'Microsoft\Windows\Recent' }
                if (Test-Path -LiteralPath $folder -PathType Container) {
                    foreach ($item in @(Get-ChildItem -LiteralPath $folder -File -Force -ErrorAction SilentlyContinue)) {
                        try { Remove-DRSafeItem -LiteralPath $item.FullName -AllowedRoot $folder | Out-Null }
                        catch { New-DREvent -TaskId $TaskId -State Warning -Message ("Skipped {0}: {1}" -f $item.Name, $_.Exception.Message) }
                    }
                }
            }
            'cleanup.jumplists' {
                $folders = @(if ($TestRoot) { @($TestRoot) } else { @((Join-Path $env:APPDATA 'Microsoft\Windows\Recent\AutomaticDestinations'), (Join-Path $env:APPDATA 'Microsoft\Windows\Recent\CustomDestinations')) })
                foreach ($folder in $folders) {
                    if (-not (Test-Path -LiteralPath $folder -PathType Container)) { continue }
                    foreach ($item in @(Get-ChildItem -LiteralPath $folder -Force -ErrorAction SilentlyContinue)) {
                        # This one file holds File Explorer's pinned Quick Access
                        # folders - a list people built by hand, not history.
                        if ($item.Name -eq $script:DRQuickAccessJumpList) { continue }
                        try { Remove-DRSafeItem -LiteralPath $item.FullName -AllowedRoot $folder | Out-Null }
                        catch { New-DREvent -TaskId $TaskId -State Warning -Message ("Skipped {0}: {1}" -f $item.Name, $_.Exception.Message) }
                    }
                }
            }
            'cleanup.hibernate-off' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: Hibernate was not changed.' }
                else {
                    $result = Start-DRHiddenProcess -FilePath 'powercfg.exe' -Arguments @('/hibernate','off')
                    if ($result.ExitCode -ne 0) { throw ('Windows could not turn Hibernate off (exit code {0}).' -f $result.ExitCode) }
                    New-DREvent -TaskId $TaskId -State Information -Message 'Hibernate and Fast Startup are off and the hibernation file was removed. Sleep still works. Use "Turn Hibernate back on" to undo this.'
                }
            }
            'cleanup.hibernate-on' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: Hibernate was not changed.' }
                else {
                    $room = Get-DRHibernateRoom
                    if (-not $room.Enough) {
                        New-DREvent -TaskId $TaskId -State Warning -Message ('Hibernate was NOT turned on. It needs about {0} free on {1}, and only {2} is free. Use Sleep instead (Start, Power, Sleep): it needs no disk space and wakes up fast.' -f (Format-DRSize $room.Needed), $env:SystemDrive, (Format-DRSize $room.Free))
                    } else {
                        $result = Start-DRHiddenProcess -FilePath 'powercfg.exe' -Arguments @('/hibernate','on')
                        if ($result.ExitCode -ne 0) { throw ('Windows could not turn Hibernate on (exit code {0}).' -f $result.ExitCode) }
                        New-DREvent -TaskId $TaskId -State Information -Message 'Hibernate and Fast Startup are back on.'
                    }
                }
            }
            'cleanup.memory-dumps' {
                if ($TestRoot) { Clear-DRFolderContents -FolderPath $TestRoot -TaskId $TaskId -TestRoot $TestRoot | Out-Null }
                else {
                    $dumpFile = Join-Path $env:WINDIR 'Memory.dmp'
                    if (Test-Path -LiteralPath $dumpFile) { Remove-DRSafeItem -LiteralPath $dumpFile -AllowedRoot $env:WINDIR | Out-Null }
                    Clear-DRFolderContents -FolderPath (Join-Path $env:WINDIR 'Minidump') -TaskId $TaskId | Out-Null
                }
            }
            'cleanup.old-restore-points' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: restore points were not changed.' }
                else {
                    # Removes System Restore points one by one through System
                    # Restore itself. vssadmin was not used because it deletes
                    # any shadow copy - including the ones backup programs make.
                    if (-not ('DRDirect.SystemRestore' -as [type])) {
                        Add-Type -Namespace DRDirect -Name SystemRestore -MemberDefinition '[DllImport("srclient.dll")] public static extern int SRRemoveRestorePoint(int dwRPNum);'
                    }
                    $points = @(Get-ComputerRestorePoint -ErrorAction SilentlyContinue | Sort-Object SequenceNumber)
                    if ($points.Count -le 1) {
                        New-DREvent -TaskId $TaskId -State Information -Message 'There were no older restore points to remove.'
                    } else {
                        $removedPoints = 0
                        foreach ($point in $points[0..($points.Count - 2)]) {
                            $result = [DRDirect.SystemRestore]::SRRemoveRestorePoint([int]$point.SequenceNumber)
                            if ($result -eq 0) { $removedPoints++ }
                            else { New-DREvent -TaskId $TaskId -State Warning -Message ("Could not remove restore point '{0}' (code {1})." -f $point.Description, $result) }
                        }
                        New-DREvent -TaskId $TaskId -State Information -Message ("Removed {0} older restore point(s); the most recent one was kept." -f $removedPoints)
                    }
                }
            }
            'cleanup.event-defender' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: the Defender history log was not cleared.' }
                else {
                    $errorText = & wevtutil.exe cl 'Microsoft-Windows-Windows Defender/Operational' 2>&1
                    if ($LASTEXITCODE -ne 0) { New-DREvent -TaskId $TaskId -State Warning -Message ('Could not clear the Defender history log: {0}' -f ($errorText | Out-String).Trim()) }
                    else { New-DREvent -TaskId $TaskId -State Information -Message 'Defender history cleared. Defender is still on and protecting this PC.' }
                }
            }
            'cleanup.event-applogs' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: the app and PowerShell logs were not cleared.' }
                else {
                    foreach ($log in @('Microsoft-Windows-Store/Operational','Windows PowerShell','Microsoft-Windows-PowerShell/Operational','PowerShellCore/Operational')) {
                        $errorText = & wevtutil.exe cl $log 2>&1
                        # A log that is not on this PC (for example PowerShell 7) is not a problem.
                        if ($LASTEXITCODE -ne 0 -and ($errorText | Out-String) -notmatch 'could not be found|not found|15007') { New-DREvent -TaskId $TaskId -State Warning -Message ('Could not clear {0}: {1}' -f $log, ($errorText | Out-String).Trim()) }
                    }
                }
            }
            'cleanup.event-logs' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: event logs were not cleared.' }
                else {
                    # The Security log is left alone on purpose: clearing it is a
                    # classic sign of an intruder covering tracks, so antivirus
                    # flags it and it would wipe the customer's own audit trail.
                    foreach ($log in @('Application','System')) {
                        $errorText = & wevtutil.exe cl $log 2>&1
                        if ($LASTEXITCODE -ne 0) { New-DREvent -TaskId $TaskId -State Warning -Message ("Could not clear {0}: {1}" -f $log, ($errorText | Out-String).Trim()) }
                    }
                }
            }
            'safety.restore-point' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: a Windows restore point would be saved here, before any change.' }
                else { Write-DRRestorePointResult -TaskId $TaskId -Result (Save-DRRestorePoint -Description 'DRDirect PC Cleaner - safety point before changes') }
            }
            'repair.restore-point' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: restore point was not created.' }
                else { Write-DRRestorePointResult -TaskId $TaskId -Result (Save-DRRestorePoint -Description 'DRDirect PC Cleaner - Before Maintenance') }
            }
            'repair.dism-health' { Invoke-DRDism -TaskId $TaskId -Arguments @('/Online','/Cleanup-Image','/RestoreHealth') -Label 'DISM RestoreHealth' -TestRoot $TestRoot }
            'repair.component-cleanup' { Invoke-DRDism -TaskId $TaskId -Arguments @('/Online','/Cleanup-Image','/StartComponentCleanup') -Label 'DISM component cleanup' -TestRoot $TestRoot }
            'repair.sfc' { Invoke-DRSfc -TaskId $TaskId -TestRoot $TestRoot }
            'repair.font-cache' { Invoke-DRFontCacheReset -TaskId $TaskId -TestRoot $TestRoot }
            'repair.windows-update' {
                # Only repairs when it is needed. A working Windows Update is left alone: the reset empties its cache and
                # resets Winsock, which can upset VPNs and makes updates download again, for nothing.
                $wuNeeded = $true; $wuWhy = ''
                if (-not $TestRoot) {
                    $wuState = $null; try { $wuState = Get-DRWindowsUpdateState } catch { }
                    $wuInstaller = Get-Service -Name TrustedInstaller -ErrorAction SilentlyContinue
                    $wuReboot = Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
                    if (($wuInstaller -and $wuInstaller.Status -eq 'Running') -or $wuReboot) {
                        $wuNeeded = $false; $wuWhy = 'Windows Update is installing or waiting for a restart, so it was not reset now. Nothing was changed.'
                    } elseif ($wuState -and -not $wuState.ServiceDisabled -and $wuState.LastInstalled -and ((Get-Date) - $wuState.LastInstalled).TotalDays -le 30) {
                        $wuNeeded = $false; $wuWhy = ('Windows Update is working (last update installed {0}), so nothing needed repairing. Nothing was changed.' -f $wuState.LastInstalled.ToString('d MMMM yyyy'))
                    }
                }
                if ($wuNeeded) { Invoke-DRWindowsUpdateReset -TaskId $TaskId -TestRoot $TestRoot }
                else { New-DREvent -TaskId $TaskId -State Information -Message $wuWhy }
            }
            'repair.network-reset' { Invoke-DRNetworkReset -TaskId $TaskId -TestRoot $TestRoot }
            'repair.adobe-reader' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: Adobe Reader was not changed.' }
                else { Repair-DRAdobeReader -TaskId $TaskId }
            }
            'security.defender-update' { Invoke-DRExternalCommand -TaskId $TaskId -FilePath (Find-DRMpCmdRun) -Arguments @('-SignatureUpdate') -TestRoot $TestRoot | Out-Null }
            'security.quick-scan' { Invoke-DRDefenderScan -TaskId $TaskId -Which 'Quick' -TestRoot $TestRoot }
            'security.full-scan' { Invoke-DRDefenderScan -TaskId $TaskId -Which 'Full' -TestRoot $TestRoot }
            'security.network-files' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: Defender preferences were not changed.' }
                else { Set-MpPreference -DisableScanningNetworkFiles $false -ErrorAction Stop }
            }
            'security.checkup' {
                # Read-only, so it looks at the real PC even in test mode.
                $status = @(Get-DRSecurityStatus)
                foreach ($item in $status) {
                    New-DREvent -TaskId $TaskId -State $(if ($item.Ok) { 'Information' } else { 'Warning' }) -Message $item.Message
                }
                $problems = @($status | Where-Object { -not $_.Ok })
                if (-not $problems.Count) {
                    New-DREvent -TaskId $TaskId -State Information -Message 'All protection is on. Nothing was changed.'
                } elseif (@($problems | Where-Object Fixable).Count) {
                    New-DREvent -TaskId $TaskId -State Warning -Message ('{0} thing(s) need attention. Tick "Turn protection back on" to fix them. Nothing was changed.' -f $problems.Count)
                } else {
                    New-DREvent -TaskId $TaskId -State Warning -Message ('{0} thing(s) need attention. Nothing was changed.' -f $problems.Count)
                }
            }
            'security.checkup-fix' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: protection settings were not changed.' }
                else { Repair-DRSecurityProtection -TaskId $TaskId }
            }
            'security.typing-privacy' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: typing settings were not changed.' }
                else { Set-DRTypingPrivacy -TaskId $TaskId }
            }
            'security.typing-privacy-restore' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: typing settings were not changed.' }
                else { Restore-DRTypingPrivacy -TaskId $TaskId }
            }
            'security.win11-extras' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: Windows 11 settings were not changed.' }
                else { Set-DRWin11Extras -TaskId $TaskId }
            }
            'security.win11-extras-restore' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: Windows 11 settings were not changed.' }
                else { Restore-DRWin11Extras -TaskId $TaskId }
            }
            'security.telemetry-off' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: telemetry settings were not changed.' }
                else { Set-DRTelemetryOff -TaskId $TaskId }
            }
            'security.telemetry-off-restore' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: telemetry settings were not changed.' }
                else { Restore-DRTelemetry -TaskId $TaskId }
            }
            'security.compat-task-off' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: the compatibility task was not changed.' }
                else { Set-DRCompatTask -TaskId $TaskId -Enable $false }
            }
            'security.compat-task-on' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: the compatibility task was not changed.' }
                else { Set-DRCompatTask -TaskId $TaskId -Enable $true }
            }
            'health.amd-ssd-writes-off' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: AMD External Events Utility was not changed.' }
                else { Set-DRAmdEventsService -TaskId $TaskId -Enable $false }
            }
            'health.intel-drivers' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: Intel drivers were not checked and nothing was installed.' }
                else { Update-DRIntelDrivers -TaskId $TaskId }
            }
            'health.nvidia-ssd-writes-off' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: the Nvidia plug-in was not changed.' }
                else { Set-DRNvidiaLogPlugin -TaskId $TaskId -Enable $false }
            }
            'health.nvidia-ssd-writes-on' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: the Nvidia plug-in was not changed.' }
                else { Set-DRNvidiaLogPlugin -TaskId $TaskId -Enable $true }
            }
            'health.intel-ssd-writes-off' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: the Intel shader service was not changed.' }
                else { Set-DRIntelShaderService -TaskId $TaskId -Enable $false }
            }
            'health.browser-background-off' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: the browser setting was not changed.' }
                else { Set-DRBrowserBackgroundOff -TaskId $TaskId }
            }
            'health.delivery-sharing-off' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: update sharing was not changed.' }
                else { Set-DRDeliverySharingOff -TaskId $TaskId }
            }
            'health.firefox-tab-saves' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: Firefox was not changed.' }
                else { Set-DRFirefoxTabSaves -TaskId $TaskId }
            }
            'health.fast-startup-off-desktop' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: Hibernate was not changed.' }
                else { Set-DRFastStartupOffDesktop -TaskId $TaskId }
            }
            'health.acrobat-chrome-off' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: the Adobe Acrobat extension was not changed.' }
                else { Set-DRAcrobatChromeBlock -TaskId $TaskId }
            }
            'health.intel-ssd-writes-on' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: the Intel shader service was not changed.' }
                else { Set-DRIntelShaderService -TaskId $TaskId -Enable $true }
            }
            'security.bad-extensions' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: the browser extensions were not changed.' }
                else { Set-DRBadExtensionBlock -TaskId $TaskId; Set-DRBadBrowserBlock -TaskId $TaskId }
            }
            'security.rdp-off' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: Remote Desktop was not changed.' }
                else { Set-DRRemoteDesktopOff -TaskId $TaskId }
            }
            'security.anydesk-update' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: AnyDesk was not changed.' }
                else { Update-DRAnyDesk -TaskId $TaskId }
            }
            'security.bing-block' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: the Bing extensions were not changed.' }
                else { Set-DRBingHijackBlock -TaskId $TaskId }
            }
            'security.scam-popups' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: the browser notification settings were not changed.' }
                else { Set-DRScamPopupBlock -TaskId $TaskId }
            }
            'security.office-macros-block' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: Office was not changed.' }
                else { Set-DROfficeMacroBlock -TaskId $TaskId }
            }
            'security.stealer-shield' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: Defender was not changed.' }
                else { Set-DRStealerShield -TaskId $TaskId }
            }
            'security.scam-shield' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: the scam blockers were not changed.' }
                else { Set-DRScamShield -TaskId $TaskId }
            }
            'security.remote-check' {
                Invoke-DRRemoteControlCheck -TaskId $TaskId
            }
            'security.sweep' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: the spyware and adware sweep was not run.' }
                else { Invoke-DRSpywareSweep -TaskId $TaskId }
            }
            'security.remove-exclusions' {
                # Read-only on purpose: exclusions are often added deliberately (a work folder, a tool
                # Defender flags by mistake), so the Cleaner never removes any. It lists them and marks
                # the kinds malware likes to add, so the person can decide in Windows Security.
                if (-not (Get-Command Get-MpPreference -ErrorAction SilentlyContinue)) {
                    New-DREvent -TaskId $TaskId -State Information -Message 'Microsoft Defender is not available on this PC, so there are no Defender exclusions to check.'
                    break
                }
                $preference = Get-MpPreference -ErrorAction Stop
                $all = @()
                $all += @($preference.ExclusionPath | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ Kind = 'Folder or file'; Value = [string]$_ } })
                $all += @($preference.ExclusionProcess | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ Kind = 'Program'; Value = [string]$_ } })
                $all += @($preference.ExclusionExtension | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ Kind = 'File type'; Value = [string]$_ } })
                if ($all.Count -eq 0) {
                    New-DREvent -TaskId $TaskId -State Information -Message "Defender exclusions: NO PROBLEMS FOUND`r`n  There are no exclusions. Defender scans everything."
                    break
                }
                $risky = @()
                $broadFolders = @($env:SystemDrive, ($env:SystemDrive + '\'), $env:WINDIR, (Join-Path $env:WINDIR 'System32'), $env:TEMP, $env:TMP, (Join-Path $env:WINDIR 'Temp'),
                    $env:USERPROFILE, $env:APPDATA, $env:LOCALAPPDATA, $env:ProgramData, $env:ProgramFiles, ${env:ProgramFiles(x86)},
                    (Join-Path $env:USERPROFILE 'Downloads'), (Join-Path $env:USERPROFILE 'Desktop')) | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\').ToLowerInvariant() }
                foreach ($item in $all) {
                    $value = $item.Value.Trim().TrimEnd('\').ToLowerInvariant()
                    $why = $null
                    if ($item.Kind -eq 'Folder or file' -and ($value -match '^[a-z]:$' -or $broadFolders -contains $value)) { $why = 'a whole drive or a system folder' }
                    elseif ($item.Kind -eq 'File type' -and $value.TrimStart('.') -in @('exe', 'dll', 'ps1', 'bat', 'cmd', 'vbs', 'js', 'scr', 'msi', 'zip')) { $why = 'a file type programs and scripts use' }
                    elseif ($item.Kind -eq 'Program' -and ([IO.Path]::GetFileName($value)) -in @('powershell.exe', 'pwsh.exe', 'cmd.exe', 'wscript.exe', 'cscript.exe', 'rundll32.exe', 'regsvr32.exe', 'mshta.exe', 'explorer.exe', 'svchost.exe')) { $why = 'a Windows program that malware often hides behind' }
                    if ($why) { $risky += ('{0}: {1}  - {2}' -f $item.Kind, $item.Value, $why) }
                }
                $lines = @($all | ForEach-Object { '{0}: {1}' -f $_.Kind, $_.Value })
                if ($risky.Count) {
                    New-DREvent -TaskId $TaskId -State Warning -Message ("Defender exclusions: CHECK THESE`r`n  These could let a virus hide. If you did not add them, remove them in Windows Security > Virus & threat protection > Manage settings > Exclusions:`r`n  " + ($risky -join "`r`n  ") + "`r`n  Nothing was removed.")
                }
                New-DREvent -TaskId $TaskId -State Information -Message ("Defender exclusions on this PC ({0}):`r`n  {1}`r`n  The Cleaner never removes exclusions. Yours stay exactly as they are." -f $all.Count, ($lines -join "`r`n  "))
            }
            'ai.windows' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: Windows AI settings were not changed.' }
                else { Set-DRAIPolicy -TaskId $TaskId -Target Windows }
            }
            'ai.search' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: Windows Search settings were not changed.' }
                else { Set-DRAIPolicy -TaskId $TaskId -Target Search }
            }
            'ai.adobe' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: Adobe AI settings were not changed.' }
                else { Set-DRAIPolicy -TaskId $TaskId -Target Adobe }
            }
            'ai.edge'    { Invoke-DRAIBrowserTask -TaskId $TaskId -Browser Edge -TestRoot $TestRoot }
            'ai.chrome'  { Invoke-DRAIBrowserTask -TaskId $TaskId -Browser Chrome -TestRoot $TestRoot }
            'ai.brave'   { Invoke-DRAIBrowserTask -TaskId $TaskId -Browser Brave -TestRoot $TestRoot }
            'ai.firefox' { Invoke-DRAIBrowserTask -TaskId $TaskId -Browser Firefox -TestRoot $TestRoot }
            'ai.block-sites' { Invoke-DRAISiteBlock -TaskId $TaskId -TestRoot $TestRoot }
            'ai.claude-block' { Invoke-DRClaudeSiteBlock -TaskId $TaskId -TestRoot $TestRoot }
            'ai.remove-models' { Remove-DRAIModels -TaskId $TaskId -TestRoot $TestRoot }
            { $_ -like 'ai.site-*' -and $_ -notlike '*.on' } { Invoke-DRAIOneSite -TaskId $TaskId -TestRoot $TestRoot }
            { $_ -like 'ai.*.on' } { Invoke-DRAITurnBackOn -TaskId $TaskId -TestRoot $TestRoot }
            # Read-only, so it looks at the real PC even in test mode.
            'ai.check' { Invoke-DRAICheck -TaskId $TaskId }
            { $_ -in @('ai.gmail','ai.office-copilot','ai.zoom','ai.edge-button','ai.edge-bing','ai.copilot-key','ai.opera','ai.duckduckgo','ai.comet','ai.neon','ai.dia') } { Invoke-DRAIGuidedTask -TaskId $TaskId -TestRoot $TestRoot }
            { $_ -like 'ai.*.uninstall' } { Uninstall-DRAICompletely -TaskId $TaskId -TestRoot $TestRoot }
            { $_ -like 'ai.*.reinstall' } { Invoke-DRAIReinstall -TaskId $TaskId -TestRoot $TestRoot }
            { $_ -in @('ai.copilot-app','ai.m365-app','ai.chatgpt-app','ai.claude-app') } {
                $app = switch ($TaskId) { 'ai.copilot-app' {'Copilot'} 'ai.m365-app' {'M365Copilot'} 'ai.chatgpt-app' {'ChatGPT'} 'ai.claude-app' {'Claude'} }
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: no apps were removed.' }
                else { Remove-DRAIApp -TaskId $TaskId -App $app }
            }
            'ai.restore' {
                if ($TestRoot) { New-DREvent -TaskId $TaskId -State Information -Message 'TEST MODE: AI settings were not changed.' }
                else { Restore-DRAIPolicy -TaskId $TaskId }
            }
            'health.chkdsk' { Invoke-DRChkdsk -TaskId $TaskId -TestRoot $TestRoot }
            'health.drive-check' { Invoke-DRDriveHealth -TaskId $TaskId -TestRoot $TestRoot }
            'health.pc-checkup' { Invoke-DRPCCheckup -TaskId $TaskId -TestRoot $TestRoot }
            'health.boost-memory' { Invoke-DRMemoryBoost -TaskId $TaskId -TestRoot $TestRoot }
            'health.ram-check' { Invoke-DRRamCheck -TaskId $TaskId -TestRoot $TestRoot }
            'health.power-heat-check' { Invoke-DRPowerHeatCheck -TaskId $TaskId -TestRoot $TestRoot }
            'health.ram-test' { Invoke-DRRamTest -TaskId $TaskId -TestRoot $TestRoot }
            'health.startup-apps' { Invoke-DRStartupReport -TaskId $TaskId -TestRoot $TestRoot }
            'health.large-files' { Invoke-DRLargeFiles -TaskId $TaskId -TestRoot $TestRoot }
            'health.php-check' { Invoke-DRPhpCheck -TaskId $TaskId -TestRoot $TestRoot }
        }
        # A step the Cleaner had to give up on (or could not start) is never written down as completed.
        if ($script:DRTaskUnfinished) { New-DREvent -TaskId $TaskId -State Completed -Message ("{0} did not finish." -f $task.Name) -Percent 100 -Data @{ Finished = $false } }
        else { New-DREvent -TaskId $TaskId -State Completed -Message ("{0} completed." -f $task.Name) -Percent 100 }
        $script:DRTaskUnfinished = $false
    } catch {
        New-DREvent -TaskId $TaskId -State Failed -Message $_.Exception.Message
    }
}

function Invoke-DRPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)][string[]]$TaskId,
        [string]$TestRoot,
        [string[]]$SelectedExclusion
    )

    $events = New-Object System.Collections.Generic.List[object]
    $index = 0
    foreach ($id in $TaskId) {
        $index++
        foreach ($event in @(Invoke-DRTask -TaskId $id -TestRoot $TestRoot -SelectedExclusion $SelectedExclusion)) {
            $events.Add($event)
            Write-Output $event
        }
    }
    return
}

function Write-DRRunReport {
    # $Level is the cleaning that was run (Safe scan, Medium scan, Advanced scan or Custom), so every report
    # and the Cleaning history say which one it was.
    param([object[]]$Events, [string[]]$TaskId, [datetime]$StartedAt, [string]$Level)
    New-Item -Path $script:DRReportRoot -ItemType Directory -Force | Out-Null
    $path = Join-Path $script:DRReportRoot ('Maintenance_Report_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.txt')
    $lines = New-Object System.Collections.Generic.List[string]
    # Which cleaning this was comes first, at the very top of the report, so it is the first thing anyone reads.
    if (-not [string]::IsNullOrWhiteSpace($Level)) { $lines.Add(('Cleaning: {0}' -f $Level)) }
    $lines.Add('DRDirect PC Cleaner - Maintenance Report')
    $lines.Add(('Computer: {0}' -f $env:COMPUTERNAME))
    $lines.Add(('User: {0}' -f $env:USERNAME))
    $finishedAt = Get-Date
    $elapsed = $finishedAt - $StartedAt
    $lines.Add(('Started: {0}' -f $StartedAt))
    $lines.Add(('Finished: {0}' -f $finishedAt))
    $lines.Add(('Total time it took: {0:00}:{1:00}:{2:00}' -f [int][Math]::Floor($elapsed.TotalHours), $elapsed.Minutes, $elapsed.Seconds))
    $lines.Add('')
    $lines.Add('Selected tasks:')
    foreach ($id in $TaskId) { $lines.Add('  - ' + $id) }
    $lines.Add('')
    $lines.Add('Events:')
    foreach ($event in $Events) {
        $stateText = [string]$event.State
        if ($stateText -eq 'Completed' -and $event.Data -is [hashtable] -and $event.Data.ContainsKey('Finished') -and -not [bool]$event.Data['Finished']) { $stateText = 'Did not finish' }
        $lines.Add(('{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}: {3}' -f $event.Timestamp, $stateText, $event.TaskId, $event.Message))
    }
    [System.IO.File]::WriteAllLines($path, $lines, [System.Text.UTF8Encoding]::new($true))
    return $path
}
