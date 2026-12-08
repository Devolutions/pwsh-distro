#Requires -Version 5.1
[CmdletBinding()]
param(
  [Parameter(Mandatory)] [string] $MsiPath,
  [Parameter(Mandatory)] [string] $PreviousMsiPath,
  [Parameter(Mandatory)] [ValidateSet('x64', 'arm64')] [string] $Architecture,
  [Parameter(Mandatory)] [string] $PackageVersion,
  [string] $OppositeMsiPath,
  [switch] $RequireSignature,
  [switch] $WindowsSandbox
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

# This test replaces installed PowerShell. Keep it confined to verified disposable environments and Windows PowerShell.
$DisposableRunner = $Env:GITHUB_ACTIONS -eq 'true' -and $Env:RUNNER_ENVIRONMENT -eq 'github-hosted'
$VerifiedSandbox = $false
if ($WindowsSandbox -and $PSVersionTable.PSEdition -eq 'Desktop') {
  $VerifiedSandbox = [Environment]::UserName -eq 'WDAGUtilityAccount' -and
    (Get-Item -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control').GetValue('ContainerType') -eq 4
}
if ($PSVersionTable.PSEdition -ne 'Desktop' -or (-not $DisposableRunner -and -not $VerifiedSandbox)) {
  throw 'Microsoft MSI installation tests require Windows PowerShell on a disposable GitHub-hosted runner or verified Windows Sandbox (-WindowsSandbox).'
}
$Msi = (Resolve-Path -LiteralPath $MsiPath).Path
$PreviousMsi = (Resolve-Path -LiteralPath $PreviousMsiPath).Path
$Version = [version] $PackageVersion
$InstallRoot = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) "PowerShell\$($Version.Major)"
$DevolutionsRoot = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) "Devolutions\PowerShell\$($Version.Major)"
$Codes = @{
  x64 = '{31AB5147-9A97-4452-8443-D9709F0516E1}'
  arm64 = '{1D00683B-0F84-4DB8-A64F-2F98AD42FE06}'
}
$RegistryPath = "HKLM:\Software\Microsoft\PowerShellCore\InstalledVersions\$($Codes[$Architecture].Trim('{}'))"
$ManifestProviderPath = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WINEVT\Publishers\{F90714A8-5509-434A-BF6D-B1624C8A19A2}'
$TempRoot = if ($Env:RUNNER_TEMP) { $Env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }
$LogRoot = Join-Path $TempRoot "microsoft-msi-tests-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $LogRoot | Out-Null
$Installer = New-Object -ComObject WindowsInstaller.Installer

function Invoke-Msi {
  param([string] $Action, [string] $Path, [int] $ExpectedExitCode = 0, [switch] $ArchitectureBlock, [string] $ExtraArguments)

  $Log = Join-Path $LogRoot "$([guid]::NewGuid().ToString('N')).log"
  $Process = Start-Process msiexec.exe -ArgumentList "$Action `"$Path`" /qn /norestart /l*v `"$Log`" $ExtraArguments" -Wait -PassThru
  Write-Host "msiexec $Action $Path exited with $($Process.ExitCode). Log: $Log"
  if ($Process.ExitCode -notin @($ExpectedExitCode, $(if ($ExpectedExitCode -eq 0) { 3010 } else { $ExpectedExitCode }))) {
    Select-String -LiteralPath $Log -SimpleMatch 'Return value 3' -Context 12,0 |
      Select-Object -First 2 | ForEach-Object { $_.Context.PreContext; $_.Line } | Write-Host
    Get-Content -LiteralPath $Log -Tail 60 | Write-Host
    throw "msiexec returned $($Process.ExitCode), expected $ExpectedExitCode. Log: $Log"
  }
  if ($ArchitectureBlock -and -not (Select-String -LiteralPath $Log -SimpleMatch 'Uninstall the other architecture of Microsoft PowerShell' -Quiet)) {
    throw "Expected the Microsoft cross-architecture guard in $Log."
  }
}

