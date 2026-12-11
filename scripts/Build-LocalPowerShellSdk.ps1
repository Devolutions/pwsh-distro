[CmdletBinding()]
param(
  [string] $Channel,

  [string] $PowerShellVersion,

  [string] $PowerShellReleaseTag,

  [string] $PowerShellSourceRoot,

  [string] $PackageId = 'Devolutions.PowerShell.SDK',

  [string] $SlimPackageId = "$PackageId.Slim",

  [string] $SdkPackageVersion,

  [string] $VendorName = 'Devolutions',

  [string] $MultiPwshPackageId = 'Devolutions.MultiPwsh.Cli',

  [string] $MultiPwshPackageVersion = '0.20.0',

  [string] $MultiPwshPackageSource = 'https://api.nuget.org/v3/index.json',

  [string] $RuntimeIdentifier,

  [string] $OutputRoot = 'output\local-sdk',

  [string] $NuGetExe,

  [switch] $Validate
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot '..\eng\PowerShellChannelConfig.ps1')

function Invoke-Native {
  param(
    [Parameter(Mandatory)]
    [string] $FilePath,

    [string[]] $Arguments
  )

  & $FilePath @Arguments | ForEach-Object { Write-Host $_ }
  if ($LASTEXITCODE -ne 0) {
    throw "$FilePath $($Arguments -join ' ') failed with exit code $LASTEXITCODE"
  }
}

function Invoke-GitOutput {
  param(
    [Parameter(Mandatory, ValueFromRemainingArguments)]
    [string[]] $Arguments
  )

  $Output = & git @Arguments
  if ($LASTEXITCODE -ne 0) {
    throw "git $($Arguments -join ' ') failed with exit code $LASTEXITCODE"
  }

  return $Output
}

function Get-DefaultRuntimeIdentifier {
  $Architecture = switch ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture) {
    'X64' { 'x64'; break }
    'Arm64' { 'arm64'; break }
    default { throw "Unsupported architecture for local SDK build: $_" }
  }

  if ($IsWindows) {
    return "win-$Architecture"
  }
  if ($IsLinux) {
    return "linux-$Architecture"
  }
  if ($IsMacOS) {
    return "osx-$Architecture"
  }

  throw 'Unsupported operating system for local SDK build.'
}

function Get-PSBuildRuntime {
  param(
    [Parameter(Mandatory)]
    [string] $Rid
  )

  switch ($Rid) {
    'win-x64' { return 'fxdependent-win-desktop' }
    'linux-x64' { return 'fxdependent-linux-x64' }
    'linux-arm' { return 'linux-arm' }
    'linux-arm64' { return 'fxdependent-linux-arm64' }
    'osx-x64' { return 'fxdependent' }
    'osx-arm64' { return 'fxdependent' }
    default { throw "Unsupported local SDK runtime identifier: $Rid" }
  }
}

function Get-AppHostExecutableName {
  param(
    [Parameter(Mandatory)]
    [string] $Rid
  )

  if ($Rid -like 'win-*') {
    return 'pwsh.exe'
  }

  return 'pwsh'
}

function Assert-SdkPackageVersion {
  param(
    [Parameter(Mandatory)]
    [string] $PowerShellVersion,

    [Parameter(Mandatory)]
    [string] $PackageVersion
  )

  $PowerShellVersionParts = $PowerShellVersion -split '\.'
  $PackageVersionParts = $PackageVersion -split '\.'
  if ($PowerShellVersionParts.Count -ne 3 -or $PackageVersionParts.Count -ne 4) {
    throw "SDK package version '$PackageVersion' must use '$PowerShellVersion.<revision>'."
  }

  if (($PackageVersionParts[0..2] -join '.') -ne $PowerShellVersion) {
    throw "SDK package version '$PackageVersion' must use PowerShell upstream version '$PowerShellVersion' as its first three elements."
  }

  if ($PackageVersionParts[3] -notmatch '^\d+$') {
    throw "SDK package version '$PackageVersion' must use a numeric fourth-element revision."
  }
}

