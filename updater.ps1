<#
  Dragbags Addon Updater
  Keeps Yungslaya's WoW: Forever addons up to date from GitHub.

  - Finds your WoW: Forever AddOns folder by itself (or lets you pick it).
  - Lists every addon Yungslaya publishes on GitHub (each repo's latest release .zip).
  - Updates the ones you have, installs the ones you pick.
  - Optional: checks and updates by itself every time you log in to Windows.
  - Private addons: listed only after you type the code you were given.

  It only touches addon folders that come from Yungslaya's GitHub releases.
  Old versions are kept in %LOCALAPPDATA%\DragbagsAddonUpdater\backup.

  Run modes:
    (no args)      window
    -Auto          no window: update installed addons, show a note if anything changed
    -List          print what it finds (for testing)
    -AddonsPath    use this AddOns folder instead of finding one
#>
param(
    [switch]$Auto,
    [switch]$List,
    [switch]$SelfTest,
    [string]$AddonsPath
)

$ErrorActionPreference = 'Stop'
$Owner    = 'Yungslaya'
$AppName  = 'DragbagsAddonUpdater'
$AppTitle = 'Dragbags Addon Updater'
$AppVer   = '1.3.1'
$Skip     = @('DragbagsAddonUpdater')          # repos that are not addons
# Helper apps: one file attached to an addon's release. Its version is the release version.
$Apps     = @()  # No desktop helper apps are currently offered.
# Files inside an addon folder that belong to the player and survive an update.
$Keep     = @{ MarketLedger = @('LedgerPlan.lua'); ProfessionPal = @('LedgerPlan.lua') }
# Where helper apps live. New installs go in the first one; an existing copy in any of them is updated in place
# (Documents can be the OneDrive folder or the plain one in the user profile).
$AppsRoots  = @([Environment]::GetFolderPath('MyDocuments'), (Join-Path $env:USERPROFILE 'Documents')) | Select-Object -Unique
$DesktopDir = [Environment]::GetFolderPath('Desktop')
$DataDir  = Join-Path $env:LOCALAPPDATA $AppName
$CfgFile  = Join-Path $DataDir 'config.json'
$LogFile  = Join-Path $DataDir 'updater.log'
$TaskName = 'Dragbags Addon Updater'

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
New-Item -ItemType Directory -Force -Path $DataDir | Out-Null

function Write-Log([string]$msg) {
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
}

# ---------- settings ----------
function Get-Config {
    if (Test-Path $CfgFile) {
        try { return (Get-Content $CfgFile -Raw | ConvertFrom-Json) } catch { }
    }
    return [pscustomobject]@{ addonsPath = $null }
}
function Save-Config($cfg) {
    $cfg | ConvertTo-Json | Set-Content -Path $CfgFile -Encoding UTF8
}

# ---------- find the AddOns folder ----------
function Test-AddonsDir([string]$p) {
    return ($p -and (Test-Path $p) -and ((Split-Path $p -Leaf) -eq 'AddOns'))
}

# Accepts the WoW folder, the _forever_ folder, Interface or AddOns and returns ...\_forever_\Interface\AddOns
function Resolve-AddonsDir([string]$p) {
    if (-not $p) { return $null }
    $p = $p.TrimEnd('\')
    $tries = @($p, (Join-Path $p 'AddOns'), (Join-Path $p 'Interface\AddOns'), (Join-Path $p '_forever_\Interface\AddOns'))
    foreach ($t in $tries) { if (Test-AddonsDir $t) { return (Resolve-Path $t).Path } }
    # Interface exists but no AddOns yet: create it
    foreach ($t in @((Join-Path $p 'Interface'), (Join-Path $p '_forever_\Interface'))) {
        if (Test-Path $t) { $a = Join-Path $t 'AddOns'; New-Item -ItemType Directory -Force -Path $a | Out-Null; return $a }
    }
    return $null
}

function Find-AddonsDir {
    $cfg = Get-Config
    if ($cfg.addonsPath -and (Test-AddonsDir $cfg.addonsPath)) { return $cfg.addonsPath }
    $cands = @()
    foreach ($key in @('HKLM:\SOFTWARE\WOW6432Node\Blizzard Entertainment\World of Warcraft',
                       'HKLM:\SOFTWARE\Blizzard Entertainment\World of Warcraft')) {
        try {
            $ip = (Get-ItemProperty -Path $key -ErrorAction Stop).InstallPath
            if ($ip) { $cands += $ip; $cands += (Split-Path ($ip.TrimEnd('\')) -Parent) }
        } catch { }
    }
    foreach ($d in (Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Free -ne $null })) {
        $root = $d.Root
        $cands += (Join-Path $root 'Program Files (x86)\World of Warcraft')
        $cands += (Join-Path $root 'Program Files\World of Warcraft')
        $cands += (Join-Path $root 'World of Warcraft')
        $cands += (Join-Path $root 'Games\World of Warcraft')
        $cands += (Join-Path $root 'Battle.net\World of Warcraft')
    }
    foreach ($c in $cands) {
        $r = Resolve-AddonsDir $c
        if ($r -and ($r -like '*_forever_*')) { return $r }
    }
    return $null
}

# ---------- GitHub ----------
$Headers = @{ 'User-Agent' = "$AppName/$AppVer"; 'Accept' = 'application/vnd.github+json' }

# ---------- private addons (need a code) ----------
# A private addon is a locked file on this updater's own "locked" release: <Addon>-<version>.locked.
# Only the right code opens it. Without a code that opens it, it is not listed at all.
# File: "DBL1", 16 bytes salt, 16 bytes IV, the zip (AES-256), then a 32 byte check (HMAC-SHA256).
$LockedRepo = 'DragbagsAddonUpdater'
$LockedTag  = 'locked'

function Get-LockKeys([string]$code, [byte[]]$salt) {
    $kdf = [System.Security.Cryptography.Rfc2898DeriveBytes]::new($code, $salt, 200000, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    try { return ,($kdf.GetBytes(64)) } finally { $kdf.Dispose() }
}

# The zip inside a locked file, or nothing when the code is wrong or the file is damaged.
function Unprotect-Locked([byte[]]$data, [string]$code) {
    if (-not $data -or $data.Length -lt 84 -or -not $code) { return $null }
    if ($data[0] -ne 0x44 -or $data[1] -ne 0x42 -or $data[2] -ne 0x4C -or $data[3] -ne 0x31) { return $null }
    $salt = New-Object byte[] 16; [Array]::Copy($data, 4, $salt, 0, 16)
    $iv   = New-Object byte[] 16; [Array]::Copy($data, 20, $iv, 0, 16)
    $keys = Get-LockKeys $code $salt
    $encKey = New-Object byte[] 32; [Array]::Copy($keys, 0, $encKey, 0, 32)
    $macKey = New-Object byte[] 32; [Array]::Copy($keys, 32, $macKey, 0, 32)
    $bodyLen = $data.Length - 32
    $hmac = [System.Security.Cryptography.HMACSHA256]::new($macKey)
    try { $mac = $hmac.ComputeHash($data, 0, $bodyLen) } finally { $hmac.Dispose() }
    $diff = 0
    for ($i = 0; $i -lt 32; $i++) { $diff = $diff -bor ($mac[$i] -bxor $data[$bodyLen + $i]) }
    if ($diff -ne 0) { return $null }
    $aes = [System.Security.Cryptography.Aes]::Create()
    try {
        $aes.KeySize = 256; $aes.Mode = 'CBC'; $aes.Padding = 'PKCS7'; $aes.Key = $encKey; $aes.IV = $iv
        $dec = $aes.CreateDecryptor()
        return ,($dec.TransformFinalBlock($data, 36, $bodyLen - 36))
    } finally { $aes.Dispose() }
}

# The change notes packed with a private addon (notes.txt at the top of its zip), or nothing.
function Get-ZipNotes([byte[]]$zip) {
    try {
        Add-Type -AssemblyName System.IO.Compression
        $ms = [System.IO.MemoryStream]::new($zip)
        $ar = [System.IO.Compression.ZipArchive]::new($ms)
        try {
            $e = $ar.GetEntry('notes.txt')
            if (-not $e) { return $null }
            $rd = [System.IO.StreamReader]::new($e.Open())
            try { return $rd.ReadToEnd() } finally { $rd.Dispose() }
        } finally { $ar.Dispose(); $ms.Dispose() }
    } catch { return $null }
}

# Saved codes. They are stored scrambled for this Windows user only.
# Windows data protection (DPAPI) through .NET, in the same hex format the 1.3.0 SecureString save wrote,
# so codes saved by 1.3.0 still read. No SecureString cmdlets: on some PCs their module will not load.
function Protect-Code([string]$code) {
    Add-Type -AssemblyName System.Security
    $bytes = [System.Text.Encoding]::Unicode.GetBytes($code)
    $enc = [System.Security.Cryptography.ProtectedData]::Protect($bytes, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
    return (($enc | ForEach-Object { $_.ToString('x2') }) -join '')
}
function Unprotect-Code([string]$hex) {
    Add-Type -AssemblyName System.Security
    $bytes = [byte[]]::new($hex.Length / 2)
    for ($i = 0; $i -lt $bytes.Length; $i++) { $bytes[$i] = [Convert]::ToByte($hex.Substring($i * 2, 2), 16) }
    $dec = [System.Security.Cryptography.ProtectedData]::Unprotect($bytes, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
    return [System.Text.Encoding]::Unicode.GetString($dec)
}
function Get-PrivateCodes {
    $out = @(@($script:SessionCodes) | Where-Object { $_ })
    $cfg = Get-Config
    foreach ($p in @($cfg.privateCodes)) {
        if (-not $p) { continue }
        try { $out += (Unprotect-Code $p) } catch { }
    }
    return $out
}
function Add-PrivateCode([string]$code) {
    $cfg = Get-Config
    $saved = @()
    foreach ($p in @($cfg.privateCodes)) { if ($p) { try { $saved += (Unprotect-Code $p) } catch { } } }
    if ($saved -contains $code) { return }
    $list = @(@($cfg.privateCodes) | Where-Object { $_ })
    $list += (Protect-Code $code)
    $cfg | Add-Member -NotePropertyName privateCodes -NotePropertyValue $list -Force
    Save-Config $cfg
}

# The private addons these codes open.
function Get-LockedAddons($codes) {
    $codes = @($codes | Where-Object { $_ })
    $out = @()
    if ($codes.Count -eq 0) { return $out }
    try { $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$Owner/$LockedRepo/releases/tags/$LockedTag" -Headers $Headers }
    catch { return $out }   # nothing private published
    foreach ($asset in @($rel.assets)) {
        if ($asset.name -notmatch '^(.+)-(\d+(?:\.\d+)+)\.locked$') { continue }
        $name = $Matches[1]; $ver = $Matches[2]
        $data = $null
        $tmp = Join-Path $env:TEMP ("$AppName-" + [guid]::NewGuid().ToString('N') + '.locked')
        try {
            Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $tmp -Headers $Headers -UseBasicParsing
            $data = [System.IO.File]::ReadAllBytes($tmp)
        } catch { $data = $null }
        finally { Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue }
        if (-not $data) { continue }
        foreach ($c in $codes) {
            $zip = Unprotect-Locked $data $c
            if (-not $zip) { continue }
            $out += [pscustomobject]@{
                Name        = $name
                Kind        = 'addon'
                Locked      = $true
                Code        = $c
                Latest      = $ver
                Url         = $asset.browser_download_url
                Description = 'Private addon.'
                ReleaseUrl  = $null
                Notes       = (Get-ZipNotes $zip)
            }
            break
        }
    }
    return $out
}

function Get-RemoteAddons {
    $repos = Invoke-RestMethod -Uri "https://api.github.com/users/$Owner/repos?per_page=100&type=owner" -Headers $Headers
    $out = @()
    foreach ($r in $repos) {
        if ($r.fork -or $r.archived -or ($Skip -contains $r.name)) { continue }
        try {
            $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$Owner/$($r.name)/releases/latest" -Headers $Headers
        } catch { continue }   # no release yet
        $zip = $rel.assets | Where-Object { $_.name -eq "$($r.name).zip" } | Select-Object -First 1
        if (-not $zip) { $zip = $rel.assets | Where-Object { $_.name -like '*.zip' } | Select-Object -First 1 }
        if (-not $zip) { continue }
        $latest = ($rel.tag_name -replace '^[vV]', '')
        $out += [pscustomobject]@{
            Name        = $r.name
            Kind        = 'addon'
            Latest      = $latest
            Url         = $zip.browser_download_url
            Description = $r.description
            ReleaseUrl  = $rel.html_url
            Notes       = $rel.body
        }
        foreach ($app in ($Apps | Where-Object { $_.Repo -eq $r.name })) {
            $file = $rel.assets | Where-Object { $_.name -eq $app.Asset } | Select-Object -First 1
            if (-not $file) { continue }
            $out += [pscustomobject]@{
                Name        = $app.Title
                Kind        = 'app'
                App         = $app
                Latest      = $latest
                Url         = $file.browser_download_url
                Description = $app.Description
                ReleaseUrl  = $rel.html_url
                Notes       = $rel.body
            }
        }
    }
    # private addons: only the ones a saved code opens. A problem here never hides the normal list.
    try { $out += @(Get-LockedAddons (Get-PrivateCodes)) } catch { }
    return $out
}

# ---------- helper apps ----------
function Get-AppPath($app) {
    $paths = @($AppsRoots | ForEach-Object { Join-Path (Join-Path $_ $app.Folder) $app.File })
    foreach ($p in $paths) { if (Test-Path $p) { return $p } }
    return $paths[0]
}

# The app file carries its version as a line like: VERSION = "1.2.16"
function Get-FileVersion([string]$path) {
    if (-not (Test-Path $path)) { return $null }
    $line = Select-String -Path $path -Pattern '^VERSION\s*=\s*"([^"]+)"' | Select-Object -First 1
    if ($line) { return $line.Matches[0].Groups[1].Value.Trim() }
    return '0.0.0'      # a copy from before versions were added
}

function Find-Pythonw {
    foreach ($hive in @('HKCU:', 'HKLM:')) {
        $keys = Get-ChildItem "$hive\Software\Python\PythonCore" -ErrorAction SilentlyContinue | Sort-Object PSChildName -Descending
        foreach ($k in $keys) {
            try {
                $dir = (Get-ItemProperty -Path (Join-Path $k.PSPath 'InstallPath') -ErrorAction Stop).'(default)'
                $exe = Join-Path $dir 'pythonw.exe'
                if (Test-Path $exe) { return $exe }
            } catch { }
        }
    }
    $cmd = Get-Command pythonw.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd -and $cmd.Source -notlike '*WindowsApps*') { return $cmd.Source }
    $found = Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Programs\Python') -Filter pythonw.exe -Recurse -Depth 1 -ErrorAction SilentlyContinue |
        Sort-Object FullName -Descending | Select-Object -First 1
    if ($found) { return $found.FullName }
    return $null
}

function Get-LocalVersion([string]$addons, $item) {
    if ($item.Kind -eq 'app') { return (Get-FileVersion (Get-AppPath $item.App)) }
    return (Get-InstalledVersion $addons $item.Name)
}

function Install-App([string]$addons, $item) {
    Assert-InstallAllowed $addons $item
    $work = Join-Path $env:TEMP ("$AppName-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    try {
        $new = Join-Path $work $item.App.Asset
        Invoke-WebRequest -Uri $item.Url -OutFile $new -Headers $Headers -UseBasicParsing
        if ((Get-FileVersion $new) -ne $item.Latest) { throw 'Downloaded app version does not match its release. Kept your files.' }
        $dest = Get-AppPath $item.App
        New-Item -ItemType Directory -Force -Path (Split-Path $dest -Parent) | Out-Null
        if (Test-Path $dest) {
            $bakDir = Join-Path $DataDir 'backup'
            New-Item -ItemType Directory -Force -Path $bakDir | Out-Null
            $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
            Copy-Item -Path $dest -Destination (Join-Path $bakDir ($item.App.Folder + '-' + $stamp + '.pyw')) -Force
            Get-ChildItem $bakDir -File | Where-Object { $_.Name -like ($item.App.Folder + '-*.pyw') } |
                Sort-Object Name -Descending | Select-Object -Skip 2 | Remove-Item -Force
        }
        Copy-Item -Path $new -Destination $dest -Force
        # a Desktop shortcut, made once; an existing one is left alone
        $python = Find-Pythonw
        $lnk = Join-Path $DesktopDir ($item.App.Title + '.lnk')
        if (-not (Test-Path $lnk)) {
            $s = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk)
            if ($python) { $s.TargetPath = $python; $s.Arguments = '"' + $dest + '"' } else { $s.TargetPath = $dest }
            $s.WorkingDirectory = (Split-Path $dest -Parent)
            $s.Description = $item.App.Title
            $s.Save()
        }
        if (-not $python) { $script:AppNote = "$($item.App.Title) needs Python 3. Get it from python.org, then open the Desktop shortcut." }
        Write-Log ("Installed {0} {1} -> {2}" -f $item.Name, $item.Latest, $dest)
    } finally {
        Remove-Item -Path $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ---------- local versions ----------
function Get-InstalledVersion([string]$addons, [string]$name) {
    $toc = Join-Path $addons "$name\$name.toc"
    if (-not (Test-Path $toc)) {
        $any = Get-ChildItem -Path (Join-Path $addons $name) -Filter '*.toc' -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $any) { return $null }
        $toc = $any.FullName
    }
    $line = Select-String -Path $toc -Pattern '^##\s*Version:\s*(.+)$' | Select-Object -First 1
    if ($line) { return $line.Matches[0].Groups[1].Value.Trim() }
    return '?'
}

function Get-VersionState([string]$latest, [string]$installed) {
    if (-not $installed) { return 'Not installed' }
    $a = $null; $b = $null
    if ([version]::TryParse($latest, [ref]$a) -and [version]::TryParse($installed, [ref]$b)) {
        if ($a -gt $b) { return 'Update ready' }
        if ($a -lt $b) { return 'Local copy is newer' }
        return 'Up to date'
    }
    if ($latest -eq $installed -and $installed -ne '?') { return 'Up to date' }
    return 'Check version'
}

function Test-Newer([string]$latest, [string]$installed) {
    return ((Get-VersionState $latest $installed) -eq 'Update ready')
}

function Assert-InstallAllowed([string]$addons, $addon) {
    $state = Get-VersionState $addon.Latest (Get-LocalVersion $addons $addon)
    if ($state -eq 'Local copy is newer') { throw "$($addon.Name): your local copy is newer than GitHub. Kept your files." }
    if ($state -eq 'Check version') { throw "$($addon.Name): cannot compare versions. Kept your files." }
}

function Get-NotesText($addon) {
    $text = "$($addon.Name) $($addon.Latest)`r`n"
    if ($addon.State -eq 'Local copy is newer') {
        $text += "Your local version $($addon.Installed) is newer. These notes describe GitHub's release only.`r`n`r`n"
    } else { $text += "`r`n" }
    if ([string]::IsNullOrWhiteSpace($addon.Notes)) { return $text + 'No change notes were added to this release.' }
    $body = $addon.Notes -replace '(?m)^#{1,6}\s*', '' -replace '\*\*', '' -replace '`', ''
    return $text + $body
}

function Get-Status([string]$addons) {
    $remote = Get-RemoteAddons
    foreach ($r in $remote) {
        $inst = Get-LocalVersion $addons $r
        $state = Get-VersionState $r.Latest $inst
        $r | Add-Member -NotePropertyName Installed -NotePropertyValue $inst -Force
        $r | Add-Member -NotePropertyName State -NotePropertyValue $state -Force
    }
    return $remote
}

# ---------- install / update one addon ----------
function Install-Addon([string]$addons, $addon) {
    if ($addon.Kind -eq 'app') { Install-App $addons $addon; return }
    Assert-InstallAllowed $addons $addon
    $work = Join-Path $env:TEMP ("$AppName-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    try {
        $zip = Join-Path $work 'addon.zip'
        if ($addon.Locked) {
            $lk = Join-Path $work 'addon.locked'
            Invoke-WebRequest -Uri $addon.Url -OutFile $lk -Headers $Headers -UseBasicParsing
            $bytes = Unprotect-Locked ([System.IO.File]::ReadAllBytes($lk)) $addon.Code
            if (-not $bytes) { throw "Your code no longer opens $($addon.Name). Ask for the new code." }
            [System.IO.File]::WriteAllBytes($zip, $bytes)
        } else {
            Invoke-WebRequest -Uri $addon.Url -OutFile $zip -Headers $Headers -UseBasicParsing
        }
        $ex = Join-Path $work 'x'
        Expand-Archive -Path $zip -DestinationPath $ex -Force
        # the addon folders are the top-level folders that hold a .toc
        $folders = @(Get-ChildItem -Path $ex -Directory | Where-Object { Get-ChildItem -Path $_.FullName -Filter '*.toc' -File })
        if ($folders.Count -ne 1 -or $folders[0].Name -ne $addon.Name) { throw "The download for $($addon.Name) has no addon folder inside." }
        $packageVersion = Get-InstalledVersion $ex $addon.Name
        if ($packageVersion -ne $addon.Latest) { throw 'Downloaded addon version does not match its release. Kept your files.' }
        Assert-InstallAllowed $addons $addon
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
        foreach ($f in $folders) {
            $dest = Join-Path $addons $f.Name
            $bak = $null
            if (Test-Path $dest) {
                $bak = Join-Path $DataDir ("backup\" + $f.Name + "-" + $stamp)
                New-Item -ItemType Directory -Force -Path (Split-Path $bak -Parent) | Out-Null
                Move-Item -Path $dest -Destination $bak
                # keep only the 2 newest backups of this addon
                Get-ChildItem (Split-Path $bak -Parent) -Directory | Where-Object { $_.Name -like ($f.Name + '-*') } |
                    Sort-Object Name -Descending | Select-Object -Skip 2 | Remove-Item -Recurse -Force
            }
            Copy-Item -Path $f.FullName -Destination $dest -Recurse -Force
            # put the player's own files back (their Market Ledger plan)
            if ($bak -and $Keep[$f.Name]) {
                foreach ($k in $Keep[$f.Name]) {
                    $old = Join-Path $bak $k
                    if (Test-Path $old) { Copy-Item -Path $old -Destination (Join-Path $dest $k) -Force }
                }
            }
        }
        Write-Log ("Installed {0} {1} -> {2}" -f $addon.Name, $addon.Latest, $addons)
    } finally {
        Remove-Item -Path $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Test-WowRunning { return [bool](Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '^Wow' }) }

# ---------- auto-update at Windows login ----------
function Get-AutoEnabled { return [bool](Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) }

function Set-AutoEnabled([bool]$on) {
    if ($on) {
        # keep a copy in AppData so the task still works if the download folder is deleted
        $self = Join-Path $DataDir 'updater.ps1'
        if ($PSCommandPath -ne $self) { Copy-Item -Path $PSCommandPath -Destination $self -Force }
        $arg = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $self + '" -Auto'
        $action  = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
        $trigger.Delay = 'PT1M'
        $set     = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $set -Description 'Keeps Yungslaya''s WoW addons up to date.' -Force | Out-Null
        Write-Log 'Auto-update at login: on'
    } else {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
        Write-Log 'Auto-update at login: off'
    }
}

# ---------- silent mode ----------
function Show-Note([string]$text) {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $n = New-Object System.Windows.Forms.NotifyIcon
    $n.Icon = [System.Drawing.SystemIcons]::Information
    $n.BalloonTipTitle = $AppTitle
    $n.BalloonTipText = $text
    $n.Visible = $true
    $n.ShowBalloonTip(8000)
    Start-Sleep -Seconds 9
    $n.Dispose()
}

function Invoke-Auto([string]$addons) {
    if (-not $addons) { Write-Log 'Auto: no AddOns folder found'; return }
    $done = @()
    foreach ($a in (Get-Status $addons)) {
        if ($a.State -eq 'Update ready') {
            try { Install-Addon $addons $a; $done += "$($a.Name) $($a.Latest)" }
            catch { Write-Log ("Auto: failed {0}: {1}" -f $a.Name, $_.Exception.Message) }
        }
    }
    if ($done.Count -gt 0) {
        $msg = 'Updated: ' + ($done -join ', ')
        if (Test-WowRunning) { $msg += '. Type /reload in game.' }
        Show-Note $msg
    }
    Write-Log ('Auto: checked, updated ' + $done.Count)
}

# ---------- entry: non-window modes ----------
if (-not $AddonsPath) { $AddonsPath = Find-AddonsDir } else { $AddonsPath = Resolve-AddonsDir $AddonsPath }

if ($List) {
    "AddOns folder: $AddonsPath"
    if ($AddonsPath) { Get-Status $AddonsPath | Format-Table Name, Kind, Installed, Latest, State -AutoSize | Out-String -Width 200 }
    return
}
if ($Auto) {
    try { Invoke-Auto $AddonsPath } catch { Write-Log ('Auto error: ' + $_.Exception.Message) }
    return
}

# ---------- window ----------
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$font     = New-Object System.Drawing.Font('Segoe UI', 12)
$fontBold = New-Object System.Drawing.Font('Segoe UI', 12, [System.Drawing.FontStyle]::Bold)
$fontBig  = New-Object System.Drawing.Font('Segoe UI', 18, [System.Drawing.FontStyle]::Bold)
$gold     = [System.Drawing.Color]::FromArgb(227, 178, 79)
$ink      = [System.Drawing.Color]::FromArgb(27, 20, 6)
$bg       = [System.Drawing.Color]::FromArgb(24, 26, 30)
$panel    = [System.Drawing.Color]::FromArgb(33, 36, 42)
$fg       = [System.Drawing.Color]::FromArgb(236, 230, 216)
$muted    = [System.Drawing.Color]::FromArgb(164, 158, 145)
$green    = [System.Drawing.Color]::FromArgb(70, 200, 105)

$form = New-Object System.Windows.Forms.Form
$form.Text = "$AppTitle $AppVer"
$form.Size = New-Object System.Drawing.Size(840, 720)
$form.MinimumSize = New-Object System.Drawing.Size(800, 690)
$form.StartPosition = 'CenterScreen'
$form.BackColor = $bg
$form.ForeColor = $fg
$form.Font = $font

$title = New-Object System.Windows.Forms.Label
$title.Text = "$AppTitle $AppVer"
$title.Font = $fontBig
$title.ForeColor = $gold
$title.AutoSize = $true
$title.Location = New-Object System.Drawing.Point(20, 16)
$form.Controls.Add($title)

$pathLabel = New-Object System.Windows.Forms.Label
$pathLabel.AutoSize = $false
$pathLabel.Size = New-Object System.Drawing.Size(600, 48)
$pathLabel.Location = New-Object System.Drawing.Point(22, 60)
$pathLabel.ForeColor = $muted
$form.Controls.Add($pathLabel)

$changeBtn = New-Object System.Windows.Forms.Button
$changeBtn.Text = 'Change folder'
$changeBtn.Size = New-Object System.Drawing.Size(140, 36)
$changeBtn.Location = New-Object System.Drawing.Point(670, 62)
$changeBtn.Anchor = 'Top, Right'
$changeBtn.FlatStyle = 'Flat'
$changeBtn.ForeColor = $fg
$form.Controls.Add($changeBtn)

$grid = New-Object System.Windows.Forms.ListView
$grid.View = 'Details'
$grid.FullRowSelect = $true
$grid.CheckBoxes = $true
$grid.Location = New-Object System.Drawing.Point(22, 116)
$grid.Size = New-Object System.Drawing.Size(788, 180)
$grid.Anchor = 'Top, Left, Right'
$grid.MultiSelect = $false
$grid.HideSelection = $false
$grid.BackColor = $panel
$grid.ForeColor = $fg
$grid.BorderStyle = 'FixedSingle'
[void]$grid.Columns.Add('Addon', 300)
[void]$grid.Columns.Add('You have', 110)
[void]$grid.Columns.Add('On GitHub', 110)
[void]$grid.Columns.Add('Status', 240)
$form.Controls.Add($grid)

$updateBtn = New-Object System.Windows.Forms.Button
$updateBtn.Text = 'Update / Install'
$updateBtn.Font = $fontBold
$updateBtn.Size = New-Object System.Drawing.Size(220, 48)
$updateBtn.Location = New-Object System.Drawing.Point(22, 540)
$updateBtn.Anchor = 'Bottom, Left'
$updateBtn.BackColor = $gold
$updateBtn.ForeColor = $ink
$updateBtn.FlatStyle = 'Flat'
$form.Controls.Add($updateBtn)

$refreshBtn = New-Object System.Windows.Forms.Button
$refreshBtn.Text = 'Check again'
$refreshBtn.Size = New-Object System.Drawing.Size(150, 48)
$refreshBtn.Location = New-Object System.Drawing.Point(254, 540)
$refreshBtn.Anchor = 'Bottom, Left'
$refreshBtn.FlatStyle = 'Flat'
$refreshBtn.ForeColor = $fg
$form.Controls.Add($refreshBtn)

$codeBtn = New-Object System.Windows.Forms.Button
$codeBtn.Text = 'Private code'
$codeBtn.Size = New-Object System.Drawing.Size(160, 48)
$codeBtn.Location = New-Object System.Drawing.Point(416, 540)
$codeBtn.Anchor = 'Bottom, Left'
$codeBtn.FlatStyle = 'Flat'
$codeBtn.ForeColor = $fg
$form.Controls.Add($codeBtn)

$autoBox = New-Object System.Windows.Forms.CheckBox
$autoBox.Text = 'Update automatically when I log in to Windows'
$autoBox.AutoSize = $true
$autoBox.Location = New-Object System.Drawing.Point(24, 600)
$autoBox.Anchor = 'Bottom, Left'
$autoBox.ForeColor = $fg
$form.Controls.Add($autoBox)

$status = New-Object System.Windows.Forms.Label
$status.AutoSize = $false
$status.Size = New-Object System.Drawing.Size(788, 40)
$status.Location = New-Object System.Drawing.Point(22, 634)
$status.Anchor = 'Bottom, Left, Right'
$status.ForeColor = $muted
$form.Controls.Add($status)


$notesLabel = New-Object System.Windows.Forms.Label
$notesLabel.Text = 'What changed - select an addon above'
$notesLabel.Font = $fontBold
$notesLabel.AutoSize = $true
$notesLabel.Location = New-Object System.Drawing.Point(22, 310)
$form.Controls.Add($notesLabel)

$notes = New-Object System.Windows.Forms.RichTextBox
$notes.Location = New-Object System.Drawing.Point(22, 342)
$notes.Size = New-Object System.Drawing.Size(788, 180)
$notes.Anchor = 'Top, Bottom, Left, Right'
$notes.ReadOnly = $true
$notes.BackColor = $panel
$notes.ForeColor = $fg
$notes.Font = $font
$notes.BorderStyle = 'FixedSingle'
$notes.DetectUrls = $false
$notes.Text = 'Select an addon to read its latest release notes.'
$form.Controls.Add($notes)

$releaseBtn = New-Object System.Windows.Forms.Button
$releaseBtn.Text = 'Release page'
$releaseBtn.Size = New-Object System.Drawing.Size(160, 48)
$releaseBtn.Location = New-Object System.Drawing.Point(650, 540)
$releaseBtn.Anchor = 'Bottom, Right'
$releaseBtn.FlatStyle = 'Flat'
$releaseBtn.Enabled = $false
$form.Controls.Add($releaseBtn)

$grid.Add_SelectedIndexChanged({
    $releaseBtn.Enabled = $false
    if ($grid.SelectedItems.Count -gt 0) {
        $a = $grid.SelectedItems[0].Tag
        $notes.Text = Get-NotesText $a
        $releaseBtn.Enabled = [bool]($a.ReleaseUrl -like "https://github.com/$Owner/*/releases/*")
    }
})
$releaseBtn.Add_Click({
    if ($grid.SelectedItems.Count -gt 0) {
        $url = $grid.SelectedItems[0].Tag.ReleaseUrl
        if ($url -like "https://github.com/$Owner/*/releases/*") { Start-Process $url }
    }
})

$script:addons = $AddonsPath
$script:items = @()

function Set-Status([string]$t, $color) {
    $status.Text = $t
    if ($color) { $status.ForeColor = $color } else { $status.ForeColor = $muted }
    $form.Refresh()
}

function Show-Path {
    if ($script:addons) { $pathLabel.Text = "Your AddOns folder:`n$($script:addons)" }
    else { $pathLabel.Text = "Couldn't find WoW: Forever. Click 'Change folder' and pick your World of Warcraft folder." }
}

function Load-List {
    $grid.Items.Clear()
    $notes.Text = 'Select an addon to read its latest release notes.'
    $releaseBtn.Enabled = $false
    Show-Path
    if (-not $script:addons) { Set-Status 'Pick your WoW folder first.'; return }
    Set-Status 'Checking GitHub...'
    try { $script:items = @(Get-Status $script:addons) }
    catch { Set-Status ("Couldn't reach GitHub. Check your internet and click 'Check again'.") $gold; return }
    $ready = 0; $ahead = 0; $unknown = 0
    # Tell ProfessionPal players Market Ledger works with it. Text only: nothing is ticked or installed for them.
    $hasPal = @($script:items | Where-Object { $_.Name -eq 'ProfessionPal' -and $_.Installed }).Count -gt 0
    foreach ($a in $script:items) {
        $label = $a.Name
        if ($a.Kind -eq 'app') { $label += ' (app)' }
        if ($a.Locked) { $label += ' (private)' }
        if ($hasPal -and $a.Kind -eq 'addon' -and $a.Name -eq 'MarketLedger' -and -not $a.Installed) {
            $label += ' - works with ProfessionPal'
        }
        $row = New-Object System.Windows.Forms.ListViewItem($label)
        $have = '-'
        if ($a.Installed) { $have = $a.Installed }
        [void]$row.SubItems.Add($have)
        [void]$row.SubItems.Add($a.Latest)
        [void]$row.SubItems.Add($a.State)
        $row.Tag = $a
        $row.ToolTipText = $a.Description
        if ($a.State -eq 'Update ready') { $row.Checked = $true; $row.ForeColor = $gold; $ready++ }
        elseif ($a.State -eq 'Up to date') { $row.ForeColor = $green }
        elseif ($a.State -eq 'Local copy is newer') { $row.ForeColor = $gold; $ahead++ }
        elseif ($a.State -eq 'Check version') { $row.ForeColor = $gold; $unknown++ }
        [void]$grid.Items.Add($row)
    }
    if ($script:items.Count -eq 0) { Set-Status 'No addons published yet.' }
    elseif ($ready -gt 0) { Set-Status ("$ready update(s) ready. Click 'Update / Install'.") $gold }
    elseif ($ahead -gt 0 -or $unknown -gt 0) { Set-Status "$ahead local addon(s) newer than GitHub; $unknown version(s) need checking. Your files are kept." $gold }
    else { Set-Status 'Installed addons match GitHub. Select an addon to see what changed.' $green }
    $selected = @($grid.Items | Where-Object { $_.Tag.State -eq 'Update ready' } | Select-Object -First 1)
    if (-not $selected) { $selected = @($grid.Items | Where-Object { $_.Tag.Name -eq 'ProfessionPal' } | Select-Object -First 1) }
    if (-not $selected -and $grid.Items.Count -gt 0) { $selected = @($grid.Items[0]) }
    if ($selected) { $selected[0].Selected = $true }
}

$changeBtn.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = 'Pick your World of Warcraft folder (or its _forever_ folder)'
    if ($dlg.ShowDialog() -eq 'OK') {
        $r = Resolve-AddonsDir $dlg.SelectedPath
        if ($r) {
            $script:addons = $r
            $cfg = Get-Config; $cfg | Add-Member -NotePropertyName addonsPath -NotePropertyValue $r -Force; Save-Config $cfg
            Load-List
        } else { Set-Status "That folder isn't a WoW: Forever install. Pick the World of Warcraft folder." $gold }
    }
})

$refreshBtn.Add_Click({ Load-List })

# Ask for a code in a small window. Returns the code, or nothing when cancelled.
function Read-PrivateCode {
    $d = New-Object System.Windows.Forms.Form
    $d.Text = 'Private code'
    $d.ClientSize = New-Object System.Drawing.Size(500, 170)
    $d.StartPosition = 'CenterParent'
    $d.FormBorderStyle = 'FixedDialog'
    $d.MaximizeBox = $false; $d.MinimizeBox = $false
    $d.BackColor = $bg; $d.ForeColor = $fg; $d.Font = $font
    $l = New-Object System.Windows.Forms.Label
    $l.Text = 'Type the code you were given:'
    $l.AutoSize = $true
    $l.Location = New-Object System.Drawing.Point(20, 18)
    $d.Controls.Add($l)
    $t = New-Object System.Windows.Forms.TextBox
    $t.Size = New-Object System.Drawing.Size(460, 30)
    $t.Location = New-Object System.Drawing.Point(20, 54)
    $d.Controls.Add($t)
    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'Unlock'
    $ok.Font = $fontBold
    $ok.Size = New-Object System.Drawing.Size(140, 44)
    $ok.Location = New-Object System.Drawing.Point(20, 108)
    $ok.BackColor = $gold; $ok.ForeColor = $ink; $ok.FlatStyle = 'Flat'
    $ok.DialogResult = 'OK'
    $d.Controls.Add($ok)
    $no = New-Object System.Windows.Forms.Button
    $no.Text = 'Cancel'
    $no.Size = New-Object System.Drawing.Size(120, 44)
    $no.Location = New-Object System.Drawing.Point(172, 108)
    $no.FlatStyle = 'Flat'; $no.ForeColor = $fg
    $no.DialogResult = 'Cancel'
    $d.Controls.Add($no)
    $d.AcceptButton = $ok; $d.CancelButton = $no
    try {
        if ($d.ShowDialog($form) -eq 'OK') { return $t.Text.Trim() }
        return $null
    } finally { $d.Dispose() }
}

$codeBtn.Add_Click({
    $code = Read-PrivateCode
    if (-not $code) { return }
    Set-Status 'Checking the code...'
    $found = @()
    try { $found = @(Get-LockedAddons @($code)) } catch { }
    if ($found.Count -eq 0) { Set-Status 'That code did not unlock anything. Check the spelling. Capital letters count.' $gold; return }
    # Remember it for this run even if saving fails, so the unlock still works now.
    $script:SessionCodes = @(@($script:SessionCodes) + $code | Where-Object { $_ } | Select-Object -Unique)
    try { Add-PrivateCode $code } catch { Write-Log ('Could not save the code: ' + $_.Exception.Message) }
    Load-List
    Set-Status ('Unlocked: ' + (($found | ForEach-Object { $_.Name }) -join ', ') + ". Tick it and click 'Update / Install'.") $green
})

$updateBtn.Add_Click({
    $picked = @($grid.Items | Where-Object { $_.Checked } | ForEach-Object { $_.Tag })
    if ($picked.Count -eq 0) { Set-Status 'Tick the addons you want first.'; return }
    $updateBtn.Enabled = $false
    $ok = @(); $bad = @(); $script:AppNote = $null
    foreach ($a in $picked) {
        Set-Status ("Getting {0} {1}..." -f $a.Name, $a.Latest)
        try { Install-Addon $script:addons $a; $ok += $a.Name }
        catch { $bad += $a.Name; Write-Log ("Failed {0}: {1}" -f $a.Name, $_.Exception.Message) }
    }
    $updateBtn.Enabled = $true
    Load-List
    $msg = ''
    if ($ok.Count -gt 0) { $msg = 'Done: ' + ($ok -join ', ') + '.' }
    if ($bad.Count -gt 0) { $msg += ' Failed: ' + ($bad -join ', ') + ' (see log).' }
    if ((Test-WowRunning) -and $ok.Count -gt 0) { $msg += ' Type /reload in game.' }
    if ($script:AppNote) { $msg += ' ' + $script:AppNote }
    if ($bad.Count -gt 0 -or $script:AppNote) { Set-Status $msg $gold } else { Set-Status $msg $green }
})

$autoBox.Add_Click({
    try { Set-AutoEnabled $autoBox.Checked
          if ($autoBox.Checked) { Set-Status 'Auto-update is on. It checks a minute after you log in to Windows.' $green }
          else { Set-Status 'Auto-update is off.' } }
    catch { Set-Status ("Couldn't change auto-update: " + $_.Exception.Message) $gold }
})

$form.Add_Shown({ $autoBox.Checked = (Get-AutoEnabled); Load-List })

if ($SelfTest) { Show-Path; "window ok: $($form.Controls.Count) controls; path=$($script:addons)"; $form.Dispose(); return }
[void]$form.ShowDialog()
