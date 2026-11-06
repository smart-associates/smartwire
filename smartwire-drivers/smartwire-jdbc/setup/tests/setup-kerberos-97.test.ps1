# Pester-free regression test for #97 (setup-kerberos.ps1, MIT target under
# C:\ProgramData). It loads the helper functions from the script's AST (the
# script body is not run) and checks that:
#   1. a junction or symbolic link on MIT, Kerberos5 or krb5.ini is refused;
#   2. a planted krb5.ini.tmp is never reused: the temporary file gets a
#      random name, and CreateNew refuses an existing name;
#   3. the backup gets a random name and holds the original bytes;
#   4. a missing directory chain is created (the -Root test hook).
# The owner and ACL step (Set-KrbSecureAcl) runs only on Windows; on Windows
# run this test elevated to cover it too.
# Run: pwsh -NoProfile -File tests/setup-kerberos-97.test.ps1
$ErrorActionPreference = 'Stop'
$script = Join-Path (Split-Path -Parent $PSScriptRoot) 'setup-kerberos.ps1'
$tokens = $null; $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($script, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw "parse errors: $($errors -join '; ')" }
$want = 'Assert-NotReparsePoint', 'Assert-TrustedOwner', 'Set-KrbSecureAcl', 'Initialize-MitKrbDirectory', 'New-KrbTempFile', 'New-KrbBackupFile', 'Test-IsAdministrator'
$defs = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $want -contains $n.Name }, $true)
foreach ($d in $defs) { . ([scriptblock]::Create($d.Extent.Text)) }
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$OnWindows = ($PSVersionTable.PSEdition -eq 'Desktop') -or $IsWindows
$failures = 0
function Check([bool]$ok, [string]$msg) { if (-not $ok) { $script:failures++; Write-Host "FAILED: $msg" } else { Write-Host "ok   $msg" } }
function Expect-Refusal([scriptblock]$block, [string]$msg) {
    try { & $block; Check $false $msg } catch { Check ($_.Exception.Message -match 'reparse point') $msg }
}
function New-Link([string]$Link, [string]$Target) {
    if ($OnWindows) { New-Item -ItemType Junction -Path $Link -Target $Target | Out-Null }
    else { New-Item -ItemType SymbolicLink -Path $Link -Target $Target | Out-Null }
}

$base = Join-Path ([System.IO.Path]::GetTempPath()) ("krb97-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $base | Out-Null
try {
    $outside = Join-Path $base 'outside'; New-Item -ItemType Directory -Path $outside | Out-Null

    # 1a. MIT is a link.
    $r1 = Join-Path $base 'r1'; New-Item -ItemType Directory -Path $r1 | Out-Null
    New-Link (Join-Path $r1 'MIT') $outside
    $Root = $r1
    Expect-Refusal { Initialize-MitKrbDirectory $r1 (Join-Path $r1 'MIT/Kerberos5/krb5.ini') } 'a link at MIT is refused'
    Check (-not (Test-Path (Join-Path $outside 'Kerberos5'))) 'nothing was created through the MIT link'

    # 1b. Kerberos5 is a link.
    $r2 = Join-Path $base 'r2'; New-Item -ItemType Directory -Path (Join-Path $r2 'MIT') -Force | Out-Null
    New-Link (Join-Path $r2 'MIT/Kerberos5') $outside
    $Root = $r2
    Expect-Refusal { Initialize-MitKrbDirectory $r2 (Join-Path $r2 'MIT/Kerberos5/krb5.ini') } 'a link at Kerberos5 is refused'

    # 1c. krb5.ini is a link.
    $r3 = Join-Path $base 'r3'; New-Item -ItemType Directory -Path (Join-Path $r3 'MIT/Kerberos5') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $outside 'victim.ini') -Value 'x'
    New-Item -ItemType SymbolicLink -Path (Join-Path $r3 'MIT/Kerberos5/krb5.ini') -Target (Join-Path $outside 'victim.ini') | Out-Null
    $Root = $r3
    Expect-Refusal { Initialize-MitKrbDirectory $r3 (Join-Path $r3 'MIT/Kerberos5/krb5.ini') } 'a link at krb5.ini is refused'

    # 4. A missing chain is created.
    $r4 = Join-Path $base 'r4'; New-Item -ItemType Directory -Path $r4 | Out-Null
    $Root = $r4
    $target = Join-Path $r4 'MIT/Kerberos5/krb5.ini'
    Initialize-MitKrbDirectory $r4 $target
    Check (Test-Path (Join-Path $r4 'MIT/Kerberos5') -PathType Container) 'a missing MIT\Kerberos5 chain is created'

    # 2. A planted krb5.ini.tmp is not reused.
    $planted = "$target.tmp"
    Set-Content -LiteralPath $planted -Value 'PLANTED'
    $tmp = New-KrbTempFile $target "[libdefaults]`n"
    Check ($tmp -ne $planted) 'the temporary file has a random name, not krb5.ini.tmp'
    Check ((Get-Content -LiteralPath $planted -Raw).Trim() -eq 'PLANTED') 'the planted krb5.ini.tmp is not written'
    Check ([System.IO.File]::ReadAllText($tmp) -eq "[libdefaults]`n") 'the temporary file holds the new content, no BOM'
    $threw = $false
    try { $fs = [System.IO.File]::Open($tmp, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None); $fs.Dispose() } catch { $threw = $true }
    Check $threw 'CreateNew refuses an existing name'

    # 3. The backup.
    Move-Item -LiteralPath $tmp -Destination $target -Force
    $bak = New-KrbBackupFile $target
    Check ($bak -match '\.bak$' -and $bak -ne "$target.bak") 'the backup has a random name'
    Check ([System.IO.File]::ReadAllText($bak) -eq "[libdefaults]`n") 'the backup holds the original bytes'

    if ($OnWindows -and (Test-IsAdministrator)) {
        $Root = $null
        Set-KrbSecureAcl (Join-Path $r4 'MIT/Kerberos5') $true
        $acl = Get-Acl -LiteralPath (Join-Path $r4 'MIT/Kerberos5')
        Check ($acl.Owner -match 'Administrators') 'the directory owner is Administrators'
        Check ($acl.AreAccessRulesProtected) 'the directory ACL does not inherit'
        $userWrite = $acl.Access | Where-Object { $_.IdentityReference -match 'Users|CREATOR OWNER' -and ($_.FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::Write) }
        Check (-not $userWrite) 'Users and CREATOR OWNER have no write right'
    } else {
        Write-Host 'skip ACL checks: they need an elevated Windows session'
    }
} finally {
    Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failures) { Write-Host "FAILED ($failures)"; exit 1 }
Write-Host 'setup-kerberos-97 test: all passed'
