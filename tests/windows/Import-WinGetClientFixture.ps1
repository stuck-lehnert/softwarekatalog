param([string]$Root)

. (Join-Path (Split-Path $PSScriptRoot -Parent) 'helpers/WinGetPackageFixture.ps1')

# Simulate only the WinGet service boundary. The fixture still installs and
# removes a real MSI, and production code reads its actual ARP registration.
New-Module -Name Microsoft.WinGet.Client -ArgumentList $Root -ScriptBlock {
    param([string]$FixtureRoot)

    $script:adapter = Join-Path $FixtureRoot 'winget-fixture.exe'
    $script:config = Get-Content -LiteralPath (Join-Path $FixtureRoot 'fixture-config.json') -Raw | ConvertFrom-Json

    function New-FixtureOperationResult([int]$ExitCode) {
        $result = [pscustomobject]@{
            Status = if ($ExitCode -in @(0, 1641, 3010)) { 'Ok' } else { 'Error' }
            InstallerErrorCode = $ExitCode
            UninstallerErrorCode = $ExitCode
            ExtendedErrorCode = $null
            RebootRequired = $ExitCode -in @(1641, 3010)
        }
        $result | Add-Member ScriptMethod Succeeded { $this.Status -eq 'Ok' } -PassThru
    }

    function Get-WinGetPackage {
        [CmdletBinding()]
        param($Id, $Name, $Source, $MatchOption)

        $arguments = @('list', '--source', $Source)
        if ($Id) { $arguments += @('--id', $Id) }
        if ($Name) { $arguments += @('--name', $Name) }
        if ($Id -and $Id -ne $script:config.PackageId) { return }
        & $script:adapter @arguments | Out-Null
        if ($LASTEXITCODE -eq -1978335212) { return }
        if ($LASTEXITCODE -ne 0) { throw "Fixture inventory failed: $LASTEXITCODE" }

        [Softwarekatalog.Tests.InstalledCatalogPackage]::new($script:config.PackageId, @($script:config.ProductCode))
    }

    function Find-WinGetPackage {
        [CmdletBinding()]
        param($Id, $Source, $MatchOption)

        if ($Id -eq $script:config.PackageId -and $MatchOption -eq 'Equals' -and $Source -eq 'winget') {
            [pscustomobject]@{ Id = $Id; AvailableVersions = @('1.0.0') }
        }
    }

    function Export-WinGetPackage {
        [CmdletBinding(SupportsShouldProcess)]
        param($Id, $Source, $MatchOption, $Version, $Scope, $DownloadDirectory, [switch]$SkipDependencies)

        if ($Scope -ne 'System' -or $MatchOption -ne 'Equals' -or $Version -ne '1.0.0') { throw 'Incorrect fixture export options.' }
        & $script:adapter download --id $Id --source $Source --scope machine --download-directory $DownloadDirectory | Out-Null
        New-FixtureOperationResult $LASTEXITCODE
    }

    function Install-WinGetPackage {
        [CmdletBinding(SupportsShouldProcess)]
        param($Id, $Source, $MatchOption, $Version, $Scope, $Mode, $Custom)

        if ($Scope -ne 'System' -or $Mode -ne 'Silent' -or $MatchOption -ne 'Equals') { throw 'Incorrect fixture install options.' }
        & $script:adapter install --id $Id --source $Source --scope machine --silent | Out-Null
        New-FixtureOperationResult $LASTEXITCODE
    }

    function Uninstall-WinGetPackage {
        [CmdletBinding(SupportsShouldProcess)]
        param($PSCatalogPackage, $Mode)

        if ($PSCatalogPackage.Id -ne $script:config.PackageId -or $Mode -ne 'Silent') { throw 'Incorrect fixture uninstall options.' }
        $scope = if (Test-Path -LiteralPath (Join-Path $script:config.LegacyDir 'fixture.exe')) { 'user' } else { 'machine' }
        & $script:adapter uninstall --id $PSCatalogPackage.Id --source winget --scope $scope --product-code $script:config.ProductCode | Out-Null
        New-FixtureOperationResult $LASTEXITCODE
    }

    Export-ModuleMember -Function '*-WinGetPackage'
} | Import-Module -ErrorAction Stop