function Get-NormalizedNuGetPackageVersion {
  param(
    [Parameter(Mandatory)]
    [string] $PackageVersion
  )

  $Version = [version]::Parse($PackageVersion)
  if ($Version.Revision -eq 0) {
    return "$($Version.Major).$($Version.Minor).$($Version.Build)"
  }

  return $Version.ToString()
}

function ConvertTo-XmlAttributeValue {
  param(
    [AllowNull()]
    [string] $Value
  )

  if ($null -eq $Value) {
    return ''
  }

  return [System.Security.SecurityElement]::Escape($Value)
}

function Get-NuGetCommand {
  param(
    [Parameter(Mandatory)]
    [string] $ToolDirectory
  )

  if ($NuGetExe) {
    $ResolvedNuGetExe = (Resolve-Path -LiteralPath $NuGetExe).Path
    if (-not (Test-Path -LiteralPath $ResolvedNuGetExe -PathType Leaf)) {
      throw "NuGet CLI was not found at $ResolvedNuGetExe"
    }

    return $ResolvedNuGetExe
  }

  $NuGetCommand = Get-Command nuget -ErrorAction SilentlyContinue
  if ($NuGetCommand) {
    return $NuGetCommand.Source
  }

  if (-not $IsWindows) {
    throw 'NuGet CLI was not found on PATH. Install nuget, or pass -NuGetExe.'
  }

  New-Item -Path $ToolDirectory -ItemType Directory -Force | Out-Null
  $DownloadedNuGetExe = Join-Path $ToolDirectory 'nuget.exe'
  if (-not (Test-Path -LiteralPath $DownloadedNuGetExe -PathType Leaf)) {
    Invoke-WebRequest 'https://dist.nuget.org/win-x86-commandline/latest/nuget.exe' -OutFile $DownloadedNuGetExe
  }

  return $DownloadedNuGetExe
}

