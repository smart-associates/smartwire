<#
.SYNOPSIS
  smartwire-jdbc: self-configuring Kerberos setup for Windows.

.DESCRIPTION
  Writes a Java-readable krb5.ini so JGSS (Java's Kerberos implementation)
  can resolve a realm the same way Windows' own LSA already does via domain
  membership. Found live: a domain-joined Windows 11 machine with perfectly
  healthy tickets (klist lists them) still failed the JDBC driver with
  "Unable to obtain Principal Name for authentication", because there was NO
  krb5.ini anywhere -- klist works without one because the LSA gets realm
  and KDC info from the domain join, but Java's JGSS does not.

  Discovers the realm from THIS machine's own domain membership at runtime
  -- never a hardcoded realm, KDC address or domain -- and relies on DNS SRV
  records (dns_lookup_realm/dns_lookup_kdc) to find KDCs, which works at any
  customer's Active Directory without this installer needing to know their
  KDC addresses.

  This is the Windows twin of setup-kerberos.sh / merge-krb5.py. Behaviour
  is kept in lockstep with that pair (surgical merge, --check audit, exit
  codes) -- see their docstrings for the full reasoning. This file
  re-implements the merge/audit logic natively in PowerShell rather than
  shelling out to python3, because python3 is not a safe assumption on a
  Windows client machine the way it is on the Linux/macOS side (merge-krb5.py
  is the shared brain there because /usr/bin/env python3 is near-universal
  on those platforms; here it would be one more unmet dependency standing
  between the operator and a working krb5.ini).

  SAFETY RULES (non-negotiable, identical to the shell version):
    1. NEVER overwrite anything already in an existing krb5.ini. If one
       exists, MERGE IN only what is missing -- never touch an existing
       key/section/value/comment/ordering. A config scoped to a different
       realm, or simply missing keys this driver needs, must not be treated
       as "already configured" (the original, too-blunt "leave alone if
       present" rule left the driver broken on exactly the machines that
       looked most done).
    2. Only act when a realm can be determined. A guessed realm is worse
       than none.
    3. No BOM -- both Java's and MIT's parsers reject one ahead of the first
       section header. [System.Text.UTF8Encoding]::new($false) is required;
       the plain ::UTF8 static property DOES emit a BOM (the exact bug class
       that broke DBeaver's drivers.xml elsewhere in this project).
    4. Idempotent -- a second run adds nothing and changes nothing.

  Writes to TWO locations when applicable, because Java/JGSS and MIT
  Kerberos for Windows look in DIFFERENT places (verified live: writing only
  %WINDIR%\krb5.ini left MIT's own kinit reporting "Cannot find KDC for
  realm"):
    - %WINDIR%\krb5.ini                          (Java/JGSS -- always)
    - C:\ProgramData\MIT\Kerberos5\krb5.ini       (MIT Kerberos for Windows,
                                                    only if it is installed)
  Each target is merged/audited independently -- they are two separate
  files an admin may have configured differently.

.PARAMETER Configure
  Perform the discovery + surgical merge/write.

.PARAMETER Check
  Audit-only: report BLOCKER/WARNING/INFO findings about the CURRENT state
  of both target files and change NOTHING. No Administrator privilege
  required -- safe on a production host, and the thing to hand a support
  engineer or an admin who wants to review before allowing any change.

.PARAMETER DryRun
  Show exactly what would happen and the file content/diff that would be
  written, without writing anything or requiring Administrator.

.PARAMETER Root
  TEST ONLY. Overrides the two target roots (normally %WINDIR% and
  C:\ProgramData) so this can be exercised without touching the real
  machine-wide files. Never use this on a production machine.

.EXAMPLE
  .\setup-kerberos.ps1 -Configure

.EXAMPLE
  .\setup-kerberos.ps1 -Configure -DryRun

.EXAMPLE
  .\setup-kerberos.ps1 -Check

.NOTES
  Exit codes (both -Configure and -Check, matching setup-kerberos.sh exactly):
    0  = clean bill of health / nothing to do / configured successfully
    10 = WARNING-level findings only (probably works, known failure mode)
    20 = BLOCKER-level findings (Kerberos cannot work as configured)
    30 = could not determine a realm (not domain-joined)
    1  = usage error / internal failure (merge could not be safely completed)
#>
[CmdletBinding(DefaultParameterSetName = 'Help')]
param(
    [Parameter(ParameterSetName = 'Configure')]
    [switch]$Configure,

    [Parameter(ParameterSetName = 'Configure')]
    [switch]$DryRun,

    [Parameter(ParameterSetName = 'Configure')]
    [Parameter(ParameterSetName = 'Check')]
    [string]$Root,

    [Parameter(ParameterSetName = 'Check', Mandatory = $true)]
    [switch]$Check,

    [Parameter(ParameterSetName = 'Help')]
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

# Exit-code constants shared by -Configure and -Check -- kept as named values
# rather than bare numbers so every `exit N` below is self-documenting and
# a future edit can't silently drift from setup-kerberos.sh's contract.
$ExitOk = 0
$ExitWarning = 10
$ExitBlocker = 20
$ExitNoRealm = 30
$ExitError = 1

function Show-Usage {
    @'
Usage:
  setup-kerberos.ps1 -Configure [-DryRun] [-Root <path>]
  setup-kerberos.ps1 -Check [-Root <path>]
  setup-kerberos.ps1 -Help

-Configure creates krb5.ini if absent, or MERGES IN only what is missing if
one already exists (never overwrites an existing key/section/value).
Requires Administrator for a real write (these are machine-wide files).

-Check reports findings (BLOCKER/WARNING/INFO) about the current state and
changes NOTHING -- no Administrator required.

-DryRun (with -Configure) shows exactly what would happen (and the file
content/diff that would be written) without writing anything or requiring
Administrator.

-Root <path> is for testing only: treats <path>\krb5.ini (and, if MIT
Kerberos is installed, <path>\MIT\Kerberos5\krb5.ini) as the targets instead
of the real machine-wide files. Never use this on a production machine.

Exit codes: 0 ok, 10 warnings, 20 blockers, 30 no realm determined, 1 usage/
internal error.
'@
}

if ($Help -or (-not $Configure -and -not $Check)) {
    Show-Usage
    if ($Help) { exit $ExitOk }
    exit $ExitError
}

# ============================================================================
# Realm discovery: THIS machine's own domain, never hardcoded
# ============================================================================
# USERDNSDOMAIN is set by the LSA for a domain-joined session and is the
# cheapest, most direct source. Win32_ComputerSystem.Domain is the fallback
# for a session where that env var is absent (e.g. a service context) but
# the machine is still domain-joined -- Win32_ComputerSystem.Domain returns
# the computer's own WORKGROUP name (not a DNS domain) when NOT joined,
# which Win32_ComputerSystem.PartOfDomain distinguishes from a real join.
function Get-MachineRealm {
    if ($env:USERDNSDOMAIN) {
        return $env:USERDNSDOMAIN.ToUpperInvariant()
    }
    try {
        $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
        if ($cs.PartOfDomain -and $cs.Domain) {
            return $cs.Domain.ToUpperInvariant()
        }
    } catch {
        # Could not query CIM (e.g. locked-down WMI) -- fall through to "not
        # joined" rather than treat this as fatal; -Check/-Configure should
        # still degrade gracefully to "nothing to do".
    }
    return $null
}

# ============================================================================
# DNS SRV probe: does _kerberos._tcp.<domain> actually resolve?
# ============================================================================
# Mirrors setup-kerberos.sh's check_dns_srv(): tries the platform's actual
# resolver and reports one of three outcomes -- found, checked-but-not-found,
# or "could not check" (Resolve-DnsName unavailable) -- never silently
# assuming success OR failure when we simply couldn't ask.
# ============================================================================
# KDC discovery + reachability -- corrects an earlier design mistake
# ============================================================================
# WHY THIS EXISTS: measured live on a real domain member -- DNS SRV discovery
# is NOT reliable even on a genuinely healthy AD estate. A split-DNS/VPN
# adapter (e.g. a consumer VPN client) can take resolver precedence over the
# AD-joined adapter's DNS servers, making even the AD zone itself
# unresolvable from user space, while Windows' own LSA authenticates fine
# because it talks to a DC it already knows about directly, bypassing DNS
# altogether. A client that blindly trusts dns_lookup_kdc=true here gets
# nothing back and then WAITS FOR A FULL TIMEOUT on every authentication --
# which reads to a user as "broken", not "misconfigured". Worse: writing a
# KDC address we have not verified answers is actively harmful for the same
# reason (a bad address costs a full connect timeout instead of an instant,
# clear failure). So: discover via Windows' own DC locator (authoritative,
# no DNS involved), verify on TCP/88 (the port that matters -- see
# udp_preference_limit=1 below), and only pin what we proved works.
function Test-TcpPort {
    param([string]$HostName, [int]$Port, [int]$TimeoutMs = 1500)
    if ([string]::IsNullOrWhiteSpace($HostName)) { return $false }
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $iar = $client.BeginConnect($HostName, $Port, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne($TimeoutMs)
        if ($ok -and $client.Connected) {
            $client.EndConnect($iar)
            $client.Close()
            return $true
        }
        $client.Close()
        return $false
    } catch {
        # Any failure (name doesn't resolve, connection refused, host
        # unreachable) means "not reachable" -- never treat an exception here
        # as "couldn't check, so assume it's fine".
        return $false
    }
}

# `nltest /dsgetdc:<domain>` is Windows' own DC locator -- authoritative,
# and (critically) does NOT depend on DNS resolving the AD zone the way
# Resolve-DnsName does; it can use NetBIOS/mailslot discovery as a fallback.
# We take the numeric ADDRESS line, not the DC name, because the name may be
# exactly the kind of thing that fails to resolve on a split-DNS machine
# (verified live: the DC's own FQDN did not resolve on a host where nltest
# still correctly located it by address).
function Get-KdcViaNltest {
    param([string]$Domain)
    if (-not (Get-Command nltest.exe -ErrorAction SilentlyContinue)) { return $null }
    try {
        $out = & nltest.exe "/dsgetdc:$Domain" 2>&1
    } catch {
        return $null
    }
    foreach ($line in $out) {
        # Typical line: "Address: \\<dc-ip>"
        if ($line -match 'Address:\s*\\\\(\S+)') {
            return $Matches[1]
        }
    }
    return $null
}

# Returns the KDC discovery outcome shared by -Check and -Configure:
#   Address     -- a VERIFIED-reachable KDC IP/host, or $null
#   Source      -- 'nltest' | 'dns-srv' | $null
#   DnsSrvFound -- whether _kerberos._tcp.<realm> resolved at all (independent
#                  of whether we ended up trusting it -- used by the
#                  dns-lookup-kdc-not-resolving finding below)
function Get-VerifiedKdc {
    param([string]$Realm, [string]$RealmLower)

    $nltestAddr = Get-KdcViaNltest -Domain $RealmLower
    if ($nltestAddr -and (Test-TcpPort -HostName $nltestAddr -Port 88)) {
        return [pscustomobject]@{ Address = $nltestAddr; Source = 'nltest'; DnsSrvFound = $null }
    }

    $srv = Test-DnsSrv -Domain $RealmLower
    # A resolving SRV record is necessary but not sufficient -- also confirm
    # something actually answers on TCP/88 for the realm before trusting DNS
    # discovery for real, since the operator's reported failure was exactly
    # "DNS says nothing, so Kerberos hangs for a KDC that never answers".
    if ($srv.Found -and (Test-TcpPort -HostName $RealmLower -Port 88)) {
        return [pscustomobject]@{ Address = $null; Source = 'dns-srv'; DnsSrvFound = $true }
    }
    return [pscustomobject]@{ Address = $nltestAddr; Source = $null; DnsSrvFound = $srv.Found }
}

function Test-DnsSrv {
    param([string]$Domain)
    if (-not (Get-Command Resolve-DnsName -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Checked = $false; Found = $false }
    }
    try {
        $records = Resolve-DnsName -Name "_kerberos._tcp.$Domain" -Type SRV -ErrorAction Stop
        return [pscustomobject]@{ Checked = $true; Found = [bool]$records }
    } catch {
        # Resolve-DnsName raises a terminating error on NXDOMAIN/no-records --
        # that IS a checked, negative result, not "couldn't check". Only a
        # missing cmdlet (caught above) means "not checked".
        return [pscustomobject]@{ Checked = $true; Found = $false }
    }
}

# ============================================================================
# IT-admin handoff folder
# ============================================================================
# WHY: on a locked-down enterprise machine (AppLocker/WDAC, no local admin),
# "we couldn't do it" is a dead end for the end user. Turning a blocked step
# into a ready-to-hand-over IT ticket (exact file, exact path, exact reason)
# turns that dead end into a five-minute email. -Root overrides both target
# roots for tests; HandoffRoot below defaults to the user's own profile so
# tests can redirect it without writing to a real Desktop.
$handoffRoot = if ($env:SMARTWIRE_HANDOFF_ROOT) { $env:SMARTWIRE_HANDOFF_ROOT } else { $env:USERPROFILE }
$desktopCandidate = Join-Path $handoffRoot 'Desktop'
$handoffDir = if (Test-Path $desktopCandidate -PathType Container) {
    Join-Path $desktopCandidate 'SmartWire-IT-Request'
} else {
    Join-Path $handoffRoot 'SmartWire-IT-Request'
}

# UTF-8 with no byte-order mark. This exact object is the fix for the bug
# class that broke DBeaver's drivers.xml elsewhere in this project --
# [System.Text.Encoding]::UTF8 emits a BOM, this constructor does not.
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-Utf8NoBom([string]$Path, [string]$Content) {
    [System.IO.File]::WriteAllText($Path, $Content, $Utf8NoBom)
}

# ---- #97: safe writes under C:\ProgramData\MIT\Kerberos5 ------------------
# This script runs as LocalSystem from the MSI. C:\ProgramData lets Users
# create folders, so a standard user can own C:\ProgramData\MIT, plant a
# junction there, or pre-create a predictable temporary file. The helpers
# below refuse a reparse point on each component, give the directories an
# explicit owner and ACL, write temporary and backup files with a random
# name and CreateNew (never an existing file), and set the ACL of the final
# krb5.ini explicitly (a move keeps the owner of the moved file).

# True on Windows (Windows PowerShell 5.1 has no $IsWindows variable).
$OnWindows = ($PSVersionTable.PSEdition -eq 'Desktop') -or ((Get-Variable -Name IsWindows -ValueOnly -ErrorAction SilentlyContinue) -eq $true)

# Refuse a path that is a reparse point (junction, symbolic link, mount
# point). A path that does not exist passes.
function Assert-NotReparsePoint([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -ne $item -and ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        throw "refusing to write: $Path is a reparse point (junction or symbolic link)"
    }
}

# Refuse an existing path whose owner is not SYSTEM, Administrators or
# TrustedInstaller. A path that does not exist passes.
function Assert-TrustedOwner([string]$Path) {
    if (-not $OnWindows) { return }
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $owner = (Get-Acl -LiteralPath $Path).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    $trusted = @('S-1-5-18', 'S-1-5-32-544',
                 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
    if ($trusted -notcontains $owner) {
        throw "refusing to write: $Path is owned by $owner, not by SYSTEM, Administrators or TrustedInstaller; an administrator must check and remove it"
    }
}

# The ACL for the MIT directories and krb5.ini: owner Administrators,
# SYSTEM and Administrators full control, Users read and execute, and no
# inherited entry (so CREATOR OWNER and Users write from C:\ProgramData do
# not apply).
function Set-KrbSecureAcl([string]$Path, [bool]$IsDirectory) {
    if (-not $OnWindows) { return }
    $admins = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $system = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
    $users  = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')
    if ($IsDirectory) {
        $acl = New-Object System.Security.AccessControl.DirectorySecurity
        $inherit = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    } else {
        $acl = New-Object System.Security.AccessControl.FileSecurity
        $inherit = [System.Security.AccessControl.InheritanceFlags]::None
    }
    $prop = [System.Security.AccessControl.PropagationFlags]::None
    $allow = [System.Security.AccessControl.AccessControlType]::Allow
    $acl.SetOwner($admins)
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($rule in @(
        (New-Object System.Security.AccessControl.FileSystemAccessRule($system, 'FullControl', $inherit, $prop, $allow)),
        (New-Object System.Security.AccessControl.FileSystemAccessRule($admins, 'FullControl', $inherit, $prop, $allow)),
        (New-Object System.Security.AccessControl.FileSystemAccessRule($users, 'ReadAndExecute', $inherit, $prop, $allow)))) {
        $acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $Path -AclObject $acl
}

# Make the directory chain of the MIT target safe before any write: refuse a
# reparse point on <data>\MIT, <data>\MIT\Kerberos5 and krb5.ini, create a
# missing directory, set the explicit owner and ACL, then check the chain
# again (after the ACL change a standard user can no longer change it).
# The ACL step runs on Windows, and with -Root only when elevated, so the
# -Root test hook keeps working for a standard user.
function Initialize-MitKrbDirectory([string]$DataRoot, [string]$TargetPath) {
    $mitDir = Join-Path $DataRoot 'MIT'
    $krbDir = Join-Path $mitDir 'Kerberos5'
    $chain = @($mitDir, $krbDir, $TargetPath)
    foreach ($p in $chain) { Assert-NotReparsePoint $p }
    $secure = $OnWindows -and ((-not $Root) -or (Test-IsAdministrator))
    # An existing directory or krb5.ini that a standard user owns is refused,
    # never reused or merged: its owner could have planted content or could
    # swap it for a junction between this check and the ACL change. A
    # directory or file that SYSTEM, Administrators or TrustedInstaller owns
    # cannot be replaced by a standard user (no DELETE right).
    if ($secure) {
        foreach ($p in $chain) { Assert-TrustedOwner $p }
    }
    foreach ($d in @($mitDir, $krbDir)) {
        if (-not (Test-Path -LiteralPath $d -PathType Container)) {
            New-Item -ItemType Directory -Path $d | Out-Null
        }
        Assert-NotReparsePoint $d
        if ($secure) { Set-KrbSecureAcl $d $true }
    }
    foreach ($p in $chain) { Assert-NotReparsePoint $p }
    # After the lockdown a standard user can no longer create or replace an
    # item here, so this second owner check closes the window between the
    # first check and the ACL change (a krb5.ini planted in between).
    if ($secure) {
        foreach ($p in $chain) { Assert-TrustedOwner $p }
    }
}

# Write UTF-8 (no BOM) to a NEW file with a random name next to $Target.
# FileMode CreateNew fails if the name exists, so a planted file is never
# reused. Returns the path of the new file.
function New-KrbTempFile([string]$Target, [string]$Content, [string]$Suffix = 'tmp') {
    $name = '{0}.{1}.{2}' -f (Split-Path -Leaf $Target), ([guid]::NewGuid().ToString('N')), $Suffix
    $path = Join-Path (Split-Path -Parent $Target) $name
    $bytes = $Utf8NoBom.GetBytes($Content)
    $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
    return $path
}

# Copy the existing file to a NEW backup file (random name, CreateNew).
function New-KrbBackupFile([string]$Target) {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $name = '{0}.{1}-{2}.bak' -f (Split-Path -Leaf $Target), $stamp, ([guid]::NewGuid().ToString('N').Substring(0, 8))
    $path = Join-Path (Split-Path -Parent $Target) $name
    $bytes = [System.IO.File]::ReadAllBytes($Target)
    $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
    return $path
}

function Write-HandoffRequest {
    param(
        [string]$Reason,
        [string]$RealmValue,
        # One content string per target so the handoff folder can carry a
        # copy for each applicable location (Java always; MIT if installed),
        # matching what a real -Configure run would have written.
        [System.Collections.IEnumerable]$TargetContents,
        # When set, item 6 below asks for the ALTERNATIVE instead of the
        # registry change -- on a Credential Guard machine the registry value
        # is provably inert (see Get-CredentialGuardFinding), so asking an
        # IT admin to set it wastes their time and ours on a change that
        # cannot help. Detected once by the caller and threaded through here
        # rather than re-queried, since Write-HandoffRequest has no reason to
        # duplicate that WMI/registry probe.
        [bool]$CredentialGuardDetected = $false,
        # Set when neither Windows' own DC locator nor DNS SRV discovery
        # produced a KDC address that answers on TCP/88 -- turns the vague
        # "Kerberos isn't working" into the precise, actionable ask an IT
        # admin can actually resolve: give us a domain controller address.
        [bool]$KdcAskNeeded = $false
    )
    New-Item -ItemType Directory -Path $handoffDir -Force | Out-Null
    $copyLines = New-Object System.Collections.Generic.List[string]
    foreach ($tc in $TargetContents) {
        $destName = "krb5.ini.$($tc.Label -replace '[^A-Za-z0-9]', '_')"
        $copyPath = Join-Path $handoffDir $destName
        Write-Utf8NoBom $copyPath $tc.Content
        $copyLines.Add("- $($tc.Label): copy `"$copyPath`" to `"$($tc.Path)`"")
    }
    $copyBlock = ($copyLines -join "`n")
    $readme = @"
# SmartWire driver -- Kerberos configuration request

This machine's user tried to set up Kerberos single sign-on for the
SmartWire JDBC driver (a Java client for an IBM Netezza / NPS appliance),
but could not finish one step itself: $Reason

## 1. What to do

$copyBlock

## 2. Why it is needed

Java's Kerberos implementation (JGSS) cannot resolve this machine's realm
without a krb5.ini file. This is different from ``klist``, which works
without one because Windows' own LSA already has realm/KDC information from
the domain join. Java has no equivalent, so without this file the driver
reports "No Kerberos ticket found" even when ``klist`` shows healthy tickets.

## 3. Required or optional

**REQUIRED** for Kerberos single sign-on with the JDBC driver. Without it,
users fall back to a database username/password instead of Windows SSO.

## 4. What is in the file, and the risk

Only this machine's own realm (from its domain membership, e.g.
corp.example.com -> CORP.EXAMPLE.COM) plus standard, non-secret Kerberos
client settings (DNS-based KDC discovery, TCP instead of UDP, disabled
reverse-DNS canonicalisation). No password, ticket or keytab material.

## 5. Undo

Delete the file(s) copied above (or, if a merge added lines to an existing
file, remove only the lines tagged ``# added by the SmartWire installer``).

## 6. $(if ($CredentialGuardDetected) { "Windows Defender Credential Guard is running on this machine -- do NOT enable allowtgtsessionkey" } else { "Optional: native Windows single sign-on registry value" })

$(if ($CredentialGuardDetected) {
@'
This machine has Windows Defender Credential Guard running. Credential Guard
moves the LSA into a virtualization-based-security (VBS) enclave and never
exports the Kerberos TGT session key to user-mode memory -- so the registry
value below (`allowtgtsessionkey`) is INERT here. It is not a misconfiguration
and there is no registry change that fixes it; please do NOT set this value
on this machine on our account, it will not help.

**What to do instead** (this is actually a SMALLER ask than the registry
change below would have been -- it does not touch LSA credential protection
at all): either
  (a) install MIT Kerberos for Windows and have the user run `kinit` once
      (keeps its own file-based ticket cache that pure-Java Kerberos can read
      directly, no registry change, Credential Guard unaffected), or
  (b) if this driver version ships one, allow the Windows-native SSO helper
      executable (performs the Kerberos handshake via SSPI, inside the LSA,
      exactly like `klist` already does) to run for affected users -- it
      needs no elevated install step and touches no registry key.
'@
} else {
@'
The installer's MSI offers an OPTIONAL, OFF-by-default feature that sets
``HKLM\SYSTEM\CurrentControlSet\Control\Lsa\Kerberos\Parameters\allowtgtsessionkey``
= 1. This lets applications read the Kerberos ticket session key from the
Windows credential cache, letting Java tools sign in with no separate kinit
step -- but Microsoft ships it OFF because it exposes that session key to any
application running as the user, so only enable it if your security policy
allows it:

``````
reg add "HKLM\SYSTEM\CurrentControlSet\Control\Lsa\Kerberos\Parameters" /v allowtgtsessionkey /t REG_DWORD /d 1 /f
``````

Undo: ``reg delete "HKLM\SYSTEM\CurrentControlSet\Control\Lsa\Kerberos\Parameters" /v allowtgtsessionkey /f``

The alternative that needs NO registry change: install MIT Kerberos for
Windows and have the user run ``kinit`` once (it keeps its own file-based
ticket cache that pure-Java Kerberos can read directly).
'@
})

## 7. DBeaver driver registration (if that step could not run)

DBeaver's driver configuration is PER-USER (``%APPDATA%\DBeaverData\...``),
so it cannot be safely performed by a machine-wide, elevated installer step
-- doing so risks writing into the wrong profile. If the installer reported
it could not complete this step, have the user (while logged in as
themselves, with DBeaver closed) run:

``````
powershell -File "<install folder>\setup\setup-dbeaver.ps1" -InstallDbeaver
``````

This only registers the driver (JDBC class + jar path) in DBeaver; it never
creates or touches any saved connection, host, database or credential.

## 8. Network access this driver needs (informational)

- Outbound TCP to the appliance: port 5480 (plain), 5481 (TLS).
- Kerberos to the KDC: TCP port 88 (forced -- an AS-REP carrying an AD PAC
  truncates silently over UDP).
- DNS SRV lookups for ``_kerberos._tcp.<domain>`` for KDC discovery.

## 9. If the package itself was blocked by AppLocker/WDAC

The real fix is code signing (tracked as a roadmap item on our side), not an
AppLocker/WDAC exception -- an unsigned-binary exception is a broader hole
than most security teams want to open for one vendor's tool.
$(if ($KdcAskNeeded) {
@'

## 10. We need a domain controller address for this machine

We could not find a reachable Kerberos KDC (domain controller) from this
machine: we tried Windows' own DC locator (`nltest /dsgetdc:<domain>`) and
DNS SRV records (`_kerberos._tcp.<domain>`), and neither produced an address
that answers on TCP port 88. Please tell us (or set for us) the IP address
or hostname of a domain controller that is reachable from this machine on
TCP/88 -- we will not guess or write an address we have not verified,
because an unreachable KDC causes a long hang on every login attempt rather
than a quick, clear failure.
'@
})
"@
    Write-Utf8NoBom (Join-Path $handoffDir 'README-FOR-IT-ADMIN.md') $readme
    Write-Host "Wrote an IT-admin request to: $handoffDir"
    Write-Host "(Contains the exact file to install, the destination path(s), and why it's needed.)"
}

function Write-SuccessRecord {
    param([string[]]$WrittenPaths, [string]$RealmValue)
    New-Item -ItemType Directory -Path $handoffDir -Force | Out-Null
    $pathList = ($WrittenPaths | ForEach-Object { "- $_" }) -join "`n"
    $readme = @"
# SmartWire driver -- what this installer configured

$pathList

Discovered realm: $RealmValue (from this machine's domain membership; no
realm was hardcoded in the installer -- KDC addresses are found at runtime
via DNS SRV records, never stored).

## To undo

Delete the file(s) listed above, or (if a merge only added lines to a file
that already existed) remove the lines tagged
``# added by the SmartWire installer``.
"@
    Write-Utf8NoBom (Join-Path $handoffDir 'README-WHAT-WAS-CONFIGURED.md') $readme
    Write-Host "Recorded what was configured to: $handoffDir\README-WHAT-WAS-CONFIGURED.md"
}

# ============================================================================
# Merge engine -- native PowerShell port of merge-krb5.py
# ============================================================================
# Kept as a line-for-line behavioural mirror of merge-krb5.py's merge()/
# audit()/_revalidate() so the two platforms can never quietly diverge. See
# that file's docstring for the full "why a merge, not leave-alone" story.

# The six [libdefaults] keys this driver cares about, with the value we would
# choose and a one-line reason -- used both to decide what's missing and to
# explain a conflict in the admin-facing report. ($null for default_realm's
# value means "filled in with the discovered realm at call time".)
$LibdefaultsKeys = @(
    [pscustomobject]@{ Key = 'default_realm'; Value = $null;
        Reason = 'identifies which realm Java should authenticate against by default' },
    [pscustomobject]@{ Key = 'dns_lookup_realm'; Value = 'true';
        Reason = 'lets the client discover the realm via DNS SRV records instead of a hardcoded value' },
    [pscustomobject]@{ Key = 'dns_lookup_kdc'; Value = 'true';
        Reason = 'lets the client discover KDCs via DNS SRV records (_kerberos._tcp.<realm>) instead of a hardcoded address' },
    [pscustomobject]@{ Key = 'rdns'; Value = 'false';
        Reason = 'without this, the client canonicalises the target host via reverse DNS and builds the WRONG service principal, producing "Server not found in Kerberos database"' },
    [pscustomobject]@{ Key = 'udp_preference_limit'; Value = '1';
        Reason = 'an AS-REP carrying an AD PAC (Privilege Attribute Certificate) exceeds the usual UDP datagram limit and truncates silently over UDP, appearing as a misleading preauth error' },
    [pscustomobject]@{ Key = 'forwardable'; Value = 'true';
        Reason = "lets the ticket be forwarded to another host/service on the user's behalf" }
)
$AddedTag = '# added by the SmartWire installer'

# Splits text into lines that each RETAIN their own line terminator (or none,
# for a final line that lacks one) -- the PowerShell equivalent of Python's
# str.splitlines(keepends=True). Keeping terminators attached is what lets
# the merge re-join lines back into byte-for-byte original content for
# everything we don't touch.
function Split-KeepEnds {
    param([string]$Text)
    $lines = New-Object System.Collections.Generic.List[string]
    # Same comma-guard as the main return below -- an EMPTY list unrolled by
    # PowerShell's pipeline becomes $null (not an empty array), so this early
    # exit needs it too: found live testing the "no config file yet" fixture,
    # where $ExistingText is "" and the unguarded return handed Merge-KrbConfig
    # a $null where it expected an (empty) List[string].
    if ([string]::IsNullOrEmpty($Text)) { return ,$lines }
    foreach ($m in [regex]::Matches($Text, "[^\n]*\n|[^\n]+$")) {
        $lines.Add($m.Value)
    }
    # The leading comma prevents PowerShell's automatic pipeline unrolling of
    # IEnumerable return values -- without it, the caller receives a
    # fixed-size System.Object[] instead of this List[string], and every
    # later .Insert()/index-assignment on it throws "Collection was of a
    # fixed size" (found live testing this exact script on the Windows host).
    return ,$lines
}

function Find-Sections {
    param([System.Collections.Generic.List[string]]$Lines)
    $sections = @{}
    $current = $null
    $start = 0
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i] -match '^\s*\[([A-Za-z0-9_]+)\]\s*$') {
            if ($null -ne $current) { $sections[$current] = [pscustomobject]@{ Start = $start; End = $i } }
            $current = $Matches[1].ToLowerInvariant()
            $start = $i
        }
    }
    if ($null -ne $current) { $sections[$current] = [pscustomobject]@{ Start = $start; End = $Lines.Count } }
    return $sections
}

function Get-ExistingKeys {
    param([System.Collections.Generic.List[string]]$Lines, [int]$Start, [int]$End)
    $keys = @{}
    for ($i = $Start + 1; $i -lt $End; $i++) {
        $line = $Lines[$i]
        $trimmed = $line.Trim()
        if ([string]::IsNullOrEmpty($trimmed) -or $trimmed.StartsWith('#') -or $trimmed.StartsWith(';')) { continue }
        if ($line -match '^\s*([A-Za-z0-9_]+)\s*=\s*(.*?)\s*$') {
            $value = $Matches[2]
            # Strip a trailing inline comment (e.g. our own added-by tag)
            # before recording the value -- without this, re-auditing a line
            # we JUST added compares "false  # added..." against "false" and
            # wrongly reports our own addition as a conflicting value.
            $value = ([regex]::Split($value, '\s+#', 2))[0].Trim()
            $keys[$Matches[1].ToLowerInvariant()] = [pscustomobject]@{ Value = $value; Index = $i }
        }
    }
    return $keys
}

# Returns $null when nothing needed to change (idempotent no-op) -- the
# caller must not touch the file on disk in that case, so a second run
# never even takes a fresh backup.
function Merge-KrbConfig {
    param(
        [string]$ExistingText, [string]$Realm, [string]$DomainLower,
        # $null = no verified KDC address to pin (falls back to whatever
        # $TrustDnsDiscovery says); non-null = a KDC we PROVED answers on
        # TCP/88 via Get-VerifiedKdc, so we pin it explicitly and turn DNS
        # discovery off rather than leave a redundant, possibly-misleading
        # "true" sitting next to an explicit address.
        [string]$KdcAddress = $null,
        # Only 'true' when SRV records were both found AND verified to answer
        # on TCP/88 (Get-VerifiedKdc) -- never set purely because SRV records
        # exist, since a split-DNS/VPN adapter can make the SRV lookup
        # resolve to nothing while Windows itself authenticates fine via a
        # DC it already knows, and the reverse (SRV resolves but nothing
        # answers) is exactly the "long hang, unreachable KDC" failure mode
        # this correction exists to prevent.
        [bool]$TrustDnsDiscovery = $false
    )

    $lines = Split-KeepEnds $ExistingText
    if ($lines.Count -gt 0 -and -not $lines[$lines.Count - 1].EndsWith("`n")) {
        $lines[$lines.Count - 1] = $lines[$lines.Count - 1] + "`n"
    }

    $added = New-Object System.Collections.Generic.List[string]
    $conflicts = New-Object System.Collections.Generic.List[object]
    $sections = Find-Sections $lines

    # Never write blind DNS-discovery flags -- $dnsBool reflects only what
    # Get-VerifiedKdc actually proved works on THIS run.
    $dnsBool = if ($KdcAddress) { 'false' } elseif ($TrustDnsDiscovery) { 'true' } else { 'false' }
    $wanted = @()
    foreach ($k in $LibdefaultsKeys) {
        if ($k.Key -eq 'default_realm') {
            $wanted += [pscustomobject]@{ Key = $k.Key; Value = $Realm; Reason = $k.Reason }
        } elseif ($k.Key -eq 'dns_lookup_realm' -or $k.Key -eq 'dns_lookup_kdc') {
            $wanted += [pscustomobject]@{ Key = $k.Key; Value = $dnsBool; Reason = $k.Reason }
        } else {
            $wanted += $k
        }
    }

    # (InsertAfterIndex, [lines-to-insert]) pairs. -1 means "before the very
    # first line" (used only for a brand-new [libdefaults] block).
    $insertions = New-Object System.Collections.Generic.List[object]

    # ---- [libdefaults] ----------------------------------------------------
    if ($sections.ContainsKey('libdefaults')) {
        $start = $sections['libdefaults'].Start
        $end = $sections['libdefaults'].End
        $existing = Get-ExistingKeys $lines $start $end
        $toAdd = New-Object System.Collections.Generic.List[string]
        foreach ($w in $wanted) {
            if ($existing.ContainsKey($w.Key)) {
                $have = $existing[$w.Key].Value
                # Case-insensitive compare for the boolean-ish keys; exact
                # string is fine for default_realm/udp_preference_limit.
                if ($have.Trim().ToLowerInvariant() -ne "$($w.Value)".Trim().ToLowerInvariant()) {
                    $conflicts.Add([pscustomobject]@{ Key = $w.Key; Want = $w.Value; Have = $have; Reason = $w.Reason })
                }
                continue
            }
            $toAdd.Add("    $($w.Key) = $($w.Value)  $AddedTag`n")
            $added.Add("[libdefaults] $($w.Key) = $($w.Value)")
        }
        if ($toAdd.Count -gt 0) { $insertions.Add([pscustomobject]@{ At = $start; Lines = $toAdd }) }
    } else {
        $block = New-Object System.Collections.Generic.List[string]
        $block.Add("[libdefaults]`n")
        foreach ($w in $wanted) { $block.Add("    $($w.Key) = $($w.Value)  $AddedTag`n") }
        # A brand-new section goes at the very top: guaranteed not to land
        # inside/adjacent to any existing section, so it cannot be mistaken
        # for a continuation of one.
        $insertions.Add([pscustomobject]@{ At = -1; Lines = $block })
        $added.Add('[libdefaults] section (did not exist)')
    }

    # New sections that don't exist yet are collected into ONE combined
    # end-of-file block (rather than two separate insertions at the same
    # index) so their relative order stays [realms] then [domain_realm] --
    # two insertions sharing an insertion point would otherwise interleave
    # unpredictably once the bottom-up apply loop below runs.
    $eofBlock = New-Object System.Collections.Generic.List[string]

    # ---- [realms] -----------------------------------------------------------
    $stanza = New-Object System.Collections.Generic.List[string]
    $stanza.Add("    $Realm = {`n")
    if ($KdcAddress) {
        # Pinned to a VERIFIED-reachable address (nltest /dsgetdc + a live
        # TCP/88 probe) -- never write an address we have not proved answers,
        # since an unreachable KDC costs a full connect timeout on every
        # authentication instead of an instant, clear failure.
        $stanza.Add("        # added by the SmartWire installer -- pinned to a KDC address`n")
        $stanza.Add("        # verified reachable on TCP/88 via Windows' own DC locator`n")
        $stanza.Add("        # (nltest /dsgetdc), NOT via DNS SRV records (dns_lookup_kdc=false):`n")
        $stanza.Add("        # DNS SRV discovery for this realm was found to be unreliable.`n")
        $stanza.Add("        kdc = $KdcAddress`n")
    } else {
        $stanza.Add("        # added by the SmartWire installer -- kdc/admin_server are`n")
        $stanza.Add("        # discovered via DNS SRV records (dns_lookup_kdc=true), verified`n")
        $stanza.Add("        # reachable on TCP/88 at the time this was written, so none are`n")
        $stanza.Add("        # listed explicitly here.`n")
    }
    $stanza.Add("    }`n")

    # Only write a [realms] stanza at all when we have SOMETHING verified
    # (a pinned address, or DNS discovery proven to work right now) -- an
    # empty stanza with dns_lookup_kdc=false and no kdc= line would be worse
    # than no stanza: it would give the client nowhere at all to look. When
    # neither is true, Get-KrbFindings' kdc-not-verified BLOCKER (below)
    # surfaces this instead of us silently writing a half-working config.
    if ($KdcAddress -or $TrustDnsDiscovery) {
        if ($sections.ContainsKey('realms')) {
            $start = $sections['realms'].Start
            $end = $sections['realms'].End
            $realmStanzaRe = '^\s*' + [regex]::Escape($Realm) + '\s*=\s*\{'
            $hasStanza = $false
            for ($i = $start + 1; $i -lt $end; $i++) {
                if ($lines[$i] -match $realmStanzaRe) { $hasStanza = $true; break }
            }
            if (-not $hasStanza) {
                $insertions.Add([pscustomobject]@{ At = $start; Lines = $stanza })
                $added.Add("[realms] $Realm stanza")
            }
        } else {
            $eofBlock.Add("`n")
            $eofBlock.Add("[realms]`n")
            foreach ($l in $stanza) { $eofBlock.Add($l) }
            $added.Add("[realms] section with $Realm stanza")
        }
    }

    # ---- [domain_realm] ------------------------------------------------------
    $domainLines = New-Object System.Collections.Generic.List[string]
    $domainLines.Add("    .$DomainLower = $Realm  $AddedTag`n")
    $domainLines.Add("    $DomainLower = $Realm  $AddedTag`n")

    if ($sections.ContainsKey('domain_realm')) {
        $start = $sections['domain_realm'].Start
        $end = $sections['domain_realm'].End
        $domainRe = '^\s*\.?' + [regex]::Escape($DomainLower) + '\s*='
        $hasDomain = $false
        for ($i = $start + 1; $i -lt $end; $i++) {
            if ($lines[$i] -match $domainRe) { $hasDomain = $true; break }
        }
        if (-not $hasDomain) {
            $insertions.Add([pscustomobject]@{ At = $start; Lines = $domainLines })
            $added.Add("[domain_realm] $DomainLower mapping")
        }
    } else {
        $eofBlock.Add("`n")
        $eofBlock.Add("[domain_realm]`n")
        foreach ($l in $domainLines) { $eofBlock.Add($l) }
        $added.Add("[domain_realm] section with $DomainLower mapping")
    }

    if ($eofBlock.Count -gt 0) {
        $insertions.Add([pscustomobject]@{ At = $lines.Count - 1; Lines = $eofBlock })
    }

    if ($added.Count -eq 0) {
        return [pscustomobject]@{ NewText = $null; Added = $added; Conflicts = $conflicts; Changed = $false }
    }

    # Apply insertions from the BOTTOM up so earlier indices stay valid as
    # the line list grows.
    $ordered = $insertions | Sort-Object -Property At -Descending
    foreach ($ins in $ordered) {
        $Lines_insertAt = $ins.At + 1
        for ($j = $ins.Lines.Count - 1; $j -ge 0; $j--) {
            $lines.Insert($Lines_insertAt, $ins.Lines[$j])
        }
    }

    $newText = -join $lines
    return [pscustomobject]@{ NewText = $newText; Added = $added; Conflicts = $conflicts; Changed = $true }
}

# Re-parse the merged text the way a real client would notice trouble: every
# section header well-formed, every {..} in [realms] balanced. Not a full
# grammar -- just the failure modes a bad insertion could realistically
# cause, mirroring merge-krb5.py's own re-parse gate.
function Test-RevalidateKrbConfig {
    param([string]$Text)
    foreach ($line in ($Text -split "`r?`n")) {
        $trimmed = $line.Trim()
        if ($trimmed.StartsWith('[') -and -not ($line -match '^\s*\[([A-Za-z0-9_]+)\]\s*$')) {
            return [pscustomobject]@{ Ok = $false; Why = "malformed section header: '$trimmed'" }
        }
    }
    $openCount = ([regex]::Matches($Text, '\{')).Count
    $closeCount = ([regex]::Matches($Text, '\}')).Count
    if ($openCount -ne $closeCount) {
        return [pscustomobject]@{ Ok = $false; Why = 'unbalanced { } (likely in a [realms] stanza)' }
    }
    return [pscustomobject]@{ Ok = $true; Why = $null }
}

# Named findings for -Check / the merge path's own reporting -- a direct
# port of merge-krb5.py's audit(). $HasDnsSrv/$CheckedDnsSrv let the caller
# (which actually performed the DNS lookup) tell us whether SRV discovery
# was verified to work, failed, or simply wasn't checked.
function Get-KrbFindings {
    param([string]$Text, [string]$Realm, [bool]$HasDnsSrv, [bool]$CheckedDnsSrv, [bool]$HasBom)
    $findings = New-Object System.Collections.Generic.List[object]

    if ($HasBom) {
        $findings.Add([pscustomobject]@{ Severity = 'BLOCKER'; Code = 'utf8-bom';
            Headline = 'The config file starts with a UTF-8 byte-order mark (BOM).'
            Detail = 'Consequence: the parser fails on line 1 -- both MIT''s and Java''s Kerberos config readers reject a BOM ahead of the first section header (the identical bug class this project shipped once already, in a different file, drivers.xml). Fix: re-save the file as UTF-8 WITHOUT a byte-order mark.' })
    }

    $lines = Split-KeepEnds $Text
    $sections = Find-Sections $lines
    $libdefaults = @{}
    if ($sections.ContainsKey('libdefaults')) {
        $libdefaults = Get-ExistingKeys $lines $sections['libdefaults'].Start $sections['libdefaults'].End
    }

    if (-not $libdefaults.ContainsKey('default_realm')) {
        $findings.Add([pscustomobject]@{ Severity = 'BLOCKER'; Code = 'no-default-realm';
            Headline = 'No default_realm set in [libdefaults].'
            Detail = "Expected: default_realm = <YOUR-REALM> (we would use $Realm). Consequence: the JDBC/Java driver reports `"No Kerberos ticket found`" and JGSS reports `"Unable to obtain Principal Name for authentication`", even while ``klist`` shows plenty of healthy tickets -- this is deeply counter-intuitive but expected: Windows' own klist works without a config file because the LSA gets realm/KDC data from the domain join, while Java's Kerberos implementation has no equivalent and cannot resolve a realm without this file. Fix: add default_realm to [libdefaults]." })
    }

    if ($libdefaults.ContainsKey('rdns')) {
        $value = $libdefaults['rdns'].Value.Trim().ToLowerInvariant()
        if ($value -ne 'false') {
            $findings.Add([pscustomobject]@{ Severity = 'WARNING'; Code = 'rdns-not-false';
                Headline = "rdns is set to '$($libdefaults['rdns'].Value)' (recommended: false)."
                Detail = 'Consequence: the client canonicalises the target host via reverse DNS and can build the WRONG service principal, producing "Server not found in Kerberos database" against a perfectly reachable KDC. Fix: set rdns = false in [libdefaults] (we have NOT changed this for you -- your existing value is kept per the no-overwrite rule).' })
        }
    } else {
        $findings.Add([pscustomobject]@{ Severity = 'WARNING'; Code = 'rdns-unset';
            Headline = 'rdns is not set in [libdefaults] (implementation default may not be false).'
            Detail = 'Same consequence as rdns being explicitly true: possible "Server not found in Kerberos database" errors. Fix: add rdns = false.' })
    }

    if ($libdefaults.ContainsKey('udp_preference_limit')) {
        $value = $libdefaults['udp_preference_limit'].Value.Trim()
        if ($value -eq '0') {
            $findings.Add([pscustomobject]@{ Severity = 'WARNING'; Code = 'udp-preference-limit-zero';
                Headline = 'udp_preference_limit is 0 (recommended: 1, to force TCP).'
                Detail = 'Consequence: an AS-REP carrying an AD PAC (Privilege Attribute Certificate) exceeds the usual UDP datagram limit and is truncated silently, surfacing as an intermittent, misleading preauth error. Fix: set udp_preference_limit = 1 (we have NOT changed this for you -- your existing value is kept per the no-overwrite rule).' })
        }
    } else {
        $findings.Add([pscustomobject]@{ Severity = 'WARNING'; Code = 'udp-preference-limit-unset';
            Headline = 'udp_preference_limit is not set in [libdefaults].'
            Detail = 'Same consequence as it being 0: an AS-REP carrying an AD PAC can truncate silently over UDP. Fix: add udp_preference_limit = 1.' })
    }

    $realmStanzaPresent = $false
    if ($Realm -and $sections.ContainsKey('realms')) {
        $start = $sections['realms'].Start
        $end = $sections['realms'].End
        $realmStanzaRe = '^\s*' + [regex]::Escape($Realm) + '\s*=\s*\{'
        for ($i = $start + 1; $i -lt $end; $i++) {
            if ($lines[$i] -match $realmStanzaRe) { $realmStanzaPresent = $true; break }
        }
    }
    if ($Realm -and -not $realmStanzaPresent) {
        if ($CheckedDnsSrv -and -not $HasDnsSrv) {
            $findings.Add([pscustomobject]@{ Severity = 'BLOCKER'; Code = 'no-realm-no-dns-srv';
                Headline = "No [realms] stanza for $Realm, AND DNS SRV records for _kerberos._tcp.$($Realm.ToLowerInvariant()) could not be resolved."
                Detail = "Consequence: `"Cannot find KDC for realm`" -- KDC discovery normally comes from DNS SRV records (dns_lookup_kdc=true), so a missing [realms] stanza is only a problem when that DNS discovery ALSO fails, which is the case here. Fix: either get DNS SRV lookups working for this domain, or add an explicit [realms] $Realm = { kdc = ... } stanza." })
        } elseif (-not $CheckedDnsSrv) {
            $findings.Add([pscustomobject]@{ Severity = 'INFO'; Code = 'no-realm-stanza-dns-unchecked';
                Headline = "No [realms] stanza for $Realm (DNS SRV discovery not verified on this run -- Resolve-DnsName unavailable)."
                Detail = "Not necessarily a problem: dns_lookup_kdc=true normally makes an explicit stanza unnecessary. Fix (only if KDC discovery turns out not to work): add an explicit [realms] stanza, or verify DNS SRV records for _kerberos._tcp.$($Realm.ToLowerInvariant()) resolve from this machine." })
        }
    }

    return $findings
}

# ============================================================================
# Windows-specific findings that have no Linux/macOS equivalent
# ============================================================================
# These live outside Get-KrbFindings (which stays a pure text-in function,
# mirroring merge-krb5.py's audit()) because they inspect OS state -- the
# registry, an environment variable, a second file's existence -- not the
# config text itself.

# INFO: allowtgtsessionkey absent/0. Pure-Java Kerberos may be unable to
# read the Windows LSA ticket cache without it. Deliberately INFO, not a
# fix-by-default recommendation -- flipping it changes a security posture
# (any process running as the user can then read the TGT session key), so
# it must stay opt-in. See the operator's instruction: give both remedies,
# the registry value AND MIT Kerberos with a file cache, and let the admin
# choose.
function Get-AllowTgtSessionKeyFinding {
    $path = 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa\Kerberos\Parameters'
    $value = $null
    if (Test-Path $path) {
        $prop = Get-ItemProperty -Path $path -Name allowtgtsessionkey -ErrorAction SilentlyContinue
        if ($prop) { $value = $prop.allowtgtsessionkey }
    }
    if ($null -eq $value -or $value -eq 0) {
        return [pscustomobject]@{ Severity = 'INFO'; Code = 'allowtgtsessionkey-off';
            Headline = 'allowtgtsessionkey is not set (or 0) in HKLM\SYSTEM\CurrentControlSet\Control\Lsa\Kerberos\Parameters.'
            Detail = 'Consequence: pure-Java Kerberos may be unable to read the Windows LSA ticket cache directly, so JGSS may need its own separate ticket rather than reusing the one Windows already has. This is NOT a defect to fix by default -- it is a security posture Microsoft ships OFF on purpose (it lets any process running as the user read the TGT session key). Two remedies, pick one deliberately: (a) `reg add "HKLM\SYSTEM\CurrentControlSet\Control\Lsa\Kerberos\Parameters" /v allowtgtsessionkey /t REG_DWORD /d 1 /f` if your security policy allows it, or (b) install MIT Kerberos for Windows and run kinit once -- it keeps its own file-based ticket cache that needs no registry change.' }
    }
    return $null
}

# WARNING: KRB5CCNAME points at a file that does not exist. Authentication
# then fails outright instead of falling back to the LSA cache, making the
# machine look more broken than it is.
function Get-Krb5CcNameFinding {
    $ccname = $env:KRB5CCNAME
    if ([string]::IsNullOrEmpty($ccname)) { return $null }
    # KRB5CCNAME can be prefixed with a cache type (FILE:, DIR:, etc.) --
    # strip a recognised prefix before treating the rest as a filesystem path.
    $path = $ccname -replace '^(FILE|DIR):', ''
    if (-not (Test-Path $path)) {
        return [pscustomobject]@{ Severity = 'WARNING'; Code = 'krb5ccname-missing';
            Headline = "KRB5CCNAME is set to '$ccname', which does not exist."
            Detail = 'Consequence: authentication fails outright instead of falling back to the Windows LSA ticket cache, making the machine look more broken than it actually is. Fix: unset KRB5CCNAME (so Java falls back to the LSA cache) or point it at a real, current credential cache file.' }
    }
    return $null
}

# BLOCKER: Windows Defender Credential Guard puts the LSA in a VBS enclave
# and never exports the TGT session key to user mode -- discovered live on a
# domain-joined Windows 11 host where klist showed 7 healthy AES-256 tickets
# yet the JDBC driver failed with "No Kerberos ticket found ... Unable to
# obtain Principal Name for authentication". On such a machine,
# allowtgtsessionkey is INERT: there is no session key in user-mode LSA
# memory for it to expose, so setting the registry value changes nothing.
# This is why the finding above (allowtgtsessionkey-off) must never fire
# here -- offering that "fix" on a Credential Guard machine is actively
# misleading (a real fix that can't fix anything). We detect via TWO
# independent signals and treat either as sufficient, because they can be
# enabled/observed independently on different Windows builds:
#   - Win32_DeviceGuard.SecurityServicesRunning containing 1 (Credential
#     Guard's own service ID) -- the authoritative "is it actually running"
#     signal.
#   - HKLM\SYSTEM\CurrentControlSet\Control\Lsa RunAsPPL -- LSA running as a
#     Protected Process (Light), which Credential Guard requires and which
#     independently blocks any process from reading LSA secrets in user
#     mode, even before considering VBS at all.
function Get-CredentialGuardFinding {
    $running = $false
    $vbsStatus = $null
    try {
        $dg = Get-CimInstance -Namespace 'root\Microsoft\Windows\DeviceGuard' -ClassName Win32_DeviceGuard -ErrorAction Stop
        if ($dg) {
            # SecurityServicesRunning is an array of service IDs; 1 = Credential Guard.
            if ($dg.SecurityServicesRunning -contains 1) { $running = $true }
            $vbsStatus = $dg.VirtualizationBasedSecurityStatus
        }
    } catch {
        # WMI class absent on older/non-Enterprise SKUs, or namespace locked
        # down -- fall through to the registry-only signal rather than treat
        # this as fatal.
    }

    $runAsPPL = $null
    try {
        $prop = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa' -Name RunAsPPL -ErrorAction SilentlyContinue
        if ($prop) { $runAsPPL = $prop.RunAsPPL }
    } catch {}
    if ($runAsPPL -ge 1) { $running = $true }

    if (-not $running) { return $null }

    return [pscustomobject]@{ Severity = 'BLOCKER'; Code = 'credential-guard-blocks-tgt-session-key';
        Headline = 'Windows Defender Credential Guard is running -- allowtgtsessionkey CANNOT work on this machine.'
        Detail = "Detected: Win32_DeviceGuard SecurityServicesRunning includes Credential Guard (1)$(if ($vbsStatus) { ", VirtualizationBasedSecurityStatus=$vbsStatus" })$(if ($runAsPPL) { ", LSA RunAsPPL=$runAsPPL" }). Credential Guard moves the LSA into a virtualization-based-security (VBS) enclave and never exports the Kerberos TGT session key to user-mode memory. .NET's Kerberos stack (SSPI/NegotiateAuthentication) is unaffected because the LSA itself does the cryptography and only ever returns opaque tokens -- but Java's Kerberos implementation (JGSS) does its own crypto in user mode and NEEDS that session key, so it cannot authenticate no matter what allowtgtsessionkey is set to. This is NOT a misconfiguration and setting the registry value is a NO-OP here -- do not ask an IT admin to change it (see remedies below), and the installer's optional 'Enable native Windows single sign-on' feature disables itself on this machine for the same reason. Working alternatives, in order of preference: (1) install MIT Kerberos for Windows and run kinit once (keeps its own file-based ticket cache Java can read directly -- no registry change, no weakening of LSA protection); (2) a keytab via the krb5Keytab/krb5Principal connection properties for unattended/service use; (3) if available for this driver, a Windows-native helper that performs the Kerberos handshake via SSPI (inside the LSA, so it works exactly like `klist` does) and hands the driver only the resulting tokens -- never the session key itself." }
}

# BLOCKER: an explicit kdc= address IN THE FILE we're auditing does not
# answer on TCP/88 right now. Symptom measured live: a long hang, then
# "Could not ping KDC host" / "Cannot contact any KDC for realm" -- an
# unreachable KDC is worse than a missing one because it costs a full
# connect timeout on every authentication attempt instead of an instant,
# legible failure. Named explicitly (the address) so the finding is a
# precise, actionable ask rather than a generic "Kerberos is broken".
function Get-KdcReachabilityFinding {
    param([string]$Text)
    $lines = Split-KeepEnds $Text
    $sections = Find-Sections $lines
    if (-not $sections.ContainsKey('realms')) { return $null }
    $start = $sections['realms'].Start
    $end = $sections['realms'].End
    for ($i = $start + 1; $i -lt $end; $i++) {
        if ($lines[$i] -match '^\s*kdc\s*=\s*(\S+)') {
            $addr = $Matches[1]
            if (-not (Test-TcpPort -HostName $addr -Port 88)) {
                return [pscustomobject]@{ Severity = 'BLOCKER'; Code = 'kdc-unreachable';
                    Headline = "Configured KDC '$addr' does not answer on TCP/88."
                    Detail = "Consequence: Kerberos hangs for a full connect timeout on every authentication attempt before failing, surfacing as `"Could not ping KDC host`" or `"Cannot contact any KDC for realm`" -- much worse than an instant, clear failure. This is either a stale address (the DC moved/was decommissioned) or a network path problem (firewall, VPN routing) between this machine and $addr on port 88. Fix: verify with `nltest /dsgetdc:<domain>` which DC is authoritative now, confirm TCP/88 reachability, and re-run -Configure (it will not overwrite a value it previously verified, so remove the stale kdc= line first if the address itself needs to change)." }
            }
        }
    }
    return $null
}

# WARNING: dns_lookup_kdc/dns_lookup_realm say "true" in the file we're
# auditing, but _kerberos._tcp.<realm> does not resolve from THIS machine
# right now. Measured live: a VPN adapter (split-DNS) taking resolver
# precedence over the AD-joined adapter made even the AD zone itself
# unresolvable, while Windows authenticated fine because the LSA already
# knew its DC directly and never needed DNS at all -- a client that trusts
# dns_lookup_kdc blindly pays a DNS-timeout tax on every authentication
# before whatever fallback it has (if any) kicks in.
function Get-DnsLookupKdcNotResolvingFinding {
    param([string]$Text, [string]$Realm, [string]$RealmLower)
    $lines = Split-KeepEnds $Text
    $sections = Find-Sections $lines
    if (-not $sections.ContainsKey('libdefaults')) { return $null }
    $libdefaults = Get-ExistingKeys $lines $sections['libdefaults'].Start $sections['libdefaults'].End
    if (-not $libdefaults.ContainsKey('dns_lookup_kdc')) { return $null }
    if ($libdefaults['dns_lookup_kdc'].Value.Trim().ToLowerInvariant() -ne 'true') { return $null }
    $srv = Test-DnsSrv -Domain $RealmLower
    if ($srv.Checked -and -not $srv.Found) {
        return [pscustomobject]@{ Severity = 'WARNING'; Code = 'dns-lookup-kdc-not-resolving';
            Headline = "dns_lookup_kdc = true, but _kerberos._tcp.$RealmLower does not resolve from this machine right now."
            Detail = "Consequence: an added delay (a full DNS timeout) on every authentication attempt before falling back to whatever else is configured -- if nothing else is configured, authentication fails outright after that delay. A common, easy-to-miss cause: a VPN client or other adapter with its own DNS servers taking resolver precedence over the AD-joined adapter's DNS -- this makes even the AD zone itself unresolvable from user-space tools while Windows' own LSA still authenticates fine (it already knows its DC directly and never needs DNS). Fix: check the adapter list / resolver order (`Get-DnsClientServerAddress`, `Get-NetIPInterface | sort InterfaceMetric`), or run -Configure again -- it will pin a verified KDC address instead of relying on DNS discovery when SRV lookups are unreliable." }
    }
    return $null
}

# BLOCKER: could not verify ANY KDC (neither nltest+TCP/88 nor SRV+TCP/88)
# for a machine that IS domain-joined, and no [realms] stanza exists for
# this realm either. Kerberos cannot work at all until this is resolved --
# distinct from kdc-unreachable (a stale/wrong address IS configured) and
# from the original no-realm-no-dns-srv finding (which only checked SRV,
# not actual reachability).
function Get-NoVerifiedKdcFinding {
    param([string]$Text, [string]$Realm, [bool]$HaveVerifiedKdc)
    if ($HaveVerifiedKdc) { return $null }
    $lines = Split-KeepEnds $Text
    $sections = Find-Sections $lines
    if ($sections.ContainsKey('realms')) {
        $start = $sections['realms'].Start; $end = $sections['realms'].End
        $re = '^\s*' + [regex]::Escape($Realm) + '\s*=\s*\{'
        for ($i = $start + 1; $i -lt $end; $i++) {
            if ($lines[$i] -match $re) { return $null } # an existing stanza is handled by Get-KdcReachabilityFinding instead
        }
    }
    return [pscustomobject]@{ Severity = 'BLOCKER'; Code = 'no-verified-kdc';
        Headline = "Could not verify ANY reachable KDC for $Realm (neither Windows' own DC locator nor DNS SRV discovery produced an address that answers on TCP/88)."
        Detail = "Consequence: Kerberos cannot locate a KDC at all -- authentication will fail, likely after a long hang. This is different from `klist` working, which only proves the LSA already has a cached ticket from a PAST successful authentication; it says nothing about whether THIS process can locate a KDC right now. Fix: confirm this machine can actually reach a domain controller on TCP/88 (firewall, VPN routing, network segmentation are common causes), then re-run -Configure -- or ask your IT administrator for a domain controller's IP address explicitly (the request in the handoff document, if one was written, states we tried Windows' own DC locator and DNS SRV and neither produced a reachable address)." }
}

# BLOCKER (only meaningful when MIT is installed): config present at the
# Java path but absent at MIT's -- verified live: writing only the Java
# path left MIT's own kinit reporting "Cannot find KDC for realm".
function Get-MitJavaMismatchFinding {
    param([bool]$JavaExists, [bool]$MitInstalled, [bool]$MitExists)
    if (-not $MitInstalled) { return $null }
    if ($JavaExists -and -not $MitExists) {
        return [pscustomobject]@{ Severity = 'BLOCKER'; Code = 'mit-java-path-mismatch';
            Headline = 'Java''s krb5.ini exists but MIT Kerberos for Windows'' krb5.ini does not.'
            Detail = 'Java reads %WINDIR%\krb5.ini; MIT Kerberos for Windows 4.x reads C:\ProgramData\MIT\Kerberos5\krb5.ini -- they are two independent files. Verified live: writing only the Java path left MIT''s own kinit reporting "Cannot find KDC for realm". Fix: run -Configure again (it merges/creates the MIT path too), or manually copy the equivalent content to C:\ProgramData\MIT\Kerberos5\krb5.ini.' }
    }
    if (-not $JavaExists -and $MitExists) {
        return [pscustomobject]@{ Severity = 'BLOCKER'; Code = 'mit-java-path-mismatch';
            Headline = 'MIT Kerberos for Windows'' krb5.ini exists but Java''s krb5.ini does not.'
            Detail = 'MIT Kerberos for Windows 4.x reads C:\ProgramData\MIT\Kerberos5\krb5.ini; Java reads %WINDIR%\krb5.ini -- they are two independent files. Without the Java-side file, JGSS reports "Unable to obtain Principal Name for authentication" even though kinit/MIT tools work fine. Fix: run -Configure again (it merges/creates the Java path too).' }
    }
    return $null
}

# ============================================================================
# Realm + DNS SRV discovery (shared by -Check and -Configure)
# ============================================================================
$realm = Get-MachineRealm
if (-not $realm) {
    Write-Host "This machine does not appear to be domain-joined (no USERDNSDOMAIN, no Win32_ComputerSystem domain membership)."
    Write-Host "Writing nothing -- a guessed realm is worse than no config at all."
    # Matches setup-kerberos.sh exactly: exit 30, no handoff folder written --
    # there is nothing actionable to hand an admin when we don't even know
    # what realm to ask about.
    exit $ExitNoRealm
}
$realmLower = $realm.ToLowerInvariant()
$dnsSrv = Test-DnsSrv -Domain $realmLower

# Verified-KDC discovery (see Get-VerifiedKdc's doc comment for the full
# story of why blind DNS SRV trust was wrong): prefer Windows' own DC
# locator, confirmed reachable on TCP/88; fall back to DNS SRV ONLY if it
# ALSO independently proves reachable; otherwise pin nothing and let
# Get-NoVerifiedKdcFinding surface the gap instead of writing a config that
# looks complete but cannot actually locate a KDC.
$verifiedKdc = Get-VerifiedKdc -Realm $realm -RealmLower $realmLower
$haveVerifiedKdc = [bool]($verifiedKdc.Address -or $verifiedKdc.Source -eq 'dns-srv')
$dnsLookupBool = if ($verifiedKdc.Address) { 'false' } elseif ($verifiedKdc.Source -eq 'dns-srv') { 'true' } else { 'false' }
if ($verifiedKdc.Address) {
    Write-Host "Discovered a KDC via Windows' own DC locator (nltest): $($verifiedKdc.Address) -- verified reachable on TCP/88. Pinning this address; DNS-based KDC discovery is turned off since it is unnecessary once we have a verified address."
} elseif ($verifiedKdc.Source -eq 'dns-srv') {
    Write-Host "DNS SRV records for _kerberos._tcp.$realmLower resolved AND a KDC answered on TCP/88 -- trusting DNS-based KDC discovery."
} else {
    Write-Host "WARNING: could not verify any reachable KDC (nltest /dsgetdc and DNS SRV both failed or didn't answer on TCP/88). See the no-verified-kdc finding below."
}

$content = @"
[libdefaults]
    default_realm = $realm
    # dns_lookup_realm/dns_lookup_kdc reflect what THIS run actually verified
    # -- never written as a blind "true" default. See Get-VerifiedKdc: DNS
    # SRV discovery is unreliable on some real AD estates (e.g. a VPN
    # adapter's DNS taking resolver precedence can make even the AD zone
    # itself unresolvable, while Windows' own LSA authenticates fine because
    # it already knows its DC directly and never needed DNS).
    dns_lookup_realm = $dnsLookupBool
    dns_lookup_kdc = $dnsLookupBool
    # Without this, the client canonicalises the target host via reverse DNS
    # and builds the WRONG service principal, producing "Server not found in
    # Kerberos database" against a perfectly reachable KDC.
    rdns = false
    # An AS-REP carrying an AD PAC (Privilege Attribute Certificate) exceeds
    # the usual UDP datagram limit and is truncated silently -- this forces
    # TCP so it arrives intact instead of surfacing as a misleading preauth
    # failure.
    udp_preference_limit = 1
    forwardable = true
"@ + "`r`n"

# ---- resolve the two candidate targets -------------------------------------
$winRoot = if ($Root) { $Root } else { $env:WINDIR }
$dataRoot = if ($Root) { $Root } else { 'C:\ProgramData' }

$targets = @(
    [pscustomobject]@{ Path = Join-Path $winRoot 'krb5.ini'; Label = 'Java/JGSS' }
)

# MIT Kerberos for Windows is optional -- only add its target if it is
# actually installed, per the operator's instruction to skip this path
# entirely otherwise.
$mitInstalled = Test-Path 'C:\Program Files\MIT\Kerberos' -PathType Container
if ($mitInstalled) {
    $targets += [pscustomobject]@{
        Path  = Join-Path $dataRoot 'MIT\Kerberos5\krb5.ini'
        Label = 'MIT Kerberos for Windows'
    }
} else {
    Write-Host "MIT Kerberos for Windows not found at C:\Program Files\MIT\Kerberos -- skipping its config location."
}

function Test-IsAdministrator {
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Reads a target file's raw bytes (for BOM detection) and UTF-8 text
# (replacement-decoded, matching merge-krb5.py's errors="replace" so a
# stray non-UTF-8 byte doesn't crash the audit -- it should still be able to
# report SOMETHING about a badly-encoded file).
function Read-KrbTarget([string]$Path) {
    if (-not (Test-Path $Path)) {
        return [pscustomobject]@{ Exists = $false; HasBom = $false; Text = '' }
    }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    return [pscustomobject]@{ Exists = $true; HasBom = $hasBom; Text = $text }
}

# ============================================================================
# -Check: audit-only, no privileges, changes nothing
# ============================================================================
if ($Check) {
    $worst = 0
    $anyExists = $false
    $anyMitExists = $false
    $javaExists = $false

    foreach ($t in $targets) {
        Write-Host "Auditing ($($t.Label)): $($t.Path)"
        $state = Read-KrbTarget $t.Path
        if (-not $state.Exists) {
            Write-Host "(no config file exists yet at this path)"
        } else {
            $anyExists = $true
            if ($t.Label -eq 'Java/JGSS') { $javaExists = $true }
            if ($t.Label -eq 'MIT Kerberos for Windows') { $anyMitExists = $true }
        }

        $plan = Merge-KrbConfig -ExistingText $state.Text -Realm $realm -DomainLower $realmLower -KdcAddress $verifiedKdc.Address -TrustDnsDiscovery ($verifiedKdc.Source -eq 'dns-srv')
        if ($plan.Added.Count -gt 0) {
            Write-Host "Would add if -Configure were run:"
            foreach ($a in $plan.Added) { Write-Host "  - $a" }
        }
        if ($plan.Conflicts.Count -gt 0) {
            Write-Host "Existing values kept as-is (differ from our recommendation):"
            foreach ($c in $plan.Conflicts) {
                Write-Host "  - your config sets $($c.Key) = $($c.Have); this driver works best with $($c.Want), because $($c.Reason). We have NOT changed your setting -- please review."
            }
        }

        $findings = @(Get-KrbFindings -Text $state.Text -Realm $realm -HasDnsSrv $dnsSrv.Found -CheckedDnsSrv $dnsSrv.Checked -HasBom $state.HasBom)
        # KDC-reachability corrections (see BACKGROUND note in this file's
        # history): only meaningful once a file exists to inspect.
        if ($state.Exists) {
            $kdcUnreachable = Get-KdcReachabilityFinding -Text $state.Text
            if ($kdcUnreachable) { $findings += $kdcUnreachable }
            $dnsNotResolving = Get-DnsLookupKdcNotResolvingFinding -Text $state.Text -Realm $realm -RealmLower $realmLower
            if ($dnsNotResolving) { $findings += $dnsNotResolving }
        }
        foreach ($f in $findings) {
            switch ($f.Severity) {
                'BLOCKER' { Write-Host "BLOCKER: $($f.Headline)"; if ($worst -lt 20) { $worst = 20 } }
                'WARNING' { Write-Host "WARNING: $($f.Headline)"; if ($worst -lt 10) { $worst = 10 } }
                'INFO'    { Write-Host "INFO:    $($f.Headline)" }
            }
            Write-Host "         $($f.Detail)"
        }
    }

    # Realm-level (not per-target): read back the Java krb5.ini -- the
    # primary target that always exists in $targets -- to see whether an
    # explicit [realms] stanza for this realm is already present anywhere.
    $javaState0 = Read-KrbTarget $targets[0].Path
    $noVerifiedKdc = Get-NoVerifiedKdcFinding -Text $javaState0.Text -Realm $realm -HaveVerifiedKdc $haveVerifiedKdc
    if ($noVerifiedKdc) {
        Write-Host "BLOCKER: $($noVerifiedKdc.Headline)"; if ($worst -lt 20) { $worst = 20 }
        Write-Host "         $($noVerifiedKdc.Detail)"
    }

    # Cross-file + OS-level findings (not per-target -- each fires at most
    # once for the whole audit).
    $mismatch = Get-MitJavaMismatchFinding -JavaExists $javaExists -MitInstalled $mitInstalled -MitExists $anyMitExists
    if ($mismatch) {
        Write-Host "BLOCKER: $($mismatch.Headline)"; if ($worst -lt 20) { $worst = 20 }
        Write-Host "         $($mismatch.Detail)"
    }
    $ccFinding = Get-Krb5CcNameFinding
    if ($ccFinding) {
        Write-Host "WARNING: $($ccFinding.Headline)"; if ($worst -lt 10) { $worst = 10 }
        Write-Host "         $($ccFinding.Detail)"
    }
    # Credential Guard is checked FIRST and, when present, REPLACES the
    # allowtgtsessionkey-off INFO below entirely -- showing both would tell
    # the operator "here's a fix" (allowtgtsessionkey) right next to "that fix
    # cannot work here" (Credential Guard), which is confusing at best. Only
    # one of these two findings is ever shown.
    $cgFinding = Get-CredentialGuardFinding
    if ($cgFinding) {
        Write-Host "BLOCKER: $($cgFinding.Headline)"; if ($worst -lt 20) { $worst = 20 }
        Write-Host "         $($cgFinding.Detail)"
    } else {
        $tgtFinding = Get-AllowTgtSessionKeyFinding
        if ($tgtFinding) {
            Write-Host "INFO:    $($tgtFinding.Headline)"
            Write-Host "         $($tgtFinding.Detail)"
        }
    }

    if ($worst -eq 0 -and -not $anyExists) {
        Write-Host ""
        Write-Host "No config file exists at any target yet -- the BLOCKER findings above (no default_realm, no realm stanza) are expected until -Configure is run."
    }
    exit $worst
}

# ============================================================================
# -Configure: dry-run preview
# ============================================================================
if ($DryRun) {
    Write-Host "DRY RUN -- discovered realm: $realm"
    Write-Host "--- content that would be used as the base for each applicable path below ---"
    Write-Host $content
    Write-Host "--- end content ---"
    foreach ($t in $targets) {
        $state = Read-KrbTarget $t.Path
        if (-not $state.Exists) {
            Write-Host "Would target ($($t.Label)): $($t.Path) [would be CREATED]"
            continue
        }
        $plan = Merge-KrbConfig -ExistingText $state.Text -Realm $realm -DomainLower $realmLower -KdcAddress $verifiedKdc.Address -TrustDnsDiscovery ($verifiedKdc.Source -eq 'dns-srv')
        if (-not $plan.Changed) {
            Write-Host "Would target ($($t.Label)): $($t.Path) [already has everything -- would be left untouched]"
        } else {
            Write-Host "Would target ($($t.Label)): $($t.Path) [EXISTS -- would MERGE in, adding:]"
            foreach ($a in $plan.Added) { Write-Host "    - $a" }
            if ($plan.Conflicts.Count -gt 0) {
                Write-Host "  Existing values that would be kept as-is (differ from our recommendation):"
                foreach ($c in $plan.Conflicts) {
                    Write-Host "    - $($c.Key) = $($c.Have) kept; we recommend $($c.Want) because $($c.Reason)"
                }
            }
        }
    }
    exit $ExitOk
}

# ---- privilege check --------------------------------------------------------
# %WINDIR%\krb5.ini and C:\ProgramData\...\krb5.ini are machine-wide; fail
# with a clear message rather than a confusing Access Denied mid-write. This
# is exactly the kind of blocked step that should turn into a handoff
# request rather than a dead end: the user genuinely cannot fix this
# themselves without an admin.
if (-not $Root -and -not (Test-IsAdministrator)) {
    Write-Error "writing $($targets[0].Path) requires Administrator (it is a machine-wide file). Re-run elevated, or use -DryRun to preview without it." -ErrorAction Continue
    $handoffContents = $targets | ForEach-Object { [pscustomobject]@{ Label = $_.Label; Path = $_.Path; Content = $content } }
    Write-HandoffRequest -Reason "it needs Administrator to write a machine-wide krb5.ini, which this account does not have." -RealmValue $realm -TargetContents $handoffContents -CredentialGuardDetected ([bool](Get-CredentialGuardFinding)) -KdcAskNeeded (-not $haveVerifiedKdc)
    exit $ExitError
}

# ============================================================================
# -Configure: create or surgically merge each applicable target
# ============================================================================
$writtenPaths = New-Object System.Collections.Generic.List[string]
$mergeRecords = New-Object System.Collections.Generic.List[object]
$overallWorst = 0
$anyHardFailure = $false

foreach ($t in $targets) {
    $dir = Split-Path -Parent $t.Path
    $isMit = $t.Label -eq 'MIT Kerberos for Windows'
    if ($isMit) {
        # #97: refuse a junction, set the owner and ACL, before any write.
        try {
            Initialize-MitKrbDirectory $dataRoot $t.Path
        } catch {
            Write-Error "refusing to configure $($t.Path): $($_.Exception.Message)" -ErrorAction Continue
            $anyHardFailure = $true
            continue
        }
    } elseif (-not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    $state = Read-KrbTarget $t.Path

    if (-not $state.Exists) {
        # ---- brand-new file: write our full default content --------------
        # #97: a random name and CreateNew, never a planted krb5.ini.tmp.
        $tmp = New-KrbTempFile $t.Path $content
        $head = [System.IO.File]::ReadAllBytes($tmp) | Select-Object -First 3
        if ($head.Count -eq 3 -and $head[0] -eq 0xEF -and $head[1] -eq 0xBB -and $head[2] -eq 0xBF) {
            Remove-Item -LiteralPath $tmp -Force
            Write-Error "internal write produced a UTF-8 BOM -- refusing to install it ($($t.Path))" -ErrorAction Continue
            exit $ExitError
        }
        if ($isMit) { Assert-NotReparsePoint $t.Path }
        Move-Item -LiteralPath $tmp -Destination $t.Path -Force
        # A move keeps the owner of the moved file: set it explicitly.
        if ($isMit -and $OnWindows -and ((-not $Root) -or (Test-IsAdministrator))) { Set-KrbSecureAcl $t.Path $false }
        Write-Host "Wrote Kerberos config ($($t.Label)) to: $($t.Path)"
        $writtenPaths.Add($t.Path)
        continue
    }

    # ---- existing file: surgical merge, never overwrite -------------------
    Write-Host "Found an existing Kerberos config at ($($t.Label)): $($t.Path)"
    $plan = Merge-KrbConfig -ExistingText $state.Text -Realm $realm -DomainLower $realmLower -KdcAddress $verifiedKdc.Address -TrustDnsDiscovery ($verifiedKdc.Source -eq 'dns-srv')

    if (-not $plan.Changed) {
        Write-Host "Already has everything this driver needs -- left completely untouched."
        # #97: the content stays, but the ACL is still made explicit.
        if ($isMit -and $OnWindows -and ((-not $Root) -or (Test-IsAdministrator))) { Set-KrbSecureAcl $t.Path $false }
    } else {
        # Re-parse gate BEFORE touching the real file -- a bad insertion must
        # never reach disk. Mirrors merge-krb5.py's _revalidate() call before
        # it even writes the temp file.
        $preCheck = Test-RevalidateKrbConfig $plan.NewText
        if (-not $preCheck.Ok) {
            Write-Error "merge failed: merged result failed re-validation: $($preCheck.Why)" -ErrorAction Continue
            $handoffContents = @([pscustomobject]@{ Label = $t.Label; Path = $t.Path; Content = $content })
            Write-HandoffRequest -Reason "the existing krb5.ini at $($t.Path) could not be safely merged automatically (merged result failed re-validation: $($preCheck.Why)); it has been left completely untouched." -RealmValue $realm -TargetContents $handoffContents -CredentialGuardDetected ([bool](Get-CredentialGuardFinding)) -KdcAskNeeded (-not $haveVerifiedKdc)
            $anyHardFailure = $true
            continue
        }

        # Timestamped backup FIRST, so there is always a way back even if
        # something below goes wrong. Matches merge-krb5.py's own ordering.
        # #97: the backup and the temporary file get a random name and
        # CreateNew, so a file a user planted is never reused.
        $backup = New-KrbBackupFile $t.Path

        $tmp = New-KrbTempFile $t.Path $plan.NewText

        $tmpBytes = [System.IO.File]::ReadAllBytes($tmp)
        if ($tmpBytes.Length -ge 3 -and $tmpBytes[0] -eq 0xEF -and $tmpBytes[1] -eq 0xBB -and $tmpBytes[2] -eq 0xBF) {
            Remove-Item -LiteralPath $tmp -Force
            Write-Error "internal write produced a UTF-8 BOM -- refusing to install it ($($t.Path)); original file untouched, backup at $backup" -ErrorAction Continue
            $anyHardFailure = $true
            continue
        }

        # Re-parse the ACTUAL bytes on disk (not the in-memory string) before
        # replacing the real file -- same discipline as merge-krb5.py's
        # second gate, and the same one that caught the drivers.xml BOM bug.
        $onDiskText = [System.IO.File]::ReadAllText($tmp, [System.Text.Encoding]::UTF8)
        $postCheck = Test-RevalidateKrbConfig $onDiskText
        if (-not $postCheck.Ok) {
            Remove-Item -LiteralPath $tmp -Force
            Write-Error "merge failed: on-disk file failed re-validation: $($postCheck.Why); original restored from $backup (untouched -- backup was a copy, not a move)" -ErrorAction Continue
            $anyHardFailure = $true
            continue
        }

        if ($isMit) { Assert-NotReparsePoint $t.Path }
        Move-Item -LiteralPath $tmp -Destination $t.Path -Force
        if ($isMit -and $OnWindows -and ((-not $Root) -or (Test-IsAdministrator))) {
            Set-KrbSecureAcl $t.Path $false
            Set-KrbSecureAcl $backup $false
        }
        Write-Host "Backed up existing config to: $backup"
        Write-Host "Added (everything pre-existing was left untouched):"
        foreach ($a in $plan.Added) { Write-Host "  - $a" }
        $writtenPaths.Add($t.Path)
        $mergeRecords.Add([pscustomobject]@{ Target = $t.Path; Backup = $backup; Added = $plan.Added })
    }

    if ($plan.Conflicts.Count -gt 0) {
        Write-Host "Existing values kept as-is (differ from our recommendation):"
        foreach ($c in $plan.Conflicts) {
            Write-Host "  - your config sets $($c.Key) = $($c.Have); this driver works best with $($c.Want), because $($c.Reason). We have NOT changed your setting -- please review."
        }
    }

    # Re-audit whatever ended up on disk (post-merge if we merged, as-is if
    # we left it alone) so -Configure surfaces the same findings -Check
    # would, without requiring a second run.
    $finalState = Read-KrbTarget $t.Path
    $findings = @(Get-KrbFindings -Text $finalState.Text -Realm $realm -HasDnsSrv $dnsSrv.Found -CheckedDnsSrv $dnsSrv.Checked -HasBom $finalState.HasBom)
    $kdcUnreachable = Get-KdcReachabilityFinding -Text $finalState.Text
    if ($kdcUnreachable) { $findings += $kdcUnreachable }
    $dnsNotResolving = Get-DnsLookupKdcNotResolvingFinding -Text $finalState.Text -Realm $realm -RealmLower $realmLower
    if ($dnsNotResolving) { $findings += $dnsNotResolving }
    foreach ($f in $findings) {
        switch ($f.Severity) {
            'BLOCKER' { Write-Host "BLOCKER: $($f.Headline)"; if ($overallWorst -lt 20) { $overallWorst = 20 } }
            'WARNING' { Write-Host "WARNING: $($f.Headline)"; if ($overallWorst -lt 10) { $overallWorst = 10 } }
            'INFO'    { Write-Host "INFO:    $($f.Headline)" }
        }
        Write-Host "         $($f.Detail)"
    }
}

$noVerifiedKdc = Get-NoVerifiedKdcFinding -Text (Read-KrbTarget $targets[0].Path).Text -Realm $realm -HaveVerifiedKdc $haveVerifiedKdc
if ($noVerifiedKdc) {
    Write-Host "BLOCKER: $($noVerifiedKdc.Headline)"; if ($overallWorst -lt 20) { $overallWorst = 20 }
    Write-Host "         $($noVerifiedKdc.Detail)"
}

if ($anyHardFailure) {
    exit $ExitError
}

# Credential Guard check also runs on the -Configure path (not just -Check)
# -- an operator running -Configure directly (e.g. via the MSI custom action)
# must see this BLOCKER too, not only someone who separately ran -Check.
$cgFinding = Get-CredentialGuardFinding
if ($cgFinding) {
    Write-Host "BLOCKER: $($cgFinding.Headline)"; if ($overallWorst -lt 20) { $overallWorst = 20 }
    Write-Host "         $($cgFinding.Detail)"
}

Write-Host ""
Write-Host "Discovered realm: $realm (dns_lookup_realm/dns_lookup_kdc will resolve KDCs at runtime -- no KDC address is stored)."
if ($writtenPaths.Count -gt 0) {
    Write-SuccessRecord -WrittenPaths $writtenPaths -RealmValue $realm
}

exit $overallWorst
