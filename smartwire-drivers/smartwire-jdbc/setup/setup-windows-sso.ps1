<#
.SYNOPSIS
  smartwire-jdbc: conditionally sets allowtgtsessionkey, refusing as a clear
  no-op on a Credential Guard machine where it cannot help.

.DESCRIPTION
  Backs the MSI's optional "WindowsSso" feature. That feature used to be a
  bare <RegistryValue> in wix.wxs.j2 -- but Windows Defender Credential Guard
  makes allowtgtsessionkey provably inert (see setup-kerberos.ps1's
  Get-CredentialGuardFinding for the full mechanism: Credential Guard moves
  the LSA into a VBS enclave and never exports the TGT session key to user
  mode, so there is no session key in reach for this registry value to
  expose). Offering a change that provably does nothing is worse than
  offering nothing -- an operator who enables this feature on such a machine
  would reasonably conclude Kerberos SSO is still broken because THEIR
  action didn't work, when in fact no action could have worked.

  So this script performs the SAME Credential Guard detection setup-kerberos
  .ps1 uses (kept in manual lockstep -- both are small, single-purpose
  checks, and a shared module would need its own packaging/signing story for
  one function) and either:
    - writes allowtgtsessionkey=1 and exits 0 (Credential Guard absent), or
    - writes NOTHING, logs a clear explanation to the MSI log, and exits 0
      (Return="ignore" is not relied upon here -- this always exits 0 by
      design, because "correctly declining to do something inert" is a
      SUCCESSFUL run of this feature, not a failure of the install).

.PARAMETER Configure
  Perform the check and (if applicable) the registry write. The only mode
  this script has -- there is no -Check/-DryRun twin because unlike
  setup-kerberos.ps1 this makes exactly one small, reversible change.
#>
[CmdletBinding()]
param(
    [switch]$Configure
)

$ErrorActionPreference = 'Stop'

# Mirrors setup-kerberos.ps1's Get-CredentialGuardFinding detection exactly
# (same two independent signals: Win32_DeviceGuard.SecurityServicesRunning
# and LSA RunAsPPL) -- see that file for the full reasoning. Duplicated
# rather than shared because this script ships and runs standalone from the
# MSI custom action, with no module-loading step of its own.
function Test-CredentialGuardRunning {
    $running = $false
    try {
        $dg = Get-CimInstance -Namespace 'root\Microsoft\Windows\DeviceGuard' -ClassName Win32_DeviceGuard -ErrorAction Stop
        if ($dg -and ($dg.SecurityServicesRunning -contains 1)) { $running = $true }
    } catch {
        # WMI class absent/locked down -- fall through to the registry-only signal.
    }
    try {
        $prop = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa' -Name RunAsPPL -ErrorAction SilentlyContinue
        if ($prop -and $prop.RunAsPPL -ge 1) { $running = $true }
    } catch {}
    return $running
}

if (-not $Configure) {
    Write-Host "Usage: setup-windows-sso.ps1 -Configure"
    exit 1
}

if (Test-CredentialGuardRunning) {
    Write-Host "Windows Defender Credential Guard is running on this machine -- allowtgtsessionkey would be a no-op (the session key never reaches user-mode LSA memory), so it was NOT set. See setup-kerberos.ps1 -Check for the full explanation and working alternatives (MIT Kerberos + kinit, a keytab, or this driver's SSPI helper if shipped)."
    exit 0
}

$path = 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa\Kerberos\Parameters'
if (-not (Test-Path $path)) {
    New-Item -Path $path -Force | Out-Null
}
Set-ItemProperty -Path $path -Name allowtgtsessionkey -Value 1 -Type DWord
Write-Host "Set allowtgtsessionkey=1 at $path."
exit 0