function Resolve-MultiPwshAppHostAsset {
  param(
    [Parameter(Mandatory)]
    [string] $TargetFramework,

    [Parameter(Mandatory)]
    [string] $Rid
  )

  $ResolveRoot = Join-Path ([System.IO.Path]::GetTempPath()) "multi-pwsh-apphost-resolve-$([Guid]::NewGuid().ToString('N'))"
  $ProjectPath = Join-Path $ResolveRoot 'MultiPwshAppHostResolver.csproj'
  $NuGetConfigPath = Join-Path $ResolveRoot 'nuget.config'
  $AssetListPath = Join-Path $ResolveRoot 'multi-pwsh-apphost-assets.tsv'
  $InfoPath = Join-Path $ResolveRoot 'multi-pwsh-apphost-info.txt'

  New-Item $ResolveRoot -ItemType Directory -Force | Out-Null
  try {
    $PackageSourceXml = ConvertTo-XmlAttributeValue $MultiPwshPackageSource
    @"
<?xml version="1.0" encoding="utf-8"?>
<configuration>
  <packageSources>
    <clear />
    <add key="multiPwsh" value="$PackageSourceXml" />
  </packageSources>
</configuration>
"@ | Set-Content -Path $NuGetConfigPath -Encoding utf8

    $PackageIdXml = ConvertTo-XmlAttributeValue $MultiPwshPackageId
    $PackageVersionXml = ConvertTo-XmlAttributeValue $MultiPwshPackageVersion
    $TargetFrameworkXml = ConvertTo-XmlAttributeValue $TargetFramework
    @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>$TargetFrameworkXml</TargetFramework>
    <MultiPwshRuntimeNativeContentCopyEnabled>false</MultiPwshRuntimeNativeContentCopyEnabled>
  </PropertyGroup>
  <ItemGroup>
    <PackageReference Include="$PackageIdXml" Version="$PackageVersionXml" PrivateAssets="all" GeneratePathProperty="true" />
  </ItemGroup>
  <Target Name="WriteMultiPwshAppHostAssets" DependsOnTargets="ResolveMultiPwshAppHostAssets">
    <WriteLinesToFile File="`$(MultiPwshAppHostAssetOutputPath)"
                      Lines="@(MultiPwshAppHostAsset->'%(RuntimeIdentifier)|%(NativeFileName)|%(AppHostFileName)|%(PackageRelativePath)|%(PackageId)|%(FullPath)')"
                      Overwrite="true" />
    <WriteLinesToFile File="`$(MultiPwshAppHostInfoPath)"
                      Lines="PackageRoot=`$(PkgDevolutions_MultiPwsh_Cli)|ManifestPath=`$(MultiPwshAppHostManifestPath)"
                      Overwrite="true" />
  </Target>
</Project>
"@ | Set-Content -Path $ProjectPath -Encoding utf8

    Invoke-Native dotnet @('restore', $ProjectPath, '--configfile', $NuGetConfigPath, '--verbosity', 'minimal')
    Invoke-Native dotnet @('msbuild', $ProjectPath, '-nologo', '-v:minimal', '-t:WriteMultiPwshAppHostAssets', "/p:MultiPwshAppHostAssetOutputPath=$AssetListPath", "/p:MultiPwshAppHostInfoPath=$InfoPath")

    $PackageInfo = @{}
    if (Test-Path $InfoPath -PathType Leaf) {
      foreach ($InfoField in ((Get-Content -LiteralPath $InfoPath -Raw) -split '\|')) {
        $Pair = $InfoField -split '=', 2
        if ($Pair.Count -eq 2) {
          $PackageInfo[$Pair[0]] = $Pair[1].Trim()
        }
      }
    }

    foreach ($Line in Get-Content -LiteralPath $AssetListPath) {
      if ([string]::IsNullOrWhiteSpace($Line)) {
        continue
      }

      $Fields = $Line -split '\|', 6
      if ($Fields.Count -ne 6) {
        throw "Unexpected multi-pwsh apphost asset record: $Line"
      }
      if ($Fields[0] -ne $Rid) {
        continue
      }
      if ($Fields[4] -ne $MultiPwshPackageId) {
        throw "Resolved apphost from package '$($Fields[4])', expected '$MultiPwshPackageId'"
      }

      $SourcePath = $Fields[5]
      if ([string]::IsNullOrWhiteSpace($SourcePath) -or -not (Test-Path -LiteralPath $SourcePath -PathType Leaf)) {
        $PackageRoot = $PackageInfo['PackageRoot']
        if (-not [string]::IsNullOrWhiteSpace($PackageRoot) -and -not [string]::IsNullOrWhiteSpace($Fields[3])) {
          $SourcePath = Join-Path $PackageRoot ($Fields[3] -replace '/', [System.IO.Path]::DirectorySeparatorChar)
        }
      }
      if (-not (Test-Path -LiteralPath $SourcePath -PathType Leaf)) {
        throw "Resolved apphost asset for '$Rid' does not exist at '$SourcePath'"
      }

      return [pscustomobject]@{
        RuntimeIdentifier = $Fields[0]
        AppHostFileName = $Fields[2]
        SourcePath = $SourcePath
      }
    }

    throw "No $MultiPwshPackageId apphost asset found for '$Rid'."
  } finally {
    Remove-Item $ResolveRoot -Recurse -Force -ErrorAction SilentlyContinue
  }
}

function Copy-LocalizedResourcesToPackage {
  param(
    [Parameter(Mandatory)]
    [string] $SourceRoot,

    [Parameter(Mandatory)]
    [string] $DestinationRoot
  )

  if (-not (Test-Path $SourceRoot -PathType Container)) {
    return
  }

  Get-ChildItem -LiteralPath $SourceRoot -Directory |
    Where-Object { $_.Name -match '^[a-z]{2}(-[A-Za-z0-9]+)?$' } |
    ForEach-Object {
      $CultureDirectory = $_
      Get-ChildItem -LiteralPath $CultureDirectory.FullName -File -Filter '*.resources.dll' |
        ForEach-Object {
          $DestinationDirectory = Join-Path $DestinationRoot $CultureDirectory.Name
          New-Item $DestinationDirectory -ItemType Directory -Force | Out-Null
          Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $DestinationDirectory $_.Name) -Force
        }
    }
}

