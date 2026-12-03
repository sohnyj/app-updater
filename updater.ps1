#Requires -Version 5.1

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

enum AssetType {
    Executable
    Archive
}

class UpdateTarget {
    [string]$Repository
    [string]$Tag
    [string]$AssetFilter
    [string]$FilterPattern
    [bool]$Preferred
    [bool]$Force

    UpdateTarget([PSCustomObject]$Definition) {
        $this.Repository = $Definition.Repository
        $this.Tag = $Definition.Tag
        $this.AssetFilter = $Definition.AssetFilter
        $this.FilterPattern = if ([WildcardPattern]::ContainsWildcardCharacters($this.AssetFilter)) {
            $this.AssetFilter
        } else {
            "*$($this.AssetFilter)*"
        }
        $this.Preferred = $Definition.Preferred
        $this.Force = $Definition.Force
    }
}

class App {
    [string]$Name
    [string]$ExecutablePath
    [string]$ProcessName
    [string[]]$InstallFilters
    [UpdateTarget[]]$UpdateTargets

    App([string]$Name, [PSCustomObject]$Definition, [string]$BaseDirectory) {
        $this.Name = $Name
        $this.ExecutablePath = Join-Path -Path $BaseDirectory -ChildPath $Definition.Executable
        $this.ProcessName = [System.IO.Path]::GetFileNameWithoutExtension($Definition.Executable)
        $this.InstallFilters = $Definition.InstallFilters
        $this.UpdateTargets = @(foreach ($Target in $Definition.UpdateTargets) { [UpdateTarget]::new($Target) })
    }
}

class Asset {
    [string]$Name
    [string]$DownloadUrl
    [string]$Digest
    [DateTime]$UpdatedAt

    Asset([PSCustomObject]$ApiAsset) {
        $this.Name = $ApiAsset.name
        $this.DownloadUrl = $ApiAsset.browser_download_url
        # StrictMode throws when a property absent from the response is read.
        $DigestProperty = $ApiAsset.PSObject.Properties["digest"]
        if ($null -ne $DigestProperty) { $this.Digest = $DigestProperty.Value }
        $this.UpdatedAt = [DateTime]::Parse(
            $ApiAsset.updated_at,
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::AssumeUniversal
        ).ToLocalTime()
    }
}

class Release {
    [string]$Repository
    [string]$Tag
    [Asset[]]$Assets

    Release([string]$Repository, [string]$Tag, [PSCustomObject]$ApiRelease) {
        $this.Repository = $Repository
        $this.Tag = $Tag
        $this.Assets = @(foreach ($ApiAsset in $ApiRelease.assets) { [Asset]::new($ApiAsset) })
    }
}

class AppProcess {
    [App]$App
    [System.Diagnostics.Process]$Process

    AppProcess([App]$App, [System.Diagnostics.Process]$Process) {
        $this.App = $App
        $this.Process = $Process
    }
}

class UpdateAsset {
    [App]$App
    [UpdateTarget]$Target
    [Asset]$Asset
    [AssetType]$Type
    [string]$AppDownloadDirectory
    [string]$DownloadFilePath
    [string]$ExtractDirectory

    UpdateAsset(
        [App]$App,
        [UpdateTarget]$Target,
        [Asset]$Asset,
        [AssetType]$Type,
        [string]$DownloadDirectory
    ) {
        $this.App = $App
        $this.Target = $Target
        $this.Asset = $Asset
        $this.Type = $Type
        $this.AppDownloadDirectory = Join-Path -Path $DownloadDirectory -ChildPath $App.Name
        $this.DownloadFilePath = Join-Path -Path $this.AppDownloadDirectory -ChildPath $Asset.Name
        $this.ExtractDirectory = Join-Path -Path $this.AppDownloadDirectory -ChildPath "extracted"
    }
}

class UpdateException : System.Exception {
    [string]$UIKey
    [object[]]$FormatArguments

    UpdateException([string]$UIKey) : base($UIKey) {
        $this.UIKey = $UIKey
    }

    UpdateException([string]$UIKey, [object[]]$FormatArguments) : base($UIKey) {
        $this.UIKey = $UIKey
        $this.FormatArguments = $FormatArguments
    }
}

function Import-JsonFile {
    param ([Parameter(Mandatory)] [string]$FilePath)

    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
        throw [System.IO.FileNotFoundException]::new("Not found: $FilePath", $FilePath)
    }
    $JsonText = Get-Content -LiteralPath $FilePath -Raw -Encoding UTF8 -ErrorAction Stop
    try {
        return ConvertFrom-Json -InputObject $JsonText -ErrorAction Stop
    } catch {
        $Message = "Failed to parse: $FilePath ($($_.Exception.Message))"
        throw [System.IO.InvalidDataException]::new($Message, $_.Exception)
    }
}

