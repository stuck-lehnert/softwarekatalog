# No Pester dependency. Runs with Windows PowerShell 5.1 and PowerShell 7.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$sourcePath = Join-Path (Split-Path $PSScriptRoot -Parent) 'setup.ps1'
. ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path (Split-Path $sourcePath -Parent) 'modules/ArtCraft.Catalog.ps1'), [Text.Encoding]::UTF8)))
. ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path (Split-Path $sourcePath -Parent) 'modules/ArtCraft.Provider.ps1'), [Text.Encoding]::UTF8)))
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($sourcePath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw ($parseErrors | Out-String) }
# Load only function definitions, never setup configuration or its entry point.
foreach ($statement in $ast.EndBlock.Statements) {
    if ($statement -is [Management.Automation.Language.FunctionDefinitionAst]) {
        . ([scriptblock]::Create($statement.Extent.Text))
    }
}
. (Join-Path $PSScriptRoot 'helpers/PortableFileSystem.ps1')
. (Join-Path $PSScriptRoot 'helpers/WinGetPackageFixture.ps1')
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'modules/WinGet.Trust.ps1')
$realMsiEvidence = ${function:Get-MsiRegistrationEvidence}

$script:passed = 0
$script:tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('scope-tests-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $script:tempRoot | Out-Null
$originalSystemRoot = $env:SystemRoot
$env:SystemRoot = 'C:\Windows'

function Assert($Condition, [string]$Message = 'Assertion failed') {
    if (-not $Condition) { throw $Message }
}
function Assert-Throws([scriptblock]$Body, [string]$Pattern) {
    try { & $Body } catch {
        if ($_.Exception.Message -notmatch $Pattern) { throw }
        return
    }
    throw "Expected exception matching '$Pattern'."
}
function Assert-EmptyRepairJournal {
    $raw = Get-Content -LiteralPath $script:ScopeRepairPath -Raw
    Assert ($raw.TrimStart().StartsWith('[')) 'Repair journal must remain a JSON array'
    $parsed = $raw | ConvertFrom-Json
    Assert (@($parsed).Count -eq 0) 'Repair journal must contain no pending intents'
}
function Test([string]$Name, [scriptblock]$Body) {
    $script:events = @()
    $script:diagnosticLog = @()
    $script:registrations = @()
    $script:machineInstalled = $false
    $script:installCode = 0
    $script:exportCode = 0
    $script:retainRegistration = $false
    $script:operationHistory = @()
    $script:ScopeRepairFailures = @()
    $script:MsiInspectionFailures = @()
    $script:BaseDir = Join-Path $script:tempRoot ([Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:BaseDir | Out-Null
    $script:ScopeRepairPath = Join-Path $script:BaseDir 'Scope-Repairs.json'
    $script:InstalledPackagesPath = Join-Path $script:BaseDir 'Installed-Packages.json'
    $script:WingetSourceName = 'winget'
    $script:catalog = @([pscustomobject]@{ PackageId = 'ArtCraft.GridCraft'; Alias = 'grid'; DisplayName = 'Custom catalog label' })
    try { & $Body }
    catch {
        Write-Output "FAIL $Name"
        Write-Output $_.ScriptStackTrace
        Write-Output "Events: $($script:events -join '; ')"
        $script:diagnosticLog | Select-Object -Last 15 | Write-Output
        throw
    }
    $script:passed++
    Write-Output "PASS $Name"
}
function New-Registration([string]$Location = 'C:\Windows\System32\config\systemprofile\AppData\Local\Programs\ArtCraft\GridCraft', [string]$Name = 'GridCraft') {
    [pscustomobject]@{
        ProductCode = '{EA4ACB4A-7AB6-43B8-9F85-944EBBFBE7A1}'
        DisplayName = $Name; InstallLocation = $Location; DisplayIcon = ''
        WindowsInstaller = $true; Scope = 'user'; RegistryView = 'Registry64'
    }
}
function Write-Log { param($Message, $Level) $script:diagnosticLog += [string]$Message }
function Test-SoftwareCatalogPolicyEnabled { return $true }
function Test-RunningAsLocalSystem { return $true }
function Get-AppCatalogObjects { $script:catalog }
function Get-RegisteredApplications { $script:registrations }
function Get-MsiRegistrationEvidence {
    param($Registration)
    [pscustomobject]@{
        UpgradeCode = '{5511327B-F305-41BE-92D0-EB84944E7C4D}'
        ExecutablePaths = @('C:\Windows\System32\config\systemprofile\AppData\Local\Programs\ArtCraft\GridCraft\gridcraft.exe')
    }
}
function Test-WingetMachineInstallation { return $script:machineInstalled }
function Test-ArtCraftManagedPackage { return $false }
function Get-WingetInstalledPackages {
    param($PackageId)
    if ($script:registrations.Count -and $PackageId) {
        [Softwarekatalog.Tests.InstalledCatalogPackage]::new($PackageId, @($script:registrations.ProductCode | Select-Object -Unique))
    }
}
function Complete-QueueItem {
    param($Id, $State, $ExitCode, $Message)
    $script:operationHistory += [pscustomobject]@{ State = $State; ExitCode = $ExitCode; Message = $Message }
}
function New-QueueItem { [pscustomobject]@{ Id = 'repair'; CreatedAt = 'now'; StartedAt = '' } }
function Get-QueueItemPath { 'repair.json' }
function Write-QueueItemFile {}
function Update-QueueItemProgress {}
$script:QueueRunningDir = ''
$realInstall = ${function:Invoke-WingetInstall}
$realMachineTest = [scriptblock]::Create(($ast.EndBlock.Statements | Where-Object {
    $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'Test-WingetMachineInstallation'
}).Body.Extent.Text.TrimStart('{').TrimEnd('}'))
function Invoke-WingetInstall {
    param($PackageId, $Version)
    Assert ($Version -eq '1.0') 'Reinstall must use the exported source version'
    $script:events += 'machine-install'
    $script:machineInstalled = $script:installCode -in @(0, 3010)
    return $script:installCode
}
function Invoke-WingetTargetUninstall {
    param($Target, $PackageId)
    Assert (Test-Path -LiteralPath $script:ScopeRepairPath) 'Journal must precede uninstall'
    $script:events += "uninstall $PackageId $($Target.Registration.Scope) $($Target.Registration.ProductCode)"
    if (-not $script:retainRegistration) { $script:registrations = @() }
    return 0
}

$null = New-Module -Name Microsoft.WinGet.Client {
    function Find-WinGetPackage {
        [CmdletBinding()]param($Id, $MatchOption, $Source)
        if ($MatchOption -ne 'Equals' -or $Source -ne 'winget') { throw 'Incorrect source lookup' }
        [pscustomobject]@{ Id = $Id; AvailableVersions = @('1.0') }
    }
    function Export-WinGetPackage {
        [CmdletBinding(SupportsShouldProcess)]
        param($Id, $MatchOption, $Source, $Version, $Scope, $DownloadDirectory, [switch]$SkipDependencies)
        if ($MatchOption -ne 'Equals' -or $Source -ne 'winget' -or $Version -ne '1.0' -or $Scope -ne 'System') { throw 'Incorrect export options' }
        & $driver.Export $Id $DownloadDirectory
    }
    function Install-WinGetPackage {
        [CmdletBinding(SupportsShouldProcess)]
        param($Id, $Source, $MatchOption, $Scope, $Mode, $Version, $Custom)
        & $driver.Mutate 'Install' $PSBoundParameters
    }
    function Update-WinGetPackage {
        [CmdletBinding(SupportsShouldProcess)]
        param($Id, $Source, $MatchOption, $Scope, $Mode, $Custom)
        & $driver.Mutate 'Update' $PSBoundParameters
    }
} | Import-Module

function New-OperationResult([int]$Code) {
    [pscustomobject]@{
        Status = if ($Code -in @(0, 3010)) { 'Ok' } else { 'Error' }
        InstallerErrorCode = $Code; ExtendedErrorCode = $null; RebootRequired = $Code -eq 3010
    } | Add-Member ScriptMethod Succeeded { $this.Status -eq 'Ok' } -PassThru
}
$driver = @{
    Export = {
        param($Id, $Directory)
        $script:events += "export $Id"
        if ($script:exportCode -eq 0) { Set-Content -LiteralPath (Join-Path $Directory 'installer.msi') -Value 'fixture' }
        New-OperationResult $script:exportCode
    }
    Mutate = {
        param($Operation, $Parameters)
        Assert ($Parameters.Scope -eq 'System' -and $Parameters.Mode -eq 'Silent' -and
            $Parameters.MatchOption -eq 'Equals' -and $Parameters.Source -eq 'winget')
        $script:events += "$Operation $($Parameters.Id) $($Parameters['Custom'])".TrimEnd()
        New-OperationResult $script:installCode
    }
}
$fixtureModule = Get-Module Microsoft.WinGet.Client
& $fixtureModule { param($Driver) $script:driver = $Driver } $driver

try {
    Test 'Native MSI declarations compile and use context-aware APIs' {
        $nativeSource = @($ast.FindAll({
            param($node)
            $node -is [Management.Automation.Language.StringConstantExpressionAst] -and
                $node.Value -match 'public static class NativeMsi'
        }, $true))[0].Value
        if (-not ('Softwarekatalog.NativeMsi' -as [type])) { Add-Type -TypeDefinition $nativeSource }
        Assert ([Softwarekatalog.NativeMsi].GetMethod('MsiGetProductInfoEx').GetParameters().Count -eq 6)
        Assert ([Softwarekatalog.NativeMsi].GetMethod('MsiGetComponentPathEx').GetParameters().Count -eq 6)
        Assert ([Softwarekatalog.NativeMsi].GetMethod('GetProductInfo').GetParameters().Count -eq 5) 'PS boundary must not accept a nullable string SID'
        Assert ([Softwarekatalog.NativeMsi].GetMethod('GetComponentPath').GetParameters().Count -eq 5)
        Assert ($nativeSource -match 'MsiGetProductInfoEx\(product, null, context') 'Native NULL must be supplied inside C#'
        Assert ($nativeSource -match 'MsiGetComponentPathEx\(product, component, null, context')
        $inventory = ($ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'Get-RegisteredApplications' }).Extent.Text
        Assert ($inventory.Contains('Registry64') -and $inventory.Contains('Registry32'))
        Assert ($inventory.Contains('S-1-5-18\'))
    }
    Test 'SYSTEM classic MSI lookup rejects ambiguous registrations including unnamed copies' {
        $machine = New-Registration
        $machine.Scope = 'machine'
        $user = New-Registration
        $user.DisplayName = ''
        Assert (Test-MsiClassicLookupSafe -Registration $machine -Registrations @($machine))
        Assert (Test-MsiClassicLookupSafe -Registration $user -Registrations @($user))
        Assert (-not (Test-MsiClassicLookupSafe -Registration $machine -Registrations @($machine, $user)))
        Assert (-not (Test-MsiClassicLookupSafe -Registration $user -Registrations @($machine, $user)))
        Assert (-not (Test-MsiClassicLookupSafe -Registration $machine -Registrations @()))
        Assert (-not (Test-MsiClassicLookupSafe -Registration $machine -Registrations @($user)))
        $machine.WindowsInstaller = $false
        Assert (-not (Test-MsiClassicLookupSafe -Registration $machine -Registrations @($machine)))
        $inventory = ($ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'Get-RegisteredApplications' }).Extent.Text
        Assert ($inventory.Contains('$IncludeUnnamed'))
    }
    Test 'Native MSI failures remain visible with scope and Windows error diagnostics' {
        $script:diagnostics = @()
        function Write-Log { param($Message, $Level) $script:diagnostics += [string]$Message }
        foreach ($scope in @('machine', 'user')) {
            $registration = New-Registration
            $registration.ProductCode = '{' + [Guid]::NewGuid().ToString() + '}'
            $registration.Scope = $scope
            $evidence = & $realMsiEvidence -Registration $registration
            Assert ($null -eq $evidence) 'An unknown product must not supply executable evidence'
            Assert ($script:MsiInspectionFailures -contains $registration.ProductCode)
            $message = $script:diagnostics[-1]
            Assert ($message -match "scope='$scope'")
            if ($env:OS -eq 'Windows_NT') {
                # Exercise the real read-only API even in ordinary unit jobs.
                # A true NULL SID yields UNKNOWN_PRODUCT, not INVALID_PARAMETER.
                Assert ($message -match 'Win32=1605') $message
                Assert ($message -notmatch 'Win32=87\b') $message
            }
        }
    }
    Test 'AppData detection is case-insensitive, boundary-safe and includes WOW64' {
        foreach ($path in @(
            'C:\Windows\System32\config\systemprofile\AppData\Local\Programs\app',
            'c:\WINDOWS\syswow64\CONFIG\systemprofile\APPDATA\Roaming\app',
            '"C:\Windows\System32\config\systemprofile\AppData\Local\app.exe",0'
        )) { Assert (Test-SystemProfileAppDataPath $path) $path }
        foreach ($path in @('', 'C:\Users\Alice\AppData\Local\app', 'C:\Program Files\app',
            'C:\Windows\System32\config\systemprofile\AppDataOther\app',
            'C:\Windows\System32\config\systemprofile\AppData\..\other')) {
            Assert (-not (Test-SystemProfileAppDataPath $path)) $path
        }
    }
    Test 'MSI executable evidence detects WiX packages without ARP InstallLocation' {
        $reg = New-Registration -Location ''
        Assert (@(Get-SystemProfileApplications -Registrations @($reg)).Count -eq 1)
        function Get-MsiRegistrationEvidence { [pscustomobject]@{ UpgradeCode = ''; ExecutablePaths = @() } }
        Assert (@(Get-SystemProfileApplications -Registrations @($reg)).Count -eq 0)
    }
    Test 'Cached icons and ordinary user data are not mistaken for program payloads' {
        $reg = New-Registration -Location 'C:\Program Files\ArtCraft\GridCraft'
        $reg.DisplayIcon = 'C:\Windows\System32\config\systemprofile\AppData\Local\icons\app.ico'
        Assert (@(Get-SystemProfileApplications -Registrations @($reg)).Count -eq 0)
        $reg.InstallLocation = ''
        $reg.WindowsInstaller = $false
        Assert (@(Get-SystemProfileApplications -Registrations @($reg)).Count -eq 0)
        $reg.DisplayIcon = '"C:\Windows\System32\config\systemprofile\AppData\Local\app\app.exe",0'
        Assert (@(Get-SystemProfileApplications -Registrations @($reg)).Count -eq 1)
    }
    Test 'GridCraft MSI identity maps even without winget correlation or matching catalog display name' {
        $reg = New-Registration
        $candidate = @(Get-SystemProfileApplications -Registrations @($reg))[0]
        $app = Find-SystemProfileCatalogApp $candidate $script:catalog @($reg)
        Assert ($app.PackageId -eq 'ArtCraft.GridCraft')
        Assert (@(Find-SystemProfileCatalogApp $candidate @() @($reg)).Count -eq 0) 'Policy required'
    }
    Test 'PDFCraft shares explicit MSI scope handling and stable verified identity' {
        $script:catalog = @([pscustomobject]@{ PackageId = 'ArtCraft.PdfCraft'; Alias = 'pdf'; DisplayName = 'Custom PDF label' })
        $reg = New-Registration -Name PdfCraft
        $candidate = [pscustomobject]@{ Registration = $reg; MsiEvidence = [pscustomobject]@{ UpgradeCode = '{EA00C367-7270-4C50-9D8B-A7A5C88AD27F}' } }
        Assert ((Find-SystemProfileCatalogApp $candidate $script:catalog @($reg)).PackageId -eq 'ArtCraft.PdfCraft')
    }
    Test 'Generic package requires exact installed ID and unique product registration' {
        $reg = New-Registration -Name 'Some app'
        $reg.WindowsInstaller = $false
        $script:catalog = @([pscustomobject]@{ PackageId = 'Vendor.App'; Alias = 'a'; DisplayName = 'Different' })
        $package = [Softwarekatalog.Tests.InstalledCatalogPackage]::new('Vendor.App', @($reg.ProductCode))
        $candidate = [pscustomobject]@{ Registration = $reg; MsiEvidence = $null }
        Assert ((Find-SystemProfileCatalogApp $candidate $script:catalog @($reg) @($package)).PackageId -eq 'Vendor.App')
        $duplicate = New-Registration
        $duplicate.Scope = 'machine'
        Assert (@(Find-SystemProfileCatalogApp $candidate $script:catalog @($reg, $duplicate) @($package)).Count -eq 0)
        $package = [Softwarekatalog.Tests.InstalledCatalogPackage]::new('Vendor.App.Other', @($reg.ProductCode))
        Assert (@(Find-SystemProfileCatalogApp $candidate $script:catalog @($reg) @($package)).Count -eq 0) 'Reject ID prefixes'
    }
    Test 'Migration downloads, journals, uninstalls exact user product, installs and verifies' {
        $script:registrations = @(New-Registration)
        Invoke-SystemProfileRepairs
        Assert ($script:events[0] -match '^export ArtCraft.GridCraft$')
        Assert ($script:events[1] -match '^uninstall ArtCraft.GridCraft user \{')
        Assert ($script:events[2] -eq 'machine-install')
        Assert-EmptyRepairJournal
        Assert ($script:ScopeRepairFailures.Count -eq 0)
        $script:events = @()
        Invoke-SystemProfileRepairs
        Assert ($script:events.Count -eq 0) 'Second pass must be idempotent'
    }
    Test 'Mislocated machine registration is repaired too, not only per-user registrations' {
        $reg = New-Registration
        $reg.Scope = 'machine'
        $script:registrations = @($reg)
        Invoke-SystemProfileRepairs
        Assert ($script:events[1] -match '^uninstall ArtCraft.GridCraft machine \{')
        Assert ($script:events[2] -eq 'machine-install')
        Assert ($script:ScopeRepairFailures.Count -eq 0)
    }
    Test 'No machine installer/network failure retains original installation' {
        $script:registrations = @(New-Registration)
        $script:exportCode = 1
        Invoke-SystemProfileRepairs
        Assert ($script:registrations.Count -eq 1)
        Assert (-not (Test-Path $script:ScopeRepairPath))
        Assert ($script:ScopeRepairFailures -contains 'ArtCraft.GridCraft')
    }
    Test 'Failed reinstall persists intent and resumes even with old registration gone' {
        $script:registrations = @(New-Registration)
        $script:installCode = 42
        Invoke-SystemProfileRepairs
        Assert ($script:registrations.Count -eq 0)
        Assert (@(Get-Content $script:ScopeRepairPath -Raw | ConvertFrom-Json).Count -eq 1)
        Assert ($script:ScopeRepairFailures -contains 'ArtCraft.GridCraft')
        $script:installCode = 0
        $script:events = @()
        Invoke-SystemProfileRepairs
        Assert ($script:events.Count -eq 2) 'Resume: download and install, no second uninstall'
        Assert-EmptyRepairJournal
    }
    Test 'Retained uninstall registration blocks reinstall and leaves repair intent' {
        $script:registrations = @(New-Registration)
        $script:retainRegistration = $true
        Invoke-SystemProfileRepairs
        Assert (-not $script:machineInstalled)
        Assert ($script:ScopeRepairFailures.Count -eq 1)
        Assert (Test-Path $script:ScopeRepairPath)
    }
    Test 'Existing valid machine copy is kept when removing a stray SYSTEM-user copy' {
        $script:registrations = @(New-Registration)
        $script:machineInstalled = $true
        Invoke-SystemProfileRepairs
        Assert ($script:events.Count -eq 2) 'Only preflight and old-user uninstall, no machine reinstall'
        Assert ($script:machineInstalled)
        Assert ($script:ScopeRepairFailures.Count -eq 0)
    }
    Test 'Pending intent cannot reinstall packages removed from policy' {
        Write-ScopeRepairJournal @([pscustomobject]@{ PackageId = 'Removed.App' })
        Invoke-SystemProfileRepairs
        Assert ($script:events.Count -eq 0)
        Assert ((Get-Content $script:ScopeRepairPath -Raw) -match 'Removed.App')
    }
    Test 'Unknown SYSTEM-profile programs are reported but never removed' {
        $script:registrations = @(New-Registration)
        function Get-MsiRegistrationEvidence { return $null }
        function Invoke-WingetQuery { [pscustomobject]@{ ExitCode = 0; Output = 'Unlisted.App' } }
        Invoke-SystemProfileRepairs
        Assert ($script:registrations.Count -eq 1)
        Assert (-not (Test-Path $script:ScopeRepairPath))
    }
    Test 'Policy disabled and non-SYSTEM execution cannot mutate installations' {
        function Test-RunningAsLocalSystem { return $false }
        Assert-Throws { Invoke-SystemProfileRepairs } 'LocalSystem'
        function Test-SoftwareCatalogPolicyEnabled { return $false }
        Invoke-SystemProfileRepairs
        Assert ($script:events.Count -eq 0)
    }
    Test 'Corrupt journal fails closed' {
        Set-Content $script:ScopeRepairPath -Value '{ broken json'
        Assert-Throws { Invoke-SystemProfileRepairs } '.'
        Assert ($script:events.Count -eq 0)
    }
    Test 'Journal loading tolerates Windows PowerShell 5.1 non-enumerating JSON arrays' {
        function ConvertFrom-Json {
            param([Parameter(ValueFromPipeline)]$InputObject)
            process {
                $value = Microsoft.PowerShell.Utility\ConvertFrom-Json -InputObject $InputObject
                Write-Output -NoEnumerate @($value)
            }
        }
        Write-ScopeRepairJournal -Entries @()
        Invoke-SystemProfileRepairs
        Assert ($script:events.Count -eq 0)
        Add-ScopeRepairIntent -PackageId 'Removed.App'
        Add-ScopeRepairIntent -PackageId 'Other.RemovedApp'
        Invoke-SystemProfileRepairs
        Assert ($script:events.Count -eq 0)
        $journalText = Get-Content $script:ScopeRepairPath -Raw
        Assert ($journalText -match 'Removed.App' -and $journalText -match 'Other.RemovedApp')
    }
    Test 'Repair records installation success and restart in job history' {
        $script:registrations = @(New-Registration)
        $script:installCode = 3010
        Invoke-SystemProfileRepairs
        Assert ($script:operationHistory.Count -eq 1)
        Assert ($script:operationHistory[0].State -eq 'Succeeded')
        Assert ($script:operationHistory[0].ExitCode -eq 3010)
        Assert ($script:operationHistory[0].Message -match 'Neustart erforderlich')
        Assert-EmptyRepairJournal
    }
    Test 'Uninstall refuses user-only, SYSTEM-profile and ambiguous registrations' {
        $reg = New-Registration
        $script:registrations = @($reg)
        Assert-Throws { Get-WingetUninstallTarget ArtCraft.GridCraft } 'not a verified machine'
        $reg.Scope = 'machine'
        Assert-Throws { Get-WingetUninstallTarget ArtCraft.GridCraft } 'not a verified machine'
        $reg.InstallLocation = ''
        Assert-Throws { Get-WingetUninstallTarget ArtCraft.GridCraft } 'not a verified machine'
        $reg.InstallLocation = 'C:\Program Files\GridCraft'
        Assert ((Get-WingetUninstallTarget ArtCraft.GridCraft).Registration -eq $reg)
        $script:registrations += New-Registration
        Assert-Throws { Get-WingetUninstallTarget ArtCraft.GridCraft } 'No unique uninstall registration'
    }
    Test 'Install uses exact silent system options and adds ALLUSERS only for known MSI profiles' {
        foreach ($id in @('ArtCraft.GridCraft', 'ArtCraft.PdfCraft', 'Vendor.Other')) {
            Assert ((& $realInstall -PackageId $id) -eq 0)
        }
        Assert (($script:events -join '; ') -eq 'Install ArtCraft.GridCraft ALLUSERS=1; Install ArtCraft.PdfCraft ALLUSERS=1; Install Vendor.Other')
    }
    Test 'Reported success without a verified machine registration is journaled' {
        Assert-Throws { Assert-WingetMachineInstallation ArtCraft.GridCraft 3010 } 'could not be verified.*Neustart erforderlich'
        Assert ($script:ScopeRepairFailures -contains 'ArtCraft.GridCraft')
        Assert (Test-Path $script:ScopeRepairPath)
    }
    Test 'Machine verification requires both the machine registration and the known MSI payload' {
        $reg = New-Registration
        $reg.Scope = 'machine'
        $script:registrations = @($reg)
        $previousProgramW6432 = $env:ProgramW6432
        $previousProgramFiles = $env:ProgramFiles
        $previousProgramFilesX86 = ${env:ProgramFiles(x86)}
        try {
            $env:ProgramW6432 = $script:BaseDir
            $env:ProgramFiles = $script:BaseDir
            ${env:ProgramFiles(x86)} = $script:BaseDir
            $reg.InstallLocation = 'C:\Program Files\GridCraft'
            Assert (-not (& $realMachineTest -PackageId ArtCraft.GridCraft))

            $directory = New-Item -Path (Join-Path $script:BaseDir 'ArtCraft\GridCraft') -ItemType Directory -Force
            $null = New-Item -Path (Join-Path $directory.FullName 'gridcraft.exe') -ItemType File
            Assert (& $realMachineTest -PackageId ArtCraft.GridCraft)

            $reg.InstallLocation = 'C:\Windows\System32\config\systemprofile\AppData\Local\GridCraft'
            Assert (-not (& $realMachineTest -PackageId ArtCraft.GridCraft))
        }
        finally {
            $env:ProgramW6432 = $previousProgramW6432
            $env:ProgramFiles = $previousProgramFiles
            ${env:ProgramFiles(x86)} = $previousProgramFilesX86
        }
    }
    Test 'WinGet updates only verified machine IDs with individual exact calls' {
        $script:machineInstalled = $true
        function Get-WingetInstalledPackages {
            foreach ($id in @('ArtCraft.GridCraft', 'ArtCraft.PdfCraft', 'User.Only')) {
                [pscustomobject]@{ Id = $id; IsUpdateAvailable = $true }
            }
        }
        $script:installCode = 3010
        $result = Invoke-WingetUpgradeAll -MachinePackageIds @('ArtCraft.GridCraft', 'ArtCraft.PdfCraft')
        Assert ($result.ExitCode -eq 0 -and $result.RebootRequired)
        Assert (($script:events -join '; ') -eq 'Update ArtCraft.GridCraft ALLUSERS=1; Update ArtCraft.PdfCraft ALLUSERS=1')
    }
    Test 'Installed and required sets retain set semantics for zero, one and multiple values' {
        $set = Get-InstalledPackageIdSet
        Assert ($set -is [Collections.Generic.HashSet[string]])
        Assert (-not $set.Contains('ArtCraft.GridCraft'))
        Set-Content $script:InstalledPackagesPath -Value '{"InstalledPackageIds":["ArtCraft.GridCraft"]}'
        Assert ((Get-InstalledPackageIdSet).Contains('artcraft.gridcraft'))
        Set-Content $script:InstalledPackagesPath -Value '{"InstalledPackageIds":["ArtCraft.GridCraft","Vendor.Other"]}'
        $set = Get-InstalledPackageIdSet
        Assert ($set.Contains('artcraft.gridcraft'))
        Assert (-not $set.Contains('GridCraft'))
        function Get-RequiredAliases { 'grid' }
        Assert ((Get-RequiredAliasSet).Contains('GRID'))
    }
    Test 'Snapshot resolves installed metadata on the returned objects and excludes SYSTEM-user copies' {
        $idsByScope = [ordered]@{
            'Mozilla.Firefox.de' = 'machine'
            '7zip.7zip' = 'machine'
            'User.Only' = 'user'
        }
        $packages = foreach ($id in $idsByScope.Keys) {
            $reg = New-Registration -Name $id -Location 'C:\Program Files\Fixture'
            $reg.ProductCode = "$id registration"
            $reg.Scope = $idsByScope[$id]
            $reg.WindowsInstaller = $false
            $script:registrations += $reg
            [Softwarekatalog.Tests.InstalledCatalogPackage]::new($id, @($reg.ProductCode))
        }

        $ids = @(Update-WingetPackagesSnapshot -InstalledPackages $packages)
        $null = Update-InstalledPackagesSnapshot -WingetPackageIds $ids
        $snapshot = Get-Content -LiteralPath $script:InstalledPackagesPath -Raw | ConvertFrom-Json
        Assert $snapshot.WingetRefreshed
        Assert (($snapshot.InstalledPackageIds -join ',') -eq '7zip.7zip,Mozilla.Firefox.de')

        Assert-Throws { Get-WingetInstalledProductCodes -Package ([pscustomobject]@{ Id = 'Unknown.Shape' }) } 'Installed-product metadata unavailable'
    }
    Test 'Snapshot excludes failed migrations rather than calling SYSTEM-user copies installed' {
        $script:ScopeRepairFailures = @('ArtCraft.GridCraft')
        $reg = New-Registration -Location 'C:\Program Files\Fixture'
        $reg.Scope = 'machine'
        $script:registrations = @($reg)
        $packages = foreach ($id in @('ArtCraft.GridCraft', 'Vendor.Other')) {
            [Softwarekatalog.Tests.InstalledCatalogPackage]::new($id, @($reg.ProductCode))
        }
        $ids = @(Update-WingetPackagesSnapshot -InstalledPackages $packages)
        $null = Update-InstalledPackagesSnapshot -WingetPackageIds $ids
        $set = Get-InstalledPackageIdSet
        Assert ($set.Contains('Vendor.Other'))
        Assert (-not $set.Contains('ArtCraft.GridCraft'))
    }
    Test 'Failed repair bypasses the installed shortcut with a failure, not already installed' {
        $script:ScopeRepairFailures = @('ArtCraft.GridCraft')
        function Get-RequiredAliases { return @() }
        function Test-UserInstallsAllowed { return $true }
        function Test-ServerOperatingSystem { return $false } # OS boundary; authorization has its own suite.
        $item = [pscustomobject]@{ Action = 'Install'; Alias = 'grid'; Id = 'test' }
        Assert-Throws { Invoke-QueuedItem -Item $item -WingetPackageIds @() } 'repair.*failed'
        Assert ($script:events.Count -eq 0)
    }
    Test 'Worker repairs before snapshot/installed shortcut and deployment starts inventory without pending work' {
        $worker = ($ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'Invoke-ProcessQueueMode' }).Extent.Text
        Assert ($worker.IndexOf('Invoke-SystemProfileRepairs') -lt $worker.IndexOf('Update-InstalledPackagesSnapshot'))
        $service = ($ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'Install-Service' }).Extent.Text
        Assert ($service -match 'Start-QueueWorkerIfAvailable')
        Assert ($service -notmatch 'Test-QueueHasPendingWork')
    }
    Write-Output "$script:passed tests passed."
}
finally {
    $env:SystemRoot = $originalSystemRoot
    Remove-Item -LiteralPath $script:tempRoot -Recurse -Force
}