if (-not $RuntimeIdentifier) {
  $RuntimeIdentifier = Get-DefaultRuntimeIdentifier
}

$RepositoryRoot = (Invoke-GitOutput rev-parse --show-toplevel | Select-Object -First 1).Trim()
if (-not $RepositoryRoot) {
  throw 'Unable to determine git repository root.'
}
$RepositoryRoot = (Resolve-Path -LiteralPath $RepositoryRoot).Path

if ([string]::IsNullOrWhiteSpace($PowerShellVersion) -and
    -not [string]::IsNullOrWhiteSpace($SdkPackageVersion) -and
    $SdkPackageVersion.Trim() -match '^(?<ver>\d+\.\d+\.\d+)\.\d+$') {
  $PowerShellVersion = $Matches['ver']
}

$ChannelConfig = Resolve-PowerShellChannelConfig `
  -Channel $Channel `
  -PowerShellVersion $PowerShellVersion `
  -RepositoryRoot $RepositoryRoot

if ([string]::IsNullOrWhiteSpace($PowerShellVersion)) {
  $PowerShellVersion = $ChannelConfig.PowerShellVersion
}
if ([string]::IsNullOrWhiteSpace($PowerShellReleaseTag)) {
  $PowerShellReleaseTag = "v$PowerShellVersion"
}
if ([string]::IsNullOrWhiteSpace($SdkPackageVersion)) {
  $SdkPackageVersion = if ($PowerShellVersion -eq $ChannelConfig.PowerShellVersion) {
    $ChannelConfig.SdkPackageVersion
  } else {
    "$PowerShellVersion.0"
  }
}
Assert-SdkPackageVersion -PowerShellVersion $PowerShellVersion -PackageVersion $SdkPackageVersion
$NormalizedSdkPackageVersion = Get-NormalizedNuGetPackageVersion -PackageVersion $SdkPackageVersion

$PwshSourceRoot = if ([string]::IsNullOrWhiteSpace($PowerShellSourceRoot)) {
  Join-Path $RepositoryRoot $ChannelConfig.SubmodulePath
} elseif ([System.IO.Path]::IsPathRooted($PowerShellSourceRoot)) {
  $PowerShellSourceRoot
} else {
  Join-Path $RepositoryRoot $PowerShellSourceRoot
}
if (-not (Test-Path (Join-Path $PwshSourceRoot 'PowerShell.Common.props') -PathType Leaf)) {
  throw "PowerShell source at '$PwshSourceRoot' is not initialized. Run 'scripts\Initialize-Repository.ps1 -Channel $($ChannelConfig.Channel)' first."
}
Import-Module (Join-Path $RepositoryRoot 'eng\PowerShellSdkPackaging.psm1') -Force

$OutputRootPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath((Join-Path $RepositoryRoot (Join-Path $OutputRoot (Join-Path $ChannelConfig.Channel $RuntimeIdentifier))))
$AppHostOutputPath = Join-Path $OutputRootPath 'PowerShell-AppHost'
$PackageRuntimePath = Join-Path $OutputRootPath 'package-runtime'
$PackageOutputPath = Join-Path $OutputRootPath 'package'
$PackageStageRoot = Join-Path $OutputRootPath 'nupkg-stage'

Remove-Item $OutputRootPath -Recurse -Force -ErrorAction SilentlyContinue
New-Item $OutputRootPath, $PackageRuntimePath, $PackageOutputPath, $PackageStageRoot -ItemType Directory -Force | Out-Null
$NuGetCommand = Get-NuGetCommand -ToolDirectory (Join-Path $OutputRootPath 'tools')
$env:PATH = "$(Split-Path -Parent $NuGetCommand);$env:PATH"

$ModuleNugetConfigPath = Join-Path $PwshSourceRoot 'src\Modules\nuget.config'
$HadModuleNugetConfig = Test-Path $ModuleNugetConfigPath -PathType Leaf
$OriginalModuleNugetConfig = if ($HadModuleNugetConfig) { Get-Content -LiteralPath $ModuleNugetConfigPath -Raw } else { $null }
$GlobalToolShimProjectPath = Join-Path $PwshSourceRoot 'src\Microsoft.PowerShell.GlobalTool.Shim\Microsoft.PowerShell.GlobalTool.Shim.csproj'
$HadGlobalToolShimProject = Test-Path $GlobalToolShimProjectPath -PathType Leaf
$OriginalGlobalToolShimProject = if ($HadGlobalToolShimProject) { Get-Content -LiteralPath $GlobalToolShimProjectPath -Raw } else { $null }

Push-Location $PwshSourceRoot
try {
  Import-Module .\build.psm1 -Force
  # Packaging does not use dotnet-format; prevent bootstrap from installing that global tool.
  $PreviousTfBuild = $env:TF_BUILD
  try {
    $env:TF_BUILD = 'true'
    Start-PSBootstrap -Scenario DotNet
  } finally {
    if ($null -eq $PreviousTfBuild) {
      Remove-Item Env:\TF_BUILD -ErrorAction SilentlyContinue
    } else {
      $env:TF_BUILD = $PreviousTfBuild
    }
  }
  if ($IsWindows) {
    Switch-PSNugetConfig -Source Public
    $ModuleNugetConfig = @(
      '<?xml version="1.0" encoding="utf-8"?>',
      '<configuration>',
      '  <packageSources>',
      '    <clear />',
      '    <add key="psgallery" value="https://www.powershellgallery.com/api/v2/" />',
      '    <add key="powershell" value="https://pkgs.dev.azure.com/powershell/PowerShell/_packaging/PowerShell/nuget/v3/index.json" />',
      '  </packageSources>',
      '  <disabledPackageSources>',
      '    <clear />',
      '  </disabledPackageSources>',
      '</configuration>'
    )
    Set-Content -Path $ModuleNugetConfigPath -Value $ModuleNugetConfig -Encoding utf8

    if ($HadGlobalToolShimProject) {
      $WindowsDesktopShimImport = 'Sdk="Microsoft.NET.Sdk.WindowsDesktop" Condition="''$(SDKToUse)'' == ''Microsoft.NET.Sdk.WindowsDesktop'' "'
      if ($OriginalGlobalToolShimProject.Contains($WindowsDesktopShimImport)) {
        $PatchedGlobalToolShimProject = $OriginalGlobalToolShimProject.Replace($WindowsDesktopShimImport, 'Sdk="Microsoft.NET.Sdk" Condition="''$(SDKToUse)'' == ''Microsoft.NET.Sdk.WindowsDesktop'' "')
        Set-Content -LiteralPath $GlobalToolShimProjectPath -Value $PatchedGlobalToolShimProject -Encoding utf8NoBOM
      }
    }
  }

  [xml] $CommonProps = Get-Content .\PowerShell.Common.props
  $TargetFramework = $CommonProps.Project.PropertyGroup |
    ForEach-Object { $_.TargetFramework } |
    Where-Object { $_ } |
    Select-Object -First 1
  if (-not $TargetFramework) {
    throw 'Unable to determine PowerShell TargetFramework from PowerShell.Common.props'
  }

  $RuntimeGroup = if ($RuntimeIdentifier -like 'win-*') { 'win' } else { 'unix' }
  $ExecutableName = Get-AppHostExecutableName -Rid $RuntimeIdentifier
  $AppHostRuntimeIdentifiers = if ($RuntimeGroup -eq 'win') { @('win-x64', 'win-arm64') } else { @($RuntimeIdentifier) }
  $AppHostAssets = @{}
  foreach ($AppHostRuntimeIdentifier in $AppHostRuntimeIdentifiers) {
    $AppHostAssets[$AppHostRuntimeIdentifier] = Resolve-MultiPwshAppHostAsset -TargetFramework $TargetFramework -Rid $AppHostRuntimeIdentifier
  }

  $env:PowerShellVendor = $VendorName
  $PSBuildParams = @{
    Configuration = 'Release'
    Runtime = Get-PSBuildRuntime -Rid $RuntimeIdentifier
    Output = $AppHostOutputPath
    Clean = $true
    ReleaseTag = $PowerShellReleaseTag
    NoPSModuleRestore = $true
    SkipExperimentalFeatureGeneration = $true
  }
  if (-not $IsWindows) {
    $PSBuildParams.UseNuGetOrg = $true
  }
  Invoke-PowerShellSourceBuild -SourceRoot $PwshSourceRoot -BuildParameters $PSBuildParams

  $env:PowerShellVendor = $VendorName
  Invoke-Native dotnet @('build', '.\src\Microsoft.PowerShell.SDK\Microsoft.PowerShell.SDK.csproj', '-c', 'Release', "/p:ReleaseTag=$PowerShellVersion")

  $SourceBuiltAssemblyDirectories = @(Get-PowerShellSdkSourceBuiltAssemblyDirectory -SourceRoot $PwshSourceRoot -TargetFramework $TargetFramework)
  $SourceBuiltAssemblyNames = @(Get-PowerShellSdkSourceBuiltAssemblyName -Directory $SourceBuiltAssemblyDirectories)
  if ($SourceBuiltAssemblyNames.Count -eq 0) {
    throw "No source-built PowerShell assemblies were found under $PwshSourceRoot for $TargetFramework."
  }

  Copy-PowerShellSdkSourceBuiltFile `
    -AssemblyName $SourceBuiltAssemblyNames `
    -SourceDirectory ($SourceBuiltAssemblyDirectories + @($AppHostOutputPath)) `
    -DestinationDirectory $PackageRuntimePath

  $SdkStagePath = Join-Path $PackageStageRoot $SlimPackageId
  $SourceBuiltAssemblyDirectoriesByPackagePath = @{
    "ref/$TargetFramework" = $SourceBuiltAssemblyDirectories + @($PackageRuntimePath, $AppHostOutputPath)
    "runtimes/$RuntimeGroup/lib/$TargetFramework" = $SourceBuiltAssemblyDirectories + @($PackageRuntimePath, $AppHostOutputPath)
  }

  & (Join-Path $RepositoryRoot 'eng\Vendor-PowerShellSdkPackage.ps1') `
    -PackageRoot $SdkStagePath `
    -PowerShellVersion $PowerShellVersion `
    -PackageVersion $SdkPackageVersion `
    -PackageId $SlimPackageId `
    -VendorName $VendorName `
    -SourceBuiltAssemblyNames $SourceBuiltAssemblyNames `
    -SourceBuiltAssemblyDirectoriesByPackagePath $SourceBuiltAssemblyDirectoriesByPackagePath `
    -SourceBuiltSdkProjectPath (Join-Path $PwshSourceRoot 'src\Microsoft.PowerShell.SDK\Microsoft.PowerShell.SDK.csproj')

  $AnyAnyRuntimesDir = Join-Path $SdkStagePath 'contentFiles\any\any\runtimes'
  Remove-Item $AnyAnyRuntimesDir -Recurse -Force -ErrorAction SilentlyContinue
  New-Item $AnyAnyRuntimesDir -ItemType Directory -Force | Out-Null
  $ModuleSourceRoot = if ($RuntimeGroup -eq 'win') { '.\src\Modules\Windows' } else { '.\src\Modules\Unix' }
  Get-Item "$ModuleSourceRoot\*\*.ps*" | ForEach-Object {
    $ModuleName = Split-Path (Split-Path $_.FullName -Parent) -Leaf
    $DestinationDir = Join-Path $AnyAnyRuntimesDir "$RuntimeGroup\lib\$TargetFramework\Modules\$ModuleName"
    New-Item $DestinationDir -ItemType Directory -Force | Out-Null
    Copy-Item $_ $DestinationDir -Force
  }

  Copy-PowerShellSdkPSGalleryModules `
    -ProjectPath (Join-Path $PwshSourceRoot 'src\Modules\PSGalleryModules.csproj') `
    -DestinationRoot (Join-Path $SdkStagePath 'buildTransitive\psgallery-modules') `
    -PowerShellVersion $PowerShellVersion

  Copy-LocalizedResourcesToPackage `
    -SourceRoot $AppHostOutputPath `
    -DestinationRoot (Join-Path $SdkStagePath "buildTransitive\localized-resources\$RuntimeGroup\lib\$TargetFramework")

  if ($RuntimeGroup -eq 'win') {
    $WindowsDesktopPayloadRoot = Join-Path $SdkStagePath "buildTransitive\windows-desktop-payload\win\lib\$TargetFramework"
    New-Item $WindowsDesktopPayloadRoot -ItemType Directory -Force | Out-Null
    foreach ($FileName in @('Microsoft.PowerShell.GraphicalHost.dll', 'Microsoft.PowerShell.GraphicalHost.dll.config', 'Microsoft.PowerShell.GraphicalHost.xml')) {
      $SourcePath = Join-Path $AppHostOutputPath $FileName
      if (Test-Path $SourcePath -PathType Leaf) {
        Copy-Item -LiteralPath $SourcePath -Destination (Join-Path $WindowsDesktopPayloadRoot $FileName) -Force
      } elseif ($FileName -eq 'Microsoft.PowerShell.GraphicalHost.dll') {
        throw "Missing Windows desktop payload file: $SourcePath"
      }
    }
  }

  foreach ($AppHostRuntimeIdentifier in $AppHostRuntimeIdentifiers) {
    $AppHostAsset = $AppHostAssets[$AppHostRuntimeIdentifier]
    $ExpectedExecutableName = Get-AppHostExecutableName -Rid $AppHostRuntimeIdentifier
    if ($AppHostAsset.AppHostFileName -ne $ExpectedExecutableName) {
      throw "Resolved apphost file '$($AppHostAsset.AppHostFileName)' for '$AppHostRuntimeIdentifier', expected '$ExpectedExecutableName'"
    }

    $AppHostPackageRoot = Join-Path $SdkStagePath "tools\apphost\$AppHostRuntimeIdentifier"
    New-Item $AppHostPackageRoot -ItemType Directory -Force | Out-Null
    $PackagedAppHostPath = Join-Path $AppHostPackageRoot $AppHostAsset.AppHostFileName
    Copy-Item -LiteralPath $AppHostAsset.SourcePath -Destination $PackagedAppHostPath -Force
    if ($AppHostRuntimeIdentifier -like 'win-*') {
      & (Join-Path $RepositoryRoot 'eng\Set-PowerShellAppHostIcon.ps1') -ExecutablePath $PackagedAppHostPath
    }

    $NativeAppHostPackageRoot = Join-Path $SdkStagePath "runtimes\$AppHostRuntimeIdentifier\native"
    New-Item $NativeAppHostPackageRoot -ItemType Directory -Force | Out-Null
    $SharedPayloadAppHostPath = Join-Path $NativeAppHostPackageRoot $AppHostAsset.AppHostFileName
    Copy-Item -LiteralPath $PackagedAppHostPath -Destination $SharedPayloadAppHostPath -Force

    foreach ($AppHostFile in @(
        @{ Name = 'pwsh.dll'; Required = $true },
        @{ Name = 'pwsh.runtimeconfig.json'; Required = $true })) {
      $FileName = $AppHostFile.Name
      $SourcePath = Join-Path $AppHostOutputPath $FileName
      if (-not (Test-Path $SourcePath -PathType Leaf)) {
        if (-not $AppHostFile.Required) {
          continue
        }
        throw "Missing apphost file: $SourcePath"
      }
      Copy-Item $SourcePath $AppHostPackageRoot -Force
    }

    $DistroPayloadPackageRoot = Join-Path $SdkStagePath "buildTransitive\powershell-distro-payload\$AppHostRuntimeIdentifier"
    New-Item $DistroPayloadPackageRoot -ItemType Directory -Force | Out-Null
    foreach ($DistroFile in @(
        @{ Name = 'pwsh.xml'; Required = $false })) {
      $SourcePath = Join-Path $AppHostOutputPath $DistroFile.Name
      if (-not (Test-Path $SourcePath -PathType Leaf)) {
        if (-not $DistroFile.Required) {
          continue
        }
        throw "Missing distro payload file: $SourcePath"
      }
      Copy-Item $SourcePath $DistroPayloadPackageRoot -Force
    }
  }

  $BuildTransitivePath = Join-Path $SdkStagePath 'buildTransitive'
  New-Item $BuildTransitivePath -ItemType Directory -Force | Out-Null
  Copy-Item (Join-Path $RepositoryRoot 'eng\Microsoft.PowerShell.SDK.targets') (Join-Path $BuildTransitivePath "$SlimPackageId.targets") -Force

  Push-Location $SdkStagePath
  try {
    Invoke-Native $NuGetCommand @('pack', '-OutputDirectory', $PackageOutputPath, '-NonInteractive')
  } finally {
    Pop-Location
  }

  $FullStagePath = Join-Path $PackageStageRoot $PackageId
  & (Join-Path $RepositoryRoot 'eng\New-PowerShellSdkFullPackage.ps1') `
    -PackageRoot $FullStagePath `
    -SdkProjectPath (Join-Path $PwshSourceRoot 'src\Microsoft.PowerShell.SDK\Microsoft.PowerShell.SDK.csproj') `
    -PackageVersion $SdkPackageVersion `
    -TargetFramework $TargetFramework `
    -PackageId $PackageId `
    -SlimPackageId $SlimPackageId `
    -VendorName $VendorName
  Push-Location $FullStagePath
  try {
    Invoke-Native $NuGetCommand @('pack', '-OutputDirectory', $PackageOutputPath, '-NonInteractive')
  } finally {
    Pop-Location
  }

  $Package = Get-ChildItem -LiteralPath $PackageOutputPath -Filter "$PackageId.$NormalizedSdkPackageVersion.nupkg" |
    Sort-Object LastWriteTime -Descending |
    Select-Object -First 1
  if (-not $Package) {
    throw "Failed to create $PackageId.$SdkPackageVersion package in $PackageOutputPath"
  }
  $SlimPackage = Get-Item -LiteralPath (Join-Path $PackageOutputPath "$SlimPackageId.$NormalizedSdkPackageVersion.nupkg")

  if ($Validate) {
    & (Join-Path $RepositoryRoot 'eng\Validate-PowerShellSdkPackage.ps1') `
      -PackageDirectory $PackageOutputPath `
      -Channel $ChannelConfig.Channel `
      -PowerShellVersion $PowerShellVersion `
      -PackageVersion $SdkPackageVersion `
      -TargetFramework $TargetFramework `
      -RuntimeIdentifier $RuntimeIdentifier `
      -PackageId $SlimPackageId `
      -FullPackageId $PackageId `
      -PackageVendorName $VendorName `
      -SourceBuiltSdkProjectPath (Join-Path $PwshSourceRoot 'src\Microsoft.PowerShell.SDK\Microsoft.PowerShell.SDK.csproj')
  }

  Write-Output "Channel=$($ChannelConfig.Channel)"
  Write-Output "Package=$($Package.FullName)"
  Write-Output "SlimPackage=$($SlimPackage.FullName)"
  Write-Output "RuntimeIdentifier=$RuntimeIdentifier"
  Write-Output "TargetFramework=$TargetFramework"
} finally {
  if ($IsWindows) {
    if ($HadModuleNugetConfig) {
      Set-Content -Path $ModuleNugetConfigPath -Value $OriginalModuleNugetConfig -Encoding utf8NoBOM
    } else {
      Remove-Item $ModuleNugetConfigPath -Force -ErrorAction SilentlyContinue
    }
    if ($HadGlobalToolShimProject) {
      Set-Content -LiteralPath $GlobalToolShimProjectPath -Value $OriginalGlobalToolShimProject -Encoding utf8NoBOM
    }
  }
  Pop-Location
}