function Get-MsiUpgradeCode {
  param([string] $Path)

  $Database = $null
  $View = $null
  $Record = $null
  try {
    $Database = $Installer.OpenDatabase($Path, 0)
    $View = $Database.OpenView("SELECT Value FROM Property WHERE Property='UpgradeCode'")
    $null = $View.Execute()
    $Record = $View.Fetch()
    if (-not $Record) {
      throw "UpgradeCode not found in $Path."
    }
    return $Record.StringData(1)
  } finally {
    if ($null -ne $Record) { [void] [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($Record) }
    if ($null -ne $View) {
      $null = $View.Close()
      [void] [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($View)
    }
    if ($null -ne $Database) { [void] [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($Database) }
  }
}

function Assert-Installed {
  param([string] $ExpectedRoot = $InstallRoot)

  $Exe = Join-Path $ExpectedRoot 'pwsh.exe'
  $Actual = & $Exe -NoLogo -NoProfile -NonInteractive -Command '$PSVersionTable.PSVersion.ToString()'
  if ($LASTEXITCODE -ne 0 -or $Actual -cne "$($Version.Major).$($Version.Minor).$($Version.Build)") {
    throw "Microsoft PowerShell did not run at the expected MSI location: $ExpectedRoot."
  }
  $RegisteredPath = (Get-ItemProperty -LiteralPath $RegistryPath -Name InstallLocation).InstallLocation
  if ($RegisteredPath.TrimEnd('\') -ine $ExpectedRoot) {
    throw 'Windows Terminal PowerShell discovery does not point to the installed Microsoft payload.'
  }
  foreach ($Name in 'pwsh.exe', 'pwsh.dll', 'System.Management.Automation.dll') {
    $Signature = Get-AuthenticodeSignature -LiteralPath (Join-Path $ExpectedRoot $Name)
    if ($Signature.Status -ne 'Valid' -or $Signature.SignerCertificate.Subject -notmatch '(?:^|,\s*)O=Microsoft Corporation(?:,|$)') {
      throw "Installed $Name no longer has a valid Microsoft signature."
    }
  }
}

function Assert-ManifestRegistration {
  param([bool] $Expected)

  $Registered = Test-Path -LiteralPath $ManifestProviderPath
  if ($Registered -ne $Expected) {
    throw "Microsoft PowerShell Event Logging manifest registration was $Registered; expected $Expected."
  }
}

$CleanupProducts = $false
try {
  $PreviousUpgradeCode = Get-MsiUpgradeCode $PreviousMsi
  $CurrentUpgradeCode = Get-MsiUpgradeCode $Msi
  if ($PreviousUpgradeCode -ine $Codes[$Architecture] -or $CurrentUpgradeCode -ine $PreviousUpgradeCode) {
    throw "Microsoft MSI upgrade codes do not match for $Architecture (baseline: $PreviousUpgradeCode, repackaged: $CurrentUpgradeCode)."
  }
  Write-Host 'PASS MicrosoftMsiMatchesOriginalUpgradeCode'
  $CleanupProducts = $true
  if (Test-Path -LiteralPath $DevolutionsRoot) {
    throw "Expected no source-built Devolutions installation on this clean runner: $DevolutionsRoot."
  }
  if ($RequireSignature -and (Get-AuthenticodeSignature -LiteralPath $Msi).Status -ne 'Valid') {
    throw 'Microsoft-payload MSI does not have a valid installer signature.'
  }
  # Remove only registered Microsoft stable products; fail rather than delete an unowned installation directory.
  foreach ($Code in $Codes.Values) {
    foreach ($Product in @($Installer.RelatedProducts($Code))) {
      Write-Host "Removing installed PowerShell product $Product (upgrade code $Code)."
      # The original Microsoft MSI leaves the event provider registered on uninstall.
      if (Test-Path -LiteralPath $ManifestProviderPath) {
        $Resource = (Get-ItemProperty -LiteralPath $ManifestProviderPath -Name ResourceFileName).ResourceFileName
        if ($Resource -ine (Join-Path $InstallRoot 'PowerShell.Core.Instrumentation.dll')) {
          throw "Refusing to unregister a PowerShell event provider owned by another installation: $Resource."
        }
        & wevtutil.exe um (Join-Path $InstallRoot 'PowerShell.Core.Instrumentation.man')
        if ($LASTEXITCODE -ne 0) { throw "wevtutil um failed with exit code $LASTEXITCODE." }
      }
      Invoke-Msi '/x' $Product
    }
  }
  if (Test-Path -LiteralPath (Join-Path $InstallRoot 'pwsh.exe')) {
    Get-Item -LiteralPath (Join-Path $InstallRoot 'pwsh.exe') | Format-List FullName, Length, VersionInfo | Out-String | Write-Host
    throw "An unmanaged PowerShell installation remains at $InstallRoot."
  }
  $SavedPropertiesPath = 'HKLM:\Software\Microsoft\PowerShellCore\InstallerProperties'
  # A fresh install has neither a saved install folder nor a saved manifest choice.
  if (Test-Path -LiteralPath $SavedPropertiesPath) {
    foreach ($Name in 'InstallFolder', 'RegisterManifest') {
      if ($Name -in (Get-Item -LiteralPath $SavedPropertiesPath).GetValueNames()) {
        Remove-ItemProperty -LiteralPath $SavedPropertiesPath -Name $Name
      }
    }
  }
  Assert-ManifestRegistration $false

  Invoke-Msi '/i' $Msi
  Assert-Installed
  Assert-ManifestRegistration $false
  if ((Get-ItemProperty -LiteralPath $SavedPropertiesPath -Name RegisterManifest).RegisterManifest -ne '0') {
    throw 'Fresh Microsoft MSI install must save REGISTER_MANIFEST=0 by default.'
  }
  Invoke-Msi '/x' $Msi
  if (Test-Path -LiteralPath (Join-Path $InstallRoot 'pwsh.exe')) {
    throw 'Fresh Microsoft MSI uninstall left pwsh.exe behind.'
  }
  Assert-ManifestRegistration $false
  Write-Host 'PASS MicrosoftMsiFreshInstallUsesOriginalPath'

  Invoke-Msi '/i' $PreviousMsi -ExtraArguments 'REGISTER_MANIFEST=1'
  Assert-ManifestRegistration $true
  $PreviousProducts = @($Installer.RelatedProducts($Codes[$Architecture]))
  if ($PreviousProducts.Count -ne 1) {
    throw 'Expected one original Microsoft MSI product before upgrade.'
  }
  Invoke-Msi '/i' $Msi -ExtraArguments 'REGISTER_MANIFEST=0'
  Assert-Installed
  Assert-ManifestRegistration $false
  $CurrentProducts = @($Installer.RelatedProducts($Codes[$Architecture]))
  if ($CurrentProducts.Count -ne 1 -or $CurrentProducts[0] -eq $PreviousProducts[0]) {
    throw 'Upgrade did not replace the original Microsoft MSI product.'
  }
  Write-Host 'PASS MicrosoftMsiUpgradesOriginalMicrosoftProduct'

  Remove-Item -LiteralPath (Join-Path $InstallRoot 'pwsh.exe')
  Invoke-Msi '/fa' $CurrentProducts[0]
  Assert-Installed
  Write-Host 'PASS MicrosoftMsiRepairRestoresPayload'
  if ($OppositeMsiPath) {
    $Before = (Get-FileHash -LiteralPath (Join-Path $InstallRoot 'pwsh.exe')).Hash
    Invoke-Msi '/i' (Resolve-Path -LiteralPath $OppositeMsiPath).Path -ExpectedExitCode 1603 -ArchitectureBlock
    if ((Get-FileHash -LiteralPath (Join-Path $InstallRoot 'pwsh.exe')).Hash -ne $Before) {
      throw 'Cross-architecture rejection modified the installed executable.'
    }
    Write-Host 'PASS MicrosoftMsiBlocksOppositeArchitecture'
  }
  Invoke-Msi '/x' $Msi
  if (@($Installer.RelatedProducts($Codes[$Architecture])).Count -ne 0 -or
      (Test-Path -LiteralPath (Join-Path $InstallRoot 'pwsh.exe')) -or
      (Test-Path -LiteralPath $RegistryPath) -or (Test-Path -LiteralPath $DevolutionsRoot)) {
    throw 'Microsoft MSI uninstall left owned files/registration or touched the Devolutions installation path.'
  }
  Write-Host 'PASS MicrosoftMsiUninstallRemovesOwnedFilesAndRegistration'

  Invoke-Msi '/i' $Msi -ExtraArguments 'REGISTER_MANIFEST=1'
  Assert-Installed
  Assert-ManifestRegistration $true
  if ((Get-ItemProperty -LiteralPath $SavedPropertiesPath -Name RegisterManifest).RegisterManifest -ne '1') {
    throw 'Microsoft MSI did not save REGISTER_MANIFEST=1.'
  }
  Invoke-Msi '/x' $Msi
  Assert-ManifestRegistration $false
  Write-Host 'PASS MicrosoftMsiRegistersAndUnregistersManifestWhenOptedIn'

  $CustomRoot = Join-Path $LogRoot 'custom PowerShell'
  $CustomInstall = Join-Path $CustomRoot "$($Version.Major)"
  Invoke-Msi '/i' $PreviousMsi -ExtraArguments "INSTALLFOLDER=`"$CustomRoot`" REGISTER_MANIFEST=1"
  Assert-ManifestRegistration $true
  Invoke-Msi '/i' $Msi
  Assert-Installed -ExpectedRoot $CustomInstall
  Assert-ManifestRegistration $true
  if (Test-Path -LiteralPath (Join-Path $InstallRoot 'pwsh.exe')) {
    throw 'Upgrading a custom Microsoft install unexpectedly populated the default path.'
  }
  Invoke-Msi '/x' $Msi
  if (Test-Path -LiteralPath (Join-Path $CustomInstall 'pwsh.exe')) {
    throw 'Uninstall left the custom Microsoft installation behind.'
  }
  Assert-ManifestRegistration $false
  Write-Host 'PASS MicrosoftMsiUpgradePreservesOriginalCustomRoot'
} finally {
  if ($CleanupProducts) {
    foreach ($Product in @($Installer.RelatedProducts($Codes[$Architecture]))) {
      Invoke-Msi '/x' $Product
    }
  }
  [void] [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($Installer)
}