function Resolve-ConfiguredPath {
    param ([Parameter(Mandatory)] [string]$Path)

    $ExpandedPath = [System.IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($Path))
    $RootPath = [System.IO.Path]::GetPathRoot($ExpandedPath)
    if ($ExpandedPath.Length -le $RootPath.Length) { return $ExpandedPath }
    $Separators = [System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar
    return $ExpandedPath.TrimEnd($Separators)
}

function Assert-SettingObject {
    param (
        [Parameter(Mandatory)] [AllowNull()] [object]$Value,
        [string]$Path,
        [Parameter(Mandatory)] [System.Collections.IDictionary]$Schema
    )

    if ($Value -isnot [System.Management.Automation.PSCustomObject]) {
        throw [System.IO.InvalidDataException]::new("Setting is not an object: $Path")
    }
    foreach ($Entry in $Schema.GetEnumerator()) {
        $SettingPath = if ($Path) { "$Path.$($Entry.Key)" } else { $Entry.Key }
        $Property = $Value.PSObject.Properties[$Entry.Key]
        if ($null -eq $Property) {
            throw [System.IO.InvalidDataException]::new("Missing setting: $SettingPath")
        }
        if ($Entry.Value -is [System.Collections.IDictionary]) {
            Assert-SettingObject -Value $Property.Value -Path $SettingPath -Schema $Entry.Value
            continue
        }
        $AllowedTypes = @($Entry.Value)
        if (@($AllowedTypes | Where-Object { $Property.Value -is $_ }).Count -eq 0) {
            $TypeNames = ($AllowedTypes | ForEach-Object { $_.Name }) -join " or "
            throw [System.IO.InvalidDataException]::new("Setting is not $($TypeNames): $SettingPath")
        }
    }
}

function Assert-SettingSchema {
    param ([Parameter(Mandatory)] [PSCustomObject]$Settings)

    # ConvertFrom-Json returns Int32 in Windows PowerShell and Int64 in PowerShell 7.
    $Integer = [int], [long]
    $Object = [System.Management.Automation.PSCustomObject]
    $RootSchema = [ordered]@{
        Paths              = [ordered]@{
            BaseDirectory   = [string]
            UpdateDirectory = [string]
        }
        UpdateRules        = [ordered]@{
            ForceUpdate                 = [bool]
            LocalTimestampOffsetMinutes = $Integer
            AssetTypes                  = [ordered]@{
                Executable = [object[]]
                Archive    = [object[]]
            }
            ExcludedNames               = [object[]]
        }
        Api                = [ordered]@{
            LatestEndpoint = [string]
            TagEndpoint    = [string]
            TimeoutSeconds = $Integer
        }
        Download           = [ordered]@{
            ConnectTimeoutSeconds       = $Integer
            LowSpeedLimitBytesPerSecond = $Integer
            LowSpeedTimeSeconds         = $Integer
        }
        Apps               = $Object
        AppCache           = [ordered]@{
            Clear                = [bool]
            ClearOnPartialUpdate = [bool]
            Directories          = [object[]]
        }
        StartMenu          = [ordered]@{
            Create = [bool]
            Script = [string]
        }
        ProgressPreference = [string]
    }
    $AppSchema = [ordered]@{
        Executable     = [string]
        UpdateTargets  = [object[]]
        InstallFilters = [object[]]
    }
    $TargetSchema = [ordered]@{
        Preferred   = [bool]
        Force       = [bool]
        Repository  = [string]
        Tag         = [string]
        AssetFilter = [string]
    }

    Assert-SettingObject -Value $Settings -Schema $RootSchema
    $AppProperties = @($Settings.Apps.PSObject.Properties)
    if ($AppProperties.Count -eq 0) {
        throw [System.IO.InvalidDataException]::new("No app in setting: Apps")
    }
    foreach ($AppProperty in $AppProperties) {
        $AppPath = "Apps.$($AppProperty.Name)"
        Assert-SettingObject -Value $AppProperty.Value -Path $AppPath -Schema $AppSchema
        $Targets = $AppProperty.Value.UpdateTargets
        for ($Index = 0; $Index -lt $Targets.Count; $Index++) {
            Assert-SettingObject -Value $Targets[$Index] -Path "$AppPath.UpdateTargets[$Index]" -Schema $TargetSchema
        }
    }
}

function Write-UIMessage {
    param (
        [Parameter(Mandatory)] [string]$UIKey,
        [object[]]$FormatArguments,
        [switch]$NoNewline
    )

    $UITemplate = $UITemplates.$UIKey
    $DisplayText = $UITemplate.Template
    if ($null -ne $FormatArguments -and $FormatArguments.Count -gt 0) {
        $DisplayText = $DisplayText -f $FormatArguments
    }
    Write-Host $DisplayText -ForegroundColor $UITemplate.Color -NoNewline:$NoNewline
}

function Exit-Script {
    param ([switch]$Fail)

    $ExitSound = [System.Media.SystemSounds]::Asterisk
    $ExitCode = 0
    if ($Fail) {
        $ExitSound = [System.Media.SystemSounds]::Hand
        $ExitCode = 1
    }
    $ExitSound.Play()
    Write-UIMessage -UIKey "PressEnterExit"
    $null = Read-Host
    exit $ExitCode
}

function Test-ExcludedName {
    param ([Parameter(Mandatory)] [string]$Name)

    return $UpdateRules.ExcludedNames -contains $Name
}

function Test-PathUnderDirectory {
    param (
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [string]$Directory
    )

    $DirectoryPrefix = $Directory + [System.IO.Path]::DirectorySeparatorChar
    return $Path.StartsWith($DirectoryPrefix, [System.StringComparison]::OrdinalIgnoreCase)
}

function Test-ProtectedDirectory {
    param ([Parameter(Mandatory)] [string]$Directory)

    $Comparison = [System.StringComparison]::OrdinalIgnoreCase
    if ([string]::Equals($Directory, [System.IO.Path]::GetPathRoot($Directory), $Comparison)) { return $true }
    foreach ($SpecialFolder in [Enum]::GetValues([System.Environment+SpecialFolder])) {
        $SpecialFolderPath = [Environment]::GetFolderPath($SpecialFolder)
        if ([string]::IsNullOrEmpty($SpecialFolderPath)) { continue }
        $SpecialFolderPath = Resolve-ConfiguredPath -Path $SpecialFolderPath
        if ([string]::Equals($Directory, $SpecialFolderPath, $Comparison)) { return $true }
        if (Test-PathUnderDirectory -Path $SpecialFolderPath -Directory $Directory) { return $true }
    }
    return $false
}

function Get-ConfiguredApp {
    foreach ($AppProperty in $Settings.Apps.PSObject.Properties) {
        if ([string]::IsNullOrWhiteSpace($AppProperty.Value.Executable)) {
            throw [UpdateException]::new("NoExecutable", $AppProperty.Name)
        }
        [App]::new($AppProperty.Name, $AppProperty.Value, $BaseDirectory)
    }
}

function Confirm-FirstInstall {
    param ([Parameter(Mandatory)] [App[]]$Apps)

    foreach ($App in $Apps) {
        if (Test-Path -LiteralPath $App.ExecutablePath) { return $true }
    }
    # Test-FullUpdate returns $true when no executable is installed.
    $UnknownItems = @(
        Get-ChildItem -LiteralPath $BaseDirectory -Force | Where-Object {
            $_.FullName -ne $UpdateDirectory -and -not (Test-ExcludedName -Name $_.Name)
        }
    )
    if ($UnknownItems.Count -eq 0) { return $true }
    [System.Media.SystemSounds]::Beep.Play()
    Write-UIMessage -UIKey "UnknownItems" -FormatArguments $BaseDirectory
    foreach ($UnknownItem in $UnknownItems) {
        Write-UIMessage -UIKey "UnknownItem" -FormatArguments $UnknownItem.Name
    }
    Write-UIMessage -UIKey "RemoveUnknownPrompt" -NoNewline
    if ((Read-Host) -notmatch "^y$") {
        Write-UIMessage -UIKey "UserCanceled"
        return $false
    }
    return $true
}

function Get-AppProcess {
    param ([App[]]$Apps)

    foreach ($App in $Apps) {
        foreach ($Process in Get-Process -Name $App.ProcessName -ErrorAction SilentlyContinue) {
            if ([string]::IsNullOrEmpty($Process.Path)) { continue }
            if (-not (Test-PathUnderDirectory -Path $Process.Path -Directory $BaseDirectory)) { continue }
            [AppProcess]::new($App, $Process)
        }
    }
}

function Stop-AppProcess {
    param ([Parameter(Mandatory)] [AppProcess[]]$AppProcesses)

    [System.Media.SystemSounds]::Beep.Play()
    Write-UIMessage -UIKey "AppRunning"
    foreach ($AppProcess in $AppProcesses) {
        Write-UIMessage -UIKey "AppRunningItem" -FormatArguments $AppProcess.App.Name
    }
    Write-UIMessage -UIKey "AppContinuePrompt" -NoNewline
    if ((Read-Host) -notmatch "^y$") {
        Write-UIMessage -UIKey "UserCanceled"
        return $false
    }
    foreach ($AppProcess in $AppProcesses) {
        Stop-Process -InputObject $AppProcess.Process -Force
    }
    # Stop-Process returns before the process exits and releases its files.
    $ExitTimeoutMilliseconds = 10000
    foreach ($AppProcess in $AppProcesses) {
        if (-not $AppProcess.Process.WaitForExit($ExitTimeoutMilliseconds)) {
            throw [UpdateException]::new("ProcessExitTimeout", $AppProcess.App.Name)
        }
    }
    Write-UIMessage -UIKey "ProcessesStopped"
    return $true
}

function Test-RateLimitResponse {
    param ([Parameter(Mandatory)] [System.Net.HttpWebResponse]$Response)

    # GitHub also returns 403 for errors other than rate limiting.
    $StatusCode = [int]$Response.StatusCode
    if ($StatusCode -eq 429) { return $true }
    if ($StatusCode -ne 403) { return $false }
    return $Response.Headers["x-ratelimit-remaining"] -eq "0" -or $null -ne $Response.Headers["retry-after"]
}

function Get-Release {
    param ([Parameter(Mandatory)] [UpdateTarget[]]$Targets)

    foreach ($Target in $Targets) {
        $ApiEndpointUri = if ($Target.Tag -eq "latest") {
            $Settings.Api.LatestEndpoint -f $Target.Repository
        } else {
            $Settings.Api.TagEndpoint -f $Target.Repository, [Uri]::EscapeDataString($Target.Tag)
        }
        try {
            $ApiRelease = Invoke-RestMethod -Uri $ApiEndpointUri -TimeoutSec $Settings.Api.TimeoutSeconds
        } catch [System.Net.WebException] {
            $Response = $_.Exception.Response -as [System.Net.HttpWebResponse]
            if ($null -ne $Response -and (Test-RateLimitResponse -Response $Response)) {
                throw [UpdateException]::new("ApiRateLimitFail")
            }
            $Reason = $_.Exception.GetBaseException().Message
            Write-UIMessage -UIKey "ApiRequestFail" -FormatArguments $Target.Repository, $Target.Tag, $Reason
            continue
        }
        [Release]::new($Target.Repository, $Target.Tag, $ApiRelease)
    }
}

function Get-AssetType {
    param ([Parameter(Mandatory)] [string]$AssetName)

    foreach ($Type in [Enum]::GetValues([AssetType])) {
        foreach ($Extension in $UpdateRules.AssetTypes."$Type") {
            if ($AssetName -like "*$Extension") { return $Type }
        }
    }
    return $null
}

function Select-CandidateAsset {
    param (
        [Parameter(Mandatory)] [App[]]$Apps,
        [Parameter(Mandatory)] [Release[]]$Releases
    )

    foreach ($App in $Apps) {
        $MatchedAssets = @(
            foreach ($Target in $App.UpdateTargets) {
                if ([string]::IsNullOrWhiteSpace($Target.AssetFilter)) {
                    Write-UIMessage -UIKey "EmptyAssetFilter" -FormatArguments $Target.Repository, $App.Name
                    continue
                }
                if ([string]::IsNullOrWhiteSpace($Target.Tag)) {
                    Write-UIMessage -UIKey "EmptyReleaseTag" -FormatArguments $Target.Repository, $App.Name
                    continue
                }
                $Release = $Releases | Where-Object {
                    $_.Repository -eq $Target.Repository -and $_.Tag -eq $Target.Tag
                }
                if ($null -eq $Release) { continue }
                $TargetAssets = @(
                    foreach ($Asset in $Release.Assets) {
                        if ($Asset.Name -notlike $Target.FilterPattern) { continue }
                        $Type = Get-AssetType -AssetName $Asset.Name
                        if ($null -eq $Type) { continue }
                        [UpdateAsset]::new($App, $Target, $Asset, $Type, $DownloadDirectory)
                    }
                )
                if ($TargetAssets.Count -eq 0) {
                    Write-UIMessage -UIKey "NoTargetAsset" -FormatArguments $Target.Repository, $Target.AssetFilter
                }
                $TargetAssets
            }
        )
        if ($MatchedAssets.Count -eq 0) { continue }
        $PreferredAssets = @($MatchedAssets | Where-Object { $_.Target.Preferred })
        $CandidateAssets = if ($PreferredAssets.Count -gt 0) { $PreferredAssets } else { $MatchedAssets }
        $CandidateAssets | Sort-Object -Property { $_.Asset.UpdatedAt } -Descending | Select-Object -First 1
    }
}

function Select-ApplicableAsset {
    param ([Parameter(Mandatory)] [UpdateAsset[]]$UpdateAssets)

    foreach ($UpdateAsset in $UpdateAssets) {
        $App = $UpdateAsset.App
        $Target = $UpdateAsset.Target
        $UpdatedAt = $UpdateAsset.Asset.UpdatedAt
        $ThresholdTime = [DateTime]::MinValue
        $InstalledExecutable = Get-Item -LiteralPath $App.ExecutablePath -ErrorAction SilentlyContinue
        if ($null -ne $InstalledExecutable) {
            $ThresholdTime = $InstalledExecutable.LastWriteTime.AddMinutes($UpdateRules.LocalTimestampOffsetMinutes)
        }
        $IsApplicable = $UpdateRules.ForceUpdate -or $Target.Force -or $UpdatedAt -gt $ThresholdTime
        if ($IsApplicable) {
            Write-UIMessage -UIKey "SelectedAsset" -FormatArguments $App.Name, $Target.Repository -NoNewline
        } else {
            Write-UIMessage -UIKey "NoNewerAsset" -FormatArguments $Target.Repository, $UpdatedAt -NoNewline
        }
        if ($Target.Preferred) { Write-UIMessage -UIKey "PreferredLabel" -NoNewline }
        if ($Target.Force) { Write-UIMessage -UIKey "ForceLabel" -NoNewline }
        Write-UIMessage -UIKey "EndLine"
        if (-not $IsApplicable) { continue }
        Write-UIMessage -UIKey "SelectedAssetItem" -FormatArguments $UpdateAsset.Asset.Name, $UpdatedAt
        $UpdateAsset
    }
}

function Save-Asset {
    param ([Parameter(Mandatory)] [UpdateAsset[]]$UpdateAssets)

    $null = Remove-DownloadDirectory
    foreach ($UpdateAsset in $UpdateAssets) {
        $null = New-Item -ItemType Directory -Path $UpdateAsset.AppDownloadDirectory -Force
        Write-UIMessage -UIKey "DownloadItem" -FormatArguments $UpdateAsset.App.Name, $UpdateAsset.Asset.Name -NoNewline
        $CurlErrorMessage = & $CurlExecutablePath @CurlOptions --output $UpdateAsset.DownloadFilePath $UpdateAsset.Asset.DownloadUrl
        if ($LASTEXITCODE -ne 0) {
            Write-UIMessage -UIKey "StatusFail"
            Write-UIMessage -UIKey "DownloadFail" -FormatArguments "$CurlErrorMessage"
            continue
        }
        Write-UIMessage -UIKey "StatusOk"
        $UpdateAsset
    }
}

function Select-VerifiedAsset {
    param ([Parameter(Mandatory)] [UpdateAsset[]]$UpdateAssets)

    foreach ($UpdateAsset in $UpdateAssets) {
        Write-UIMessage -UIKey "VerifyItem" -FormatArguments $UpdateAsset.App.Name, $UpdateAsset.Asset.Name
        $FileHash = Get-FileHash -LiteralPath $UpdateAsset.DownloadFilePath -Algorithm SHA256
        $CalculatedDigest = "sha256:$($FileHash.Hash.ToLowerInvariant())"
        Write-UIMessage -UIKey "VerifyItemDigest" -FormatArguments $CalculatedDigest -NoNewline
        if ([string]::IsNullOrEmpty($UpdateAsset.Asset.Digest)) {
            Write-UIMessage -UIKey "DigestNotProvided"
        } elseif ($CalculatedDigest -eq $UpdateAsset.Asset.Digest) {
            Write-UIMessage -UIKey "DigestMatch"
        } else {
            Write-UIMessage -UIKey "DigestMismatch"
            continue
        }
        $UpdateAsset
    }
}

function Expand-AssetArchive {
    param ([Parameter(Mandatory)] [UpdateAsset[]]$UpdateAssets)

    foreach ($UpdateAsset in $UpdateAssets) {
        if ($UpdateAsset.Type -eq [AssetType]::Archive) {
            Write-UIMessage -UIKey "ExtractItem" -FormatArguments $UpdateAsset.App.Name, $UpdateAsset.Asset.Name -NoNewline
            $null = New-Item -ItemType Directory -Path $UpdateAsset.ExtractDirectory -Force
            $null = & $TarExecutablePath -x -f $UpdateAsset.DownloadFilePath -C $UpdateAsset.ExtractDirectory
            if ($LASTEXITCODE -ne 0) {
                Write-UIMessage -UIKey "StatusFail"
                continue
            }
            Write-UIMessage -UIKey "StatusOk"
        }
        $UpdateAsset
    }
}

function Remove-InstalledItem {
    param ([Parameter(Mandatory)] [string]$Directory)

    try {
        $InstalledItems = @(Get-ChildItem -LiteralPath $Directory -Force -ErrorAction Stop)
    } catch {
        Write-UIMessage -UIKey "RemoveFail" -FormatArguments (Split-Path -Path $Directory -Leaf), $_.Exception.Message
        return 1
    }
    $FailureCount = 0
    foreach ($InstalledItem in $InstalledItems) {
        $ItemPath = $InstalledItem.FullName
        $RelativePath = $ItemPath.Substring($BaseDirectory.Length + 1)
        if ($ItemPath -eq $UpdateDirectory -or (Test-ExcludedName -Name $InstalledItem.Name)) {
            Write-UIMessage -UIKey "SkipExcluded" -FormatArguments $RelativePath
            continue
        }
        if (Test-PathUnderDirectory -Path $UpdateDirectory -Directory $ItemPath) {
            $FailureCount += Remove-InstalledItem -Directory $ItemPath
            continue
        }
        try {
            Remove-Item -LiteralPath $ItemPath -Recurse -Force -ErrorAction Stop
        } catch {
            Write-UIMessage -UIKey "RemoveFail" -FormatArguments $RelativePath, $_.Exception.Message
            $FailureCount++
        }
    }
    return $FailureCount
}

function Install-Executable {
    param ([Parameter(Mandatory)] [UpdateAsset]$UpdateAsset)

    $DestinationPath = Join-Path -Path $BaseDirectory -ChildPath $UpdateAsset.Asset.Name
    Move-Item -LiteralPath $UpdateAsset.DownloadFilePath -Destination $DestinationPath -Force -ErrorAction Stop
    Write-UIMessage -UIKey "Moved" -FormatArguments $UpdateAsset.Asset.Name
    (Get-Item -LiteralPath $DestinationPath -ErrorAction Stop).LastWriteTime = $UpdateAsset.Asset.UpdatedAt
    Write-UIMessage -UIKey "TimestampSet" -FormatArguments $UpdateAsset.Asset.UpdatedAt
}

function Install-ExtractedItem {
    param ([Parameter(Mandatory)] [UpdateAsset]$UpdateAsset)

    $InstallSourceDirectory = $UpdateAsset.ExtractDirectory
    $ExtractedItems = @(Get-ChildItem -LiteralPath $InstallSourceDirectory)
    if ($ExtractedItems.Count -eq 1 -and $ExtractedItems[0].PSIsContainer) {
        $InstallSourceDirectory = $ExtractedItems[0].FullName
    }

    $InstallFilters = $UpdateAsset.App.InstallFilters
    if ($InstallFilters.Count -gt 0) {
        $MovedUIKey = "MovedFiltered"
        $InstallItems = @(
            foreach ($InstallFilter in $InstallFilters) {
                Get-ChildItem -LiteralPath $InstallSourceDirectory -Filter $InstallFilter
            }
        )
    } else {
        $MovedUIKey = "MovedFullStructure"
        $InstallItems = @(Get-ChildItem -LiteralPath $InstallSourceDirectory)
    }
    foreach ($InstallItem in $InstallItems) {
        $DestinationPath = Join-Path -Path $BaseDirectory -ChildPath $InstallItem.Name
        if (Test-Path -LiteralPath $DestinationPath) {
            Remove-Item -LiteralPath $DestinationPath -Recurse -Force -ErrorAction Stop
        }
        Move-Item -LiteralPath $InstallItem.FullName -Destination $DestinationPath -Force -ErrorAction Stop
        Write-UIMessage -UIKey $MovedUIKey -FormatArguments $InstallItem.Name
    }
}

function Test-FullUpdate {
    param (
        [Parameter(Mandatory)] [App[]]$Apps,
        [Parameter(Mandatory)] [App[]]$InstallableApps
    )

    if (@($Apps | Where-Object { $_ -notin $InstallableApps }).Count -eq 0) { return $true }
    foreach ($App in $Apps) {
        if (Test-Path -LiteralPath $App.ExecutablePath) { return $false }
    }
    return $true
}

function Install-Asset {
    param (
        [Parameter(Mandatory)] [UpdateAsset[]]$UpdateAssets,
        [switch]$FullUpdate
    )

    $FailureCount = 0
    if ($FullUpdate) {
        Write-UIMessage -UIKey "FullUpdate"
        Write-UIMessage -UIKey "RemovePreviousInstall" -FormatArguments $BaseDirectory
        $FailureCount += Remove-InstalledItem -Directory $BaseDirectory
    } else {
        Write-UIMessage -UIKey "PartialUpdate"
    }
    Write-UIMessage -UIKey "InstallAssets"
    foreach ($UpdateAsset in $UpdateAssets) {
        try {
            if ($UpdateAsset.Type -eq [AssetType]::Executable) {
                Write-UIMessage -UIKey "InstallExecutableItem" -FormatArguments $UpdateAsset.Asset.Name
                Install-Executable -UpdateAsset $UpdateAsset
            } else {
                Write-UIMessage -UIKey "InstallArchiveItem" -FormatArguments $UpdateAsset.Asset.Name
                Install-ExtractedItem -UpdateAsset $UpdateAsset
            }
        } catch {
            Write-UIMessage -UIKey "InstallItemFail" -FormatArguments $_.Exception.Message
            $FailureCount++
        }
    }
    return $FailureCount
}

function Remove-DownloadDirectory {
    if (-not (Test-Path -LiteralPath $DownloadDirectory -PathType Container)) { return $false }
    Remove-Item -LiteralPath $DownloadDirectory -Recurse -Force
    return $true
}

function Clear-AppCache {
    param ([switch]$FullUpdate)

    if (-not $Settings.AppCache.Clear) {
        Write-UIMessage -UIKey "CacheClearOff"
        return
    }
    if (-not $FullUpdate) {
        if (-not $Settings.AppCache.ClearOnPartialUpdate) {
            Write-UIMessage -UIKey "CacheClearSkipped"
            return
        }
        Write-UIMessage -UIKey "CacheClearOnPartialUpdate"
    }
    foreach ($AppCacheDirectory in $AppCacheDirectories) {
        if (-not (Test-Path -LiteralPath $AppCacheDirectory -PathType Container)) { continue }
        $AppCacheDirectoryName = Split-Path -Path $AppCacheDirectory -Leaf
        try {
            Get-ChildItem -LiteralPath $AppCacheDirectory -Force | Remove-Item -Recurse -Force
        } catch {
            Write-UIMessage -UIKey "CacheClearFail" -FormatArguments $AppCacheDirectoryName, $_.Exception.Message
            continue
        }
        Write-UIMessage -UIKey "CacheCleared" -FormatArguments $AppCacheDirectoryName
    }
}

function Invoke-Update {
    $Apps = @(Get-ConfiguredApp)
    if (-not (Test-Path -LiteralPath $BaseDirectory -PathType Container)) {
        throw [UpdateException]::new("NoBaseDirectory", $BaseDirectory)
    }
    if (-not (Test-Path -LiteralPath $UpdateDirectory -PathType Container)) {
        throw [UpdateException]::new("NoUpdateDirectory", $UpdateDirectory)
    }
    if (Test-ProtectedDirectory -Directory $BaseDirectory) {
        throw [UpdateException]::new("ProtectedBaseDirectory", $BaseDirectory)
    }
    foreach ($AppCacheDirectory in $AppCacheDirectories) {
        if (Test-ProtectedDirectory -Directory $AppCacheDirectory) {
            throw [UpdateException]::new("ProtectedCacheDirectory", $AppCacheDirectory)
        }
    }
    if (-not (Confirm-FirstInstall -Apps $Apps)) { return }
    $ReleaseTargets = @(
        $Apps.UpdateTargets |
            Where-Object {
                -not [string]::IsNullOrWhiteSpace($_.Repository) -and -not [string]::IsNullOrWhiteSpace($_.Tag)
            } |
            Sort-Object -Property Repository, Tag -Unique
    )
    if ($ReleaseTargets.Count -eq 0) { throw [UpdateException]::new("NoUpdateTargets") }

    Write-UIMessage -UIKey "StepFetchMetadata"
    $Releases = @(Get-Release -Targets $ReleaseTargets)
    if ($Releases.Count -eq 0) { throw [UpdateException]::new("NoMetadata") }
    Write-UIMessage -UIKey "FetchedReleases"
    foreach ($Release in $Releases) {
        Write-UIMessage -UIKey "FetchedReleaseItem" -FormatArguments $Release.Repository, $Release.Tag
    }

    Write-UIMessage -UIKey "StepSelectAssets"
    $CandidateAssets = @(Select-CandidateAsset -Apps $Apps -Releases $Releases)
    if ($CandidateAssets.Count -eq 0) { throw [UpdateException]::new("NoMatchedAssets") }
    $ApplicableAssets = @(Select-ApplicableAsset -UpdateAssets $CandidateAssets)
    if ($ApplicableAssets.Count -eq 0) {
        Write-UIMessage -UIKey "NoUpdateRequired"
        return
    }

    Write-UIMessage -UIKey "StepDownload"
    try {
        $DownloadedAssets = @(Save-Asset -UpdateAssets $ApplicableAssets)
        if ($DownloadedAssets.Count -eq 0) { throw [UpdateException]::new("NoDownloadedAssets") }
        Write-UIMessage -UIKey "StepVerify"
        $VerifiedAssets = @(Select-VerifiedAsset -UpdateAssets $DownloadedAssets)
        if ($VerifiedAssets.Count -eq 0) { throw [UpdateException]::new("NoVerifiedAssets") }
        Write-UIMessage -UIKey "StepExtract"
        $InstallableAssets = @(Expand-AssetArchive -UpdateAssets $VerifiedAssets)
        if ($InstallableAssets.Count -eq 0) { throw [UpdateException]::new("NoExtractedAssets") }
        Write-UIMessage -UIKey "StepInstall"
        $IsFullUpdate = Test-FullUpdate -Apps $Apps -InstallableApps $InstallableAssets.App
        # A full update removes the files of all apps.
        $AppsToStop = if ($IsFullUpdate) { $Apps } else { $InstallableAssets.App }
        $AppProcesses = @(Get-AppProcess -Apps $AppsToStop)
        if ($AppProcesses.Count -gt 0 -and -not (Stop-AppProcess -AppProcesses $AppProcesses)) {
            return
        }
        $InstallFailureCount = Install-Asset -UpdateAssets $InstallableAssets -FullUpdate:$IsFullUpdate
    } finally {
        Write-UIMessage -UIKey "StepRemoveDownload"
        $DownloadDirectoryName = Split-Path -Path $DownloadDirectory -Leaf
        # An exception thrown in a finally block replaces the exception being propagated.
        try {
            if (Remove-DownloadDirectory) {
                Write-UIMessage -UIKey "RemovedDownloadDirectory" -FormatArguments $DownloadDirectoryName
            }
        } catch {
            Write-UIMessage -UIKey "RemoveDownloadFail" -FormatArguments $DownloadDirectoryName, $_.Exception.Message
        }
    }
    if ($InstallFailureCount -gt 0) { throw [UpdateException]::new("InstallFail", $InstallFailureCount) }

    Write-UIMessage -UIKey "StepClearCache"
    Clear-AppCache -FullUpdate:$IsFullUpdate
    if ($Settings.StartMenu.Create) {
        $StartMenuScriptPath = Join-Path -Path $PSScriptRoot -ChildPath $Settings.StartMenu.Script
        & $StartMenuScriptPath
    }
    Write-UIMessage -UIKey "RunCompleted"
}

try {
    $Settings = Import-JsonFile -FilePath (Join-Path -Path $PSScriptRoot -ChildPath "settings.json")
    $UITemplates = Import-JsonFile -FilePath (Join-Path -Path $PSScriptRoot -ChildPath "ui.json")
    Assert-SettingSchema -Settings $Settings
    $UpdateRules = $Settings.UpdateRules
    $BaseDirectory = Resolve-ConfiguredPath -Path $Settings.Paths.BaseDirectory
    $UpdateDirectory = Resolve-ConfiguredPath -Path $Settings.Paths.UpdateDirectory
    $DownloadDirectory = Join-Path -Path $UpdateDirectory -ChildPath "download"
    $CurlExecutablePath = Join-Path -Path $env:SystemRoot -ChildPath "System32\curl.exe"
    $CurlOptions = @(
        "--silent", "--show-error", "--location", "--proto", "=https", "--fail", "--stderr", "-",
        "--connect-timeout", $Settings.Download.ConnectTimeoutSeconds,
        "--speed-limit", $Settings.Download.LowSpeedLimitBytesPerSecond,
        "--speed-time", $Settings.Download.LowSpeedTimeSeconds
    )
    $TarExecutablePath = Join-Path -Path $env:SystemRoot -ChildPath "System32\tar.exe"
    $AppCacheDirectories = @(
        foreach ($Directory in $Settings.AppCache.Directories) {
            Resolve-ConfiguredPath -Path $Directory
        }
    )
    $ProgressPreference = $Settings.ProgressPreference
} catch {
    Write-Host " [X] $($_.Exception.Message)" -ForegroundColor Red
    $null = Read-Host
    exit 1
}

try {
    Invoke-Update
} catch [UpdateException] {
    Write-UIMessage -UIKey $_.Exception.UIKey -FormatArguments $_.Exception.FormatArguments
    Exit-Script -Fail
} catch {
    $ScriptFileName = [System.IO.Path]::GetFileName($_.InvocationInfo.ScriptName)
    Write-UIMessage -UIKey "UnexpectedFail" -FormatArguments $_.Exception.Message, $ScriptFileName, $_.InvocationInfo.ScriptLineNumber
    Exit-Script -Fail
}
Exit-Script
