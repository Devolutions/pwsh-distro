[CmdletBinding()]
param(
  [Parameter(Mandatory)]
  [string] $PackageRoot,

  [Parameter(Mandatory)]
  [string] $SdkProjectPath,

  [Parameter(Mandatory)]
  [string] $PackageVersion,

  [Parameter(Mandatory)]
  [string] $TargetFramework,

  [string] $PackageId = 'Devolutions.PowerShell.SDK.Full',

  [string] $SdkPackageId = 'Devolutions.PowerShell.SDK',

  [string] $VendorName = 'Devolutions'
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'PowerShellSdkDependencyProfile.ps1')

if ($PackageVersion -notmatch '^\d+\.\d+\.\d+\.\d+$') {
  throw "Invalid SDK package version '$PackageVersion', expected X.Y.Z.R."
}
if ($TargetFramework -notmatch '^net\d+\.\d+$') {
  throw "Invalid target framework '$TargetFramework', expected a value such as net10.0."
}

$ParsedVersion = [version]::Parse($PackageVersion)
$NormalizedVersion = if ($ParsedVersion.Revision -eq 0) {
  "$($ParsedVersion.Major).$($ParsedVersion.Minor).$($ParsedVersion.Build)"
} else {
  $ParsedVersion.ToString()
}

$Dependencies = Get-PowerShellSdkFullPackageDependencyVersions -SdkProjectPath $SdkProjectPath
$PackageRootPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($PackageRoot)
Remove-Item -LiteralPath $PackageRootPath -Recurse -Force -ErrorAction SilentlyContinue
$PlaceholderDirectory = Join-Path $PackageRootPath "lib/$TargetFramework"
New-Item -ItemType Directory -Path $PlaceholderDirectory -Force | Out-Null
New-Item -ItemType File -Path (Join-Path $PlaceholderDirectory '_._') | Out-Null

$Namespace = 'http://schemas.microsoft.com/packaging/2013/05/nuspec.xsd'
$Document = [xml]::new()
$Package = $Document.AppendChild($Document.CreateElement('package', $Namespace))
$Metadata = $Package.AppendChild($Document.CreateElement('metadata', $Namespace))

function Add-TextElement {
  param(
    [Parameter(Mandatory)]
    [System.Xml.XmlElement] $Parent,

    [Parameter(Mandatory)]
    [string] $Name,

    [Parameter(Mandatory)]
    [string] $Value,

    [hashtable] $Attributes = @{}
  )

  $Element = $Parent.OwnerDocument.CreateElement($Name, $Namespace)
  $Element.InnerText = $Value
  foreach ($Attribute in $Attributes.GetEnumerator()) {
    $Element.SetAttribute($Attribute.Key, $Attribute.Value)
  }
  [void] $Parent.AppendChild($Element)
}

Add-TextElement -Parent $Metadata -Name 'id' -Value $PackageId
Add-TextElement -Parent $Metadata -Name 'version' -Value $PackageVersion
Add-TextElement -Parent $Metadata -Name 'authors' -Value $VendorName
Add-TextElement -Parent $Metadata -Name 'owners' -Value $VendorName
Add-TextElement -Parent $Metadata -Name 'license' -Value 'MIT' -Attributes @{ type = 'expression' }
Add-TextElement -Parent $Metadata -Name 'projectUrl' -Value 'https://github.com/Devolutions/pwsh-distro'
Add-TextElement -Parent $Metadata -Name 'description' -Value "Full-compatibility profile of $SdkPackageId. References $SdkPackageId $NormalizedVersion together with the optional compatibility packages (System.ServiceModel, System.Data.SqlClient, System.DirectoryServices, System.Speech, System.IO.Ports, and others) that the slim $SdkPackageId package omits, so modules that depend on those assemblies load without extra package references."
Add-TextElement -Parent $Metadata -Name 'tags' -Value 'PowerShell SDK compatibility'

$DependenciesElement = $Metadata.AppendChild($Document.CreateElement('dependencies', $Namespace))
$Group = $DependenciesElement.AppendChild($Document.CreateElement('group', $Namespace))
$Group.SetAttribute('targetFramework', $TargetFramework)

$DependencyVersions = [ordered]@{ $SdkPackageId = "[$NormalizedVersion]" }
foreach ($Id in @($Dependencies.Keys | Sort-Object)) {
  $DependencyVersions[$Id] = [string] $Dependencies[$Id]
}
foreach ($Id in $DependencyVersions.Keys) {
  $Dependency = $Document.CreateElement('dependency', $Namespace)
  $Dependency.SetAttribute('id', $Id)
  $Dependency.SetAttribute('version', $DependencyVersions[$Id])
  [void] $Group.AppendChild($Dependency)
}

$WriterSettings = [System.Xml.XmlWriterSettings]::new()
$WriterSettings.Encoding = [System.Text.UTF8Encoding]::new($false)
$WriterSettings.Indent = $true
$Writer = [System.Xml.XmlWriter]::Create((Join-Path $PackageRootPath "$PackageId.nuspec"), $WriterSettings)
try {
  $Document.Save($Writer)
} finally {
  $Writer.Dispose()
}

Write-Host "Staged $PackageId $PackageVersion with $($DependencyVersions.Count) dependencies for $TargetFramework"
