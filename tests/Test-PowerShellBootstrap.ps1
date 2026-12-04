# Exercise the deployed launch and retry logic without installing an MSI or
# requiring network access. Only the OS/installer boundaries are simulated.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$source = Join-Path (Split-Path $PSScriptRoot -Parent) 'setup.ps1'
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($source, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw ($parseErrors | Out-String) }
foreach ($statement in $ast.EndBlock.Statements) {
    if ($statement -is [Management.Automation.Language.FunctionDefinitionAst]) {
        . ([scriptblock]::Create($statement.Extent.Text))
    }
}
. (Join-Path $PSScriptRoot 'helpers/PortableFileSystem.ps1')

$PowerShellMinimumVersion = [version]'7.4'
$WingetRetryMinutes = 5
$pinnedInstaller = Get-PowerShell7Installer -Architecture arm64

function Check($Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Case([string]$Name, [scriptblock]$Body) {
    $BaseDir = Join-Path ([IO.Path]::GetTempPath()) ('catalog-pwsh-tests-' + [guid]::NewGuid().ToString('N'))
    $LogDir = Join-Path $BaseDir 'Logs'
    $WingetRetryPath = Join-Path $BaseDir 'WinGet-Retry.json'
    $WingetMutexName = 'Softwarekatalog-PwshTest-' + [guid]::NewGuid().ToString('N')
    $state = @{
        Downloads = 0; MsiRuns = 0; WorkerRuns = 0; Messages = @()
        MsiExitCode = 0; ProbeExitCode = 0; WorkerExitCode = 0
        IsSystem = $true; BadHash = $false; SignatureStatus = 'Valid'
    }

    try {
        Initialize-ServiceStorage
        & $Body
        Write-Output "PASS $Name"
    }
    catch {
        foreach ($message in $state.Messages) { Write-Output "Bootstrap log: $message" }
        throw
    }
    finally { Remove-Item -LiteralPath $BaseDir -Recurse -Force }
}

function Test-RunningAsLocalSystem { return $state.IsSystem }
function Get-NativeWindowsArchitecture { return 'arm64' }
function Get-MachinePowerShell7Path { Join-Path $BaseDir 'pwsh.exe' }
function Get-WorkerScriptPath { Join-Path $BaseDir 'catalog worker.ps1' }
function Write-Log { param($Message, $Level) $state.Messages += $Message }

function Start-QueuePowerShell7Process {
    param($Path, $Arguments)

    Check ($Path -eq (Get-MachinePowerShell7Path)) 'PowerShell must be started by its machine path.'
    if ($Arguments -like '-Command *') {
        Check ($Arguments -match "'7\.4'" -and $Arguments -match "'arm64'") 'Probe must check minimum version and native architecture.'
        return $state.ProbeExitCode
    }

    Check ($Arguments -eq ('-ExecutionPolicy Bypass -File "{0}" -Mode ProcessQueue' -f (Get-WorkerScriptPath))) 'Unexpected worker command line.'
    $state.WorkerRuns++
    return $state.WorkerExitCode
}

function Get-TestPowerShellInstallerSignature {
    param($LiteralPath)

    $certificate = [pscustomobject]@{}
    $certificate | Add-Member -MemberType ScriptMethod -Name GetNameInfo -Value {
        param($NameType, $ForIssuer)
        return 'Microsoft Corporation'
    }
    [pscustomobject]@{ Status = $state.SignatureStatus; SignerCertificate = $certificate }
}

# Keep the test double ahead of native command discovery on both engines.
Set-Alias -Name Get-AuthenticodeSignature -Value Get-TestPowerShellInstallerSignature -Scope Script

function Get-PowerShell7Installer {
    param($Architecture)

    Check ($Architecture -ceq 'arm64') 'Bootstrap must select the native architecture.'
    [pscustomobject]@{
        Name = $pinnedInstaller.Name
        Version = $pinnedInstaller.Version
        Uri = $pinnedInstaller.Uri
        Sha256 = '8a9dd05d6888dbf68148aec855972bfceff678ab49c2a845430f87651066e2fa' # SHA-256 of mock MSI
    }
}

function Save-PowerShell7Installer {
    param($Uri, $Path)

    $state.Downloads++
    Check ($Uri -ceq 'https://github.com/PowerShell/PowerShell/releases/download/v7.6.10/PowerShell-7.6.10-win-arm64.msi') 'Bootstrap must fetch the pinned native MSI.'
    $bytes = if ($state.BadHash) { 'tampered MSI' } else { 'mock MSI' }
    [IO.File]::WriteAllText($Path, $bytes)
}

function Invoke-PowerShell7Msi {
    param($Path, $LogPath)

    $state.MsiRuns++
    Check (Test-Path -LiteralPath $Path) 'MSI was not staged.'
    Check ((Split-Path $LogPath -Parent) -eq $LogDir) 'MSI log path must be in the catalog log directory.'
    if ($state.MsiExitCode -in @(0, 3010)) {
        [IO.File]::WriteAllText((Get-MachinePowerShell7Path), '')
        $state.ProbeExitCode = 0
    }

    return $state.MsiExitCode
}

Case 'Existing eligible machine PowerShell launches the worker without downloading' {
    [IO.File]::WriteAllText((Get-MachinePowerShell7Path), '')
    Check (Invoke-QueueWithMachinePowerShell7) 'An eligible machine runtime must be reused.'
    Check ($state.WorkerRuns -eq 1 -and $state.Downloads -eq 0) 'Reusing PowerShell should not download an installer.'
}

Case 'An outdated or wrong-architecture runtime is replaced and the restart requirement is logged' {
    [IO.File]::WriteAllText((Get-MachinePowerShell7Path), '')
    $state.ProbeExitCode = 1
    $state.MsiExitCode = 3010
    Check (Invoke-QueueWithMachinePowerShell7) 'An ineligible runtime should be replaced and checked.'
    Check ($state.WorkerRuns -eq 1 -and $state.MsiRuns -eq 1 -and $state.Downloads -eq 1) 'Expected exactly one native MSI followed by the worker.'
    Check (($state.Messages -join ' ') -match '3010; restart required: True') 'A required restart must be logged.'
    Check (@(Get-ChildItem -LiteralPath $BaseDir -Filter 'PowerShell7-*').Count -eq 0) 'Installer staging must be cleaned up.'
}

Case 'Hash mismatch blocks MSI execution and persists a delayed retry' {
    $state.BadHash = $true
    Check (-not (Invoke-QueueWithMachinePowerShell7)) 'Bad hash must fall back without launching the WinGet worker.'
    Check ($state.Downloads -eq 1 -and $state.MsiRuns -eq 0) 'An unverified MSI must not be executed.'
    Check (($state.Messages -join ' ') -match 'SHA-256 does not match') 'A hash mismatch must be logged.'
    Check ((Get-WingetRetryTime) -gt [DateTimeOffset]::UtcNow) 'Bootstrap failure must schedule a delayed retry.'
    Check (-not (Invoke-QueueWithMachinePowerShell7)) 'The worker must still fall back during the retry delay.'
    Check ($state.Downloads -eq 1 -and $state.WorkerRuns -eq 0) 'No download or WinGet worker is allowed before retry is due.'
}

Case 'Invalid Authenticode signature prevents installation even with a matching hash' {
    $state.SignatureStatus = 'NotTrusted'
    Check (-not (Invoke-QueueWithMachinePowerShell7)) 'An invalid signature must fall back without launching the WinGet worker.'
    Check ($state.Downloads -eq 1 -and $state.MsiRuns -eq 0 -and $state.WorkerRuns -eq 0) 'No unsigned payload may be executed.'
    Check (($state.Messages -join ' ') -match 'does not have a valid Microsoft Authenticode signature') 'A signature failure must be logged.'
}

Case 'Failed MSI records the native code and a due retry installs the missing runtime' {
    $state.MsiExitCode = 1603
    Check (-not (Invoke-QueueWithMachinePowerShell7)) 'A failing MSI must not launch the worker.'
    Check (($state.Messages -join ' ') -match 'MSI exited with code 1603') 'A failed MSI exit code must be logged.'
    Check ((Get-WingetRetryTime) -gt [DateTimeOffset]::UtcNow) 'MSI failure must schedule a delayed retry.'
    Check ($state.Downloads -eq 1 -and $state.MsiRuns -eq 1 -and $state.WorkerRuns -eq 0) 'The worker must not be launched following failed installation.'

    $pastRetry = @{ NotBeforeUtc = [DateTimeOffset]::UtcNow.AddMinutes(-1).ToString('o') } | ConvertTo-Json
    Write-TrustedText -Path $WingetRetryPath -Value $pastRetry
    $state.MsiExitCode = 0
    Check (Invoke-QueueWithMachinePowerShell7) 'With retry due, the missing runtime should be installed and used.'
    Check ($state.Downloads -eq 2 -and $state.MsiRuns -eq 2 -and $state.WorkerRuns -eq 1) 'Expected successful MSI retry and one worker launch.'
}

Case 'A non-SYSTEM invocation never downloads or starts an installer' {
    $state.IsSystem = $false
    Check (-not (Invoke-QueueWithMachinePowerShell7)) 'Bootstrap must not run outside LocalSystem.'
    Check ($state.Downloads -eq 0 -and $state.MsiRuns -eq 0 -and $state.WorkerRuns -eq 0) 'A non-SYSTEM invocation cannot download or run the MSI.'
}

Case 'An unsuccessful child run is exposed without a duplicate fallback' {
    [IO.File]::WriteAllText((Get-MachinePowerShell7Path), '')
    $state.WorkerExitCode = 1
    $message = $null
    try { Invoke-QueueWithMachinePowerShell7 | Out-Null }
    catch { $message = $_.Exception.Message }
    Check ($message -like 'PowerShell 7 queue worker failed*') 'A child failure must not trigger a duplicate fallback run.'
}
