<#
.SYNOPSIS
    Retrieves all activities (audit log) of a CyberArk account using PACLI.

.DESCRIPTION
    In the Vault, an account is stored as a file in the Root folder of its safe,
    so its activity log is read with the PACLI INSPECTFILE command.
    The script: INIT -> DEFINE VAULT -> DEFAULT -> LOGON -> OPENSAFE ->
    INSPECTFILE -> CLOSESAFE -> LOGOFF -> TERM, and exports the result to CSV.

.PARAMETER PacliPath
    Full path to PACLI.exe.

.PARAMETER VaultName
    Logical name given to the Vault in this PACLI session.

.PARAMETER VaultAddress
    IP address or DNS name of the Vault server.

.PARAMETER VaultPort
    Vault port (default 1858).

.PARAMETER UserName
    Vault user used to log on (needs "View audit" on the safe).

.PARAMETER LogonFile
    Optional credential file created with CreateCredFile.exe.
    If omitted, the password is prompted securely.

.PARAMETER Safe
    Safe that holds the account.

.PARAMETER Folder
    Folder of the account object (default "Root").

.PARAMETER Account
    Account object name, as shown in the PVWA "Name" field
    (e.g. "Operating System-WinDomain-corp.local-svc_backup").

.PARAMETER LogDays
    How many days back to read. Default 3650 (10 years) = effectively "all",
    limited only by the Vault's own audit retention.

.PARAMETER OutputCsv
    Path of the CSV export. Default: .\<Account>_activities.csv

.EXAMPLE
    .\Get-CyberArkAccountActivities.ps1 -VaultAddress 10.0.0.10 -UserName auditor `
        -Safe "WIN-PROD" -Account "Operating System-WinDomain-corp.local-svc_backup"

.EXAMPLE
    .\Get-CyberArkAccountActivities.ps1 -VaultAddress vault.corp.local -UserName auditor `
        -LogonFile C:\PACLI\auditor.cred -Safe "UNIX-PROD" -Account "root-srv01" -LogDays 90
#>

[CmdletBinding()]
param(
    [string]$PacliPath    = "C:\PACLI\Pacli.exe",
    [string]$VaultName    = "Vault",
    [Parameter(Mandatory)][string]$VaultAddress,
    [int]$VaultPort       = 1858,
    [Parameter(Mandatory)][string]$UserName,
    [string]$LogonFile,
    [Parameter(Mandatory)][string]$Safe,
    [string]$Folder       = "Root",
    [Parameter(Mandatory)][string]$Account,
    [int]$LogDays         = 3650,
    [string]$OutputCsv
)

$ErrorActionPreference = "Stop"
$SessionId = Get-Random -Minimum 1 -Maximum 100

if (-not (Test-Path $PacliPath)) { throw "PACLI not found at '$PacliPath'." }
if (-not $OutputCsv) {
    $safeName  = ($Account -replace '[\\/:*?"<>|]', '_')
    $OutputCsv = Join-Path (Get-Location) "$($safeName)_activities.csv"
}

# --- Helpers -----------------------------------------------------------------

function Invoke-Pacli {
    <# Runs one PACLI command and returns its stdout lines. Throws on error. #>
    param(
        [Parameter(Mandatory)][string]$Command,
        [string]$Arguments = "",
        [switch]$Quiet          # hide arguments in verbose output (passwords)
    )
    $fullArgs = "$Command $Arguments SESSIONID=$SessionId".Trim()
    if (-not $Quiet) { Write-Verbose "PACLI $fullArgs" } else { Write-Verbose "PACLI $Command ***" }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = $PacliPath
    $psi.Arguments              = $fullArgs
    $psi.UseShellExecute        = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.CreateNoWindow         = $true

    $p = [System.Diagnostics.Process]::Start($psi)
    $stdout = $p.StandardOutput.ReadToEnd()
    $stderr = $p.StandardError.ReadToEnd()
    $p.WaitForExit()

    if ($p.ExitCode -ne 0) {
        throw "PACLI $Command failed (exit $($p.ExitCode)): $($stderr.Trim()) $($stdout.Trim())"
    }
    return ($stdout -split "`r?`n" | Where-Object { $_.Trim() -ne "" })
}

function Quote([string]$v) { '"' + $v.Replace('"', '""') + '"' }

function ConvertFrom-EnclosedLine {
    <# Splits a PACLI line produced with OUTPUT(...,ENCLOSE) into its fields. #>
    param([string]$Line)
    [regex]::Matches($Line, '"((?:[^"]|"")*)"') | ForEach-Object { $_.Groups[1].Value.Replace('""', '"') }
}

# --- Main --------------------------------------------------------------------

$loggedOn = $false
$safeOpen = $false
$initDone = $false

try {
    Invoke-Pacli INIT | Out-Null
    $initDone = $true

    Invoke-Pacli "DEFINE" "VAULT=$(Quote $VaultName) ADDRESS=$(Quote $VaultAddress) PORT=$VaultPort" | Out-Null
    Invoke-Pacli "DEFAULT" "VAULT=$(Quote $VaultName) USER=$(Quote $UserName)" | Out-Null

    if ($LogonFile) {
        Invoke-Pacli "LOGON" "LOGONFILE=$(Quote $LogonFile)" | Out-Null
    }
    else {
        $secure = Read-Host "Vault password for $UserName" -AsSecureString
        $bstr   = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        try {
            $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
            Invoke-Pacli "LOGON" "PASSWORD=$(Quote $plain)" -Quiet | Out-Null
        }
        finally {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
            Remove-Variable plain -ErrorAction SilentlyContinue
        }
    }
    $loggedOn = $true
    Write-Host "Logged on to $VaultAddress as $UserName" -ForegroundColor Green

    Invoke-Pacli "OPENSAFE" "SAFE=$(Quote $Safe)" | Out-Null
    $safeOpen = $true

    Write-Host "Reading activities of '$Account' in safe '$Safe' (last $LogDays days)..."
    $lines = Invoke-Pacli "INSPECTFILE" ("SAFE=$(Quote $Safe) FOLDER=$(Quote $Folder) " +
                                         "FILE=$(Quote $Account) LOGDAYS=$LogDays OUTPUT(ALL,ENCLOSE)")

    $activities = foreach ($line in $lines) {
        $v = @(ConvertFrom-EnclosedLine $line)
        if ($v.Count -lt 3) { continue }
        [PSCustomObject]@{
            Time             = $v[0]
            User             = $v[1]
            Activity         = $v[2]
            PreviousLocation = $v[3]
            RequestID        = $v[4]
            RequestReason    = $v[5]
            Code             = $v[6]
            Safe             = $Safe
            Folder           = $Folder
            Account          = $Account
        }
    }

    if (-not $activities) {
        Write-Warning "No activity returned for this account."
    }
    else {
        $activities | Export-Csv -Path $OutputCsv -NoTypeInformation -Encoding UTF8
        Write-Host "$(@($activities).Count) activities exported to $OutputCsv" -ForegroundColor Green
        $activities | Select-Object Time, User, Activity, RequestReason | Format-Table -AutoSize
    }
}
catch {
    Write-Error $_
}
finally {
    # Always clean up the PACLI session, even after an error
    if ($safeOpen) { try { Invoke-Pacli "CLOSESAFE" "SAFE=$(Quote $Safe)" | Out-Null } catch {} }
    if ($loggedOn) { try { Invoke-Pacli "LOGOFF" | Out-Null } catch {} }
    if ($initDone) { try { Invoke-Pacli "TERM"   | Out-Null } catch {} }
}
