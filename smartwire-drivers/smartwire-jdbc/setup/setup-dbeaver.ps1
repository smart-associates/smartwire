<#
.SYNOPSIS
  smartwire-jdbc: DBeaver self-registration for Windows, without requiring
  Java on PATH at all.

.DESCRIPTION
  Implements the SAME drivers.xml upsert Cli.java's --install-dbeaver /
  --uninstall-dbeaver does (same driver id/attributes, same per-OS config
  discovery -- here, both the Windows Store/MSIX layout and the standalone
  layout -- same guards: current-user-only, refuse while DBeaver is
  running, backup before writing, idempotent, re-parse after writing).
  Keep this script, setup-dbeaver.sh, and Cli.java behaviourally identical
  -- if they drift, users get a different result depending on platform,
  which is worse than shipping only one implementation.

  Written for Windows PowerShell 5.1 (present on every supported Windows
  version) -- deliberately does NOT require PowerShell 7 / pwsh.

  Scope: configures DBeaver for the CURRENT Windows user ONLY. Never
  writes to another user's profile, never touches anything machine-wide,
  and never needs Administrator. Paths are resolved from this user's own
  %LOCALAPPDATA% / %APPDATA% -- never a hardcoded or globbed C:\Users\*.

.PARAMETER InstallDbeaver
  Add or update the driver entry.

.PARAMETER UninstallDbeaver
  Remove the driver entry (leaves everything else, including DBeaver's
  bundled 'netezza' entry, untouched).

.PARAMETER DbeaverConfig
  Overrides auto-discovery of drivers.xml (mainly for testing). The
  resolved path must still be inside the current user's own profile.

.PARAMETER JarPath
  Overrides the jar path recorded in the <library> entry. Defaults to
  ..\dist\smartwirejdbc.jar next to this script.

.EXAMPLE
  .\setup-dbeaver.ps1 -InstallDbeaver

.EXAMPLE
  .\setup-dbeaver.ps1 -UninstallDbeaver -DbeaverConfig 'C:\temp\drivers.xml'
#>
[CmdletBinding(DefaultParameterSetName = 'Help')]
param(
    [Parameter(ParameterSetName = 'Install')]
    [switch]$InstallDbeaver,

    [Parameter(ParameterSetName = 'Uninstall')]
    [switch]$UninstallDbeaver,

    [Parameter()]
    [string]$DbeaverConfig,

    [Parameter()]
    [string]$JarPath,

    [Parameter(ParameterSetName = 'Help')]
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

$DriverId          = 'smartwire'
$DriverName         = 'SmartWire'
$DriverClass        = 'biz.smartassociates.smartwire.jdbc.SmartWireDriver'
$DriverUrlTemplate  = 'jdbc:smartwire://{host}:{port}/{database}'
$DriverPort         = '5480'
$DriverDescription  = 'Smart Associates SmartWire driver for IBM Netezza (NPS) appliances'

function Show-Usage {
    @'
Usage:
  setup-dbeaver.ps1 -InstallDbeaver [-DbeaverConfig <path>] [-JarPath <path>]
  setup-dbeaver.ps1 -UninstallDbeaver [-DbeaverConfig <path>]
  setup-dbeaver.ps1 -Help

Configures DBeaver for the CURRENT Windows user ONLY -- never another
user's profile, never anything machine-wide, no Administrator required.
Paths are resolved from this user's own %LOCALAPPDATA% / %APPDATA%, never
a hardcoded or globbed C:\Users\*.

DBeaver MUST be closed before running either command: DBeaver rewrites
its drivers.xml from its in-memory registry on exit, silently discarding
any change made while it was still open.

After installing, leave the connection's password field EMPTY to
authenticate with your Kerberos ticket: either the allowtgtsessionkey=1
registry opt-in for the built-in Windows LSA cache, or install MIT
Kerberos for Windows (needs no registry change) and run kinit first.
'@
}

if ($Help -or (-not $InstallDbeaver -and -not $UninstallDbeaver)) {
    Show-Usage
    if (-not $Help) { exit 1 }
    exit 0
}
$Action = if ($InstallDbeaver) { 'install' } else { 'uninstall' }

# ---- locate the jar (for the <library path="..."> entry) ------------------
if (-not $JarPath) {
    $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
    $candidate = Join-Path (Split-Path -Parent $scriptDir) 'dist\smartwirejdbc.jar'
    if (Test-Path $candidate) { $JarPath = $candidate }
    else {
        $candidate2 = Join-Path $scriptDir 'smartwirejdbc.jar'
        if (Test-Path $candidate2) { $JarPath = $candidate2 }
    }
}
if ($Action -eq 'install' -and (-not $JarPath -or -not (Test-Path $JarPath))) {
    Write-Error "could not find smartwirejdbc.jar near this script (checked ..\dist and this directory). Pass -JarPath explicitly."
    exit 1
}
if ($JarPath) { $JarPath = (Resolve-Path $JarPath).Path }

# ---- refuse if DBeaver is running -------------------------------------------
# Same rationale as Cli.java's DbeaverProcessCheck: DBeaver rewrites
# drivers.xml from its in-memory registry on exit, silently discarding an
# edit made while it was still open. We exclude our OWN process AND its
# ancestor chain from the match -- our own command line (e.g.
# "-InstallDbeaver", "-DbeaverConfig") contains the substring "dbeaver",
# which was caught as a genuine false-positive bug while building and
# testing the Java implementation of this same check.
function Get-AncestorProcessIds {
    $ids = New-Object System.Collections.Generic.HashSet[int]
    $pid_ = $PID
    while ($true) {
        [void]$ids.Add($pid_)
        try {
            $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$pid_" -ErrorAction Stop
        } catch {
            break
        }
        if (-not $proc -or -not $proc.ParentProcessId -or $ids.Contains([int]$proc.ParentProcessId)) { break }
        $pid_ = [int]$proc.ParentProcessId
    }
    return $ids
}

function Test-DbeaverRunning {
    $ancestors = Get-AncestorProcessIds
    try {
        $procs = Get-CimInstance Win32_Process -ErrorAction Stop |
            Where-Object { $_.Name -like '*dbeaver*' -or $_.CommandLine -like '*dbeaver*' }
    } catch {
        throw "could not enumerate running processes: $($_.Exception.Message)"
    }
    foreach ($p in $procs) {
        if (-not $ancestors.Contains([int]$p.ProcessId)) { return $true }
    }
    return $false
}

try {
    if (Test-DbeaverRunning) {
        Write-Error "DBeaver appears to be running.`nDBeaver rewrites drivers.xml from its in-memory registry on exit, which would silently discard this change. Close DBeaver completely, then retry."
        exit 1
    }
} catch {
    Write-Error "$($_.Exception.Message)`nRefusing to proceed: editing drivers.xml while DBeaver may be open silently discards the change when DBeaver next exits."
    exit 1
}

# ---- resolve the drivers.xml candidate (current user only) ----------------
# Order matches the field-verified layout: the Windows Store/MSIX build
# FIRST (its redirected path is the easy-to-miss one -- the package folder
# name embeds a per-install hash we glob for, but ONLY inside this user's
# OWN %LOCALAPPDATA%\Packages, never a machine-wide or other-user search),
# then the standalone/portable layout under %APPDATA%.
# $Home is a PowerShell AUTOMATIC variable (read-only/constant in some hosts)
# -- assigning to it, as an earlier version of this script did, fails with
# "Cannot overwrite variable HOME because it is read-only or constant" the
# instant PowerShell's own $Home is already bound in that scope. Found live
# on real Windows while verifying this script (it had NEVER been executed on
# Windows before). Use a script-specific name instead.
$dbeaverHome = $env:USERPROFILE
$candidates = @()

if ($env:LOCALAPPDATA) {
    $packagesDir = Join-Path $env:LOCALAPPDATA 'Packages'
    if (Test-Path $packagesDir) {
        Get-ChildItem -Path $packagesDir -Directory -Filter 'DBeaverCorp*' -ErrorAction SilentlyContinue | ForEach-Object {
            $candidates += Join-Path $_.FullName 'LocalCache\Roaming\DBeaverData\workspace6\.metadata\.config\drivers.xml'
        }
    }
}
if ($env:APPDATA) {
    $candidates += Join-Path $env:APPDATA 'DBeaverData\workspace6\.metadata\.config\drivers.xml'
}

if ($DbeaverConfig) {
    $checked = @($DbeaverConfig)
} else {
    $checked = $candidates
}

$existing = $checked | Where-Object { Test-Path $_ } | Select-Object -First 1
# A candidate whose WORKSPACE directory exists (workspace6\ present, four
# levels above drivers.xml) is a genuine DBeaver install even if it has
# never had a custom driver added -- .metadata\.config may not exist yet
# at all (verified live on a fresh macOS install; the same shape applies
# on Windows). Distinguish that from "no DBeaver here" instead of refusing
# in both cases.
function Get-WorkspaceRoot([string]$driversXmlPath) {
    $configDir = Split-Path -Parent $driversXmlPath
    if (-not $configDir) { return $null }
    $metadataDir = Split-Path -Parent $configDir
    if (-not $metadataDir) { return $null }
    return Split-Path -Parent $metadataDir
}
$workspacePresent = $checked | Where-Object {
    $root = Get-WorkspaceRoot $_
    $root -and (Test-Path $root -PathType Container)
} | Select-Object -First 1

$config = if ($existing) { $existing } else { $workspacePresent }

if (-not $config) {
    $checkedList = ($checked | ForEach-Object { "  - $_" }) -join "`n"
    Write-Error "no DBeaver workspace found. Checked:`n$checkedList`nStart DBeaver at least once (so it creates its workspace), or pass -DbeaverConfig <path> explicitly."
    exit 1
}

# Boundary enforcement: the resolved path must stay inside this user's own
# profile, even for an explicit -DbeaverConfig override -- the concrete
# "current user only" guarantee, matching Cli.java's isWithinHome check.
$fullConfig = [System.IO.Path]::GetFullPath($config)
$fullHome = [System.IO.Path]::GetFullPath($dbeaverHome)
if (-not $fullConfig.StartsWith($fullHome, [System.StringComparison]::OrdinalIgnoreCase)) {
    Write-Error "resolved config path is outside your home directory:`n  $fullConfig`nThis tool only configures DBeaver for the current user ($dbeaverHome) and refuses to write anywhere else."
    exit 1
}

$configExists = Test-Path $config

if ($Action -eq 'uninstall' -and -not $configExists) {
    Write-Host "No drivers.xml exists yet under this DBeaver workspace -- nothing to remove."
    exit 0
}

Write-Host "Using DBeaver config: $config$(if (-not $configExists) { ' (will be created)' })"

# ---- back up before writing -------------------------------------------------
if ($configExists) {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backup = "$config.$stamp.bak"
    Copy-Item -Path $config -Destination $backup -Force
    Write-Host "Backed up existing config to: $backup"
}

# ---- do the actual XML upsert/remove (System.Xml, no external deps) -------
[xml]$doc = New-Object System.Xml.XmlDocument
if ($configExists) {
    try {
        $doc.Load($config)
    } catch {
        Write-Error "$config is not well-formed XML: $($_.Exception.Message)"
        exit 1
    }
} else {
    New-Item -ItemType Directory -Path (Split-Path -Parent $config) -Force | Out-Null
    [void]$doc.AppendChild($doc.CreateXmlDeclaration('1.0', 'UTF-8', $null))
    $root = $doc.CreateElement('drivers')
    [void]$doc.AppendChild($root)
    $provider = $doc.CreateElement('provider')
    $provider.SetAttribute('id', 'generic')
    [void]$root.AppendChild($provider)
}

function Find-DriverElement([xml]$document, [string]$id) {
    return $document.SelectSingleNode("//driver[@id='$id']")
}
function Find-Container([xml]$document) {
    $bundled = Find-DriverElement $document 'netezza'
    if ($bundled) { return $bundled.ParentNode }
    $provider = $document.SelectSingleNode("//provider[@id='generic']")
    if ($provider) { return $provider }
    return $document.DocumentElement
}

if ($Action -eq 'install') {
    $existingEl = Find-DriverElement $doc $DriverId
    $created = -not $existingEl
    $driver = if ($existingEl) { $existingEl } else { $doc.CreateElement('driver') }

    $driver.SetAttribute('id', $DriverId)
    $driver.SetAttribute('name', $DriverName)
    $driver.SetAttribute('class', $DriverClass)
    $driver.SetAttribute('url', $DriverUrlTemplate)
    $driver.SetAttribute('port', $DriverPort)
    $driver.SetAttribute('categories', 'sql,analytic')
    $driver.SetAttribute('embedded', 'false')
    $driver.SetAttribute('custom', 'true')
    # Without this, DBeaver demands a non-empty password and Kerberos
    # (triggered by the SERVER offering AUTH_REQ_KRB5, never a client-side
    # authMethod property) can never even be attempted.
    $driver.SetAttribute('allowsEmptyPassword', 'true')
    $driver.SetAttribute('description', $DriverDescription)

    $existingLibs = @($driver.SelectNodes('library'))
    foreach ($lib in $existingLibs) { [void]$driver.RemoveChild($lib) }
    $library = $doc.CreateElement('library')
    $library.SetAttribute('type', 'jar')
    $library.SetAttribute('path', $JarPath)
    [void]$driver.AppendChild($library)

    if ($created) { [void](Find-Container $doc).AppendChild($driver) }
    Write-Host "$(if ($created) { 'Added' } else { 'Updated' }) the '$DriverId' driver entry in: $config"
} else {
    $existingEl = Find-DriverElement $doc $DriverId
    if (-not $existingEl) {
        Write-Host "No '$DriverId' driver entry was present -- nothing to remove."
        exit 0
    }
    [void]$existingEl.ParentNode.RemoveChild($existingEl)
    Write-Host "Removed the '$DriverId' driver entry from: $config"
}

$tmp = "$config.tmp"
$settings = New-Object System.Xml.XmlWriterSettings
$settings.Indent = $true
# UTF8Encoding($false) = NO byte-order mark. This is not cosmetic: DBeaver parses
# drivers.xml with SAX, and a BOM before the <?xml declaration makes it fail with
# "Content is not allowed in prolog". DBeaver then silently discards the ENTIRE
# file and falls back to its built-in drivers -- so a BOM does not just hide the
# driver we add, it also drops any override the user already had, which looks
# like an unrelated "Class not found" failure later. [System.Text.Encoding]::UTF8
# DOES emit a BOM; only the explicit constructor with $false does not.
$settings.Encoding = New-Object System.Text.UTF8Encoding($false)
$writer = [System.Xml.XmlWriter]::Create($tmp, $settings)
try {
    $doc.Save($writer)
} finally {
    $writer.Dispose()
}

# ---- verification gate: check the candidate the way DBeaver will read it --
# Three checks against the file we just wrote, BEFORE it ever replaces the
# live config -- a write call returning without error is not proof the
# result is usable. This mirrors the Java DriversXmlEditor and setup-dbeaver.sh
# implementations; keep all three in lock-step.

# (1) BOM check on the ACTUAL bytes on disk. This is the check that would
# have caught this script's own real bug: [System.Text.Encoding]::UTF8 emits
# a BOM, UTF8Encoding($false) (used above) does not -- but read the file
# back rather than trust the Encoding object, in case a future edit
# reintroduces the mistake. DBeaver's SAX parser discards the ENTIRE file on
# a BOM ahead of <?xml, silently falling back to built-in drivers and
# dropping any pre-existing override with it.
$stream = [System.IO.File]::OpenRead($tmp)
try {
    $head = New-Object byte[] 3
    [void]$stream.Read($head, 0, 3)
} finally {
    $stream.Dispose()
}
if ($head[0] -eq 0xEF -and $head[1] -eq 0xBB -and $head[2] -eq 0xBF) {
    Remove-Item $tmp -Force
    Write-Error "internal XML write produced a UTF-8 BOM -- DBeaver would discard the whole file"
    exit 1
}

# (2) Re-parse before replacing the real file -- a malformed drivers.xml can
# stop DBeaver from loading ANY driver, so never leave a broken file in
# place, even transiently.
try {
    $verify = New-Object System.Xml.XmlDocument
    $verify.Load($tmp)
} catch {
    Remove-Item $tmp -Force
    Write-Error "internal XML write produced malformed output: $($_.Exception.Message)"
    exit 1
}

# (3) Confirm OUR entry is actually present/absent as expected in the
# RE-PARSED document -- not $doc (the in-memory object we just serialized),
# which only proves the XmlWriter API worked, not that the bytes on disk are
# what DBeaver will actually load.
$expectPresent = ($Action -eq 'install')
$actuallyPresent = [bool](Find-DriverElement $verify $DriverId)
if ($actuallyPresent -ne $expectPresent) {
    Remove-Item $tmp -Force
    Write-Error "internal XML write did not produce the expected '$DriverId' entry state (expected present=$expectPresent, found present=$actuallyPresent) -- refusing to replace the live file"
    exit 1
}

Move-Item -Path $tmp -Destination $config -Force

if ($Action -eq 'install') {
    Write-Host "Library path: $JarPath"
    Write-Host ""
    Write-Host "Next steps:"
    Write-Host "  1. Start DBeaver and create a new connection using driver '$DriverName'."
    Write-Host "  2. Leave the password field EMPTY to authenticate with your Kerberos"
    Write-Host "     ticket; fill in a password for local-user auth instead."
}
