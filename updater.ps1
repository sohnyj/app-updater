#Requires -Version 5.1

$ErrorActionPreference = "Stop"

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
    [Nullable[DateTime]]$ExecutableLastWriteTime
    [string]$ProcessName
    [string[]]$InstallFilters
    [UpdateTarget[]]$UpdateTargets

    App([string]$Name, [PSCustomObject]$Definition, [string]$BaseDirectory, [UpdateTarget[]]$UpdateTargets) {
        $this.Name = $Name
        $this.ExecutablePath = Join-Path -Path $BaseDirectory -ChildPath $Definition.Executable
        $this.ProcessName = [System.IO.Path]::GetFileNameWithoutExtension($Definition.Executable)
        $this.InstallFilters = $Definition.InstallFilters
        $this.UpdateTargets = $UpdateTargets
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
        $this.Digest = $ApiAsset.digest
        $this.UpdatedAt = [DateTime]::Parse(
            $ApiAsset.updated_at,
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::AssumeUniversal
        )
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

function Write-UIMessage {
    param (
        [Parameter(Mandatory)] [string]$UIKey,
        [object[]]$FormatArguments,
        [switch]$NoNewline
    )

    $UITemplate = $UITemplates.$UIKey
    $DisplayText = $UITemplate.Template
    if ($FormatArguments.Count -gt 0) {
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
    param (
        [Parameter(Mandatory)] [string]$Name,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$ExcludedNames
    )

    return $ExcludedNames -contains $Name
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
    param (
        [Parameter(Mandatory)] [PSCustomObject]$AppDefinitions,
        [Parameter(Mandatory)] [string]$BaseDirectory
    )

    foreach ($AppProperty in $AppDefinitions.PSObject.Properties) {
        $AppName = $AppProperty.Name
        $Definition = $AppProperty.Value
        if ([string]::IsNullOrWhiteSpace($Definition.Executable)) {
            throw [UpdateException]::new("NoExecutable", $AppName)
        }
        $UpdateTargets = @(
            foreach ($TargetDefinition in $Definition.UpdateTargets) {
                $Repository = $TargetDefinition.Repository
                if ([string]::IsNullOrWhiteSpace($Repository)) {
                    Write-UIMessage -UIKey "EmptyRepository" -FormatArguments $AppName
                    continue
                }
                if ([string]::IsNullOrWhiteSpace($TargetDefinition.Tag)) {
                    Write-UIMessage -UIKey "EmptyReleaseTag" -FormatArguments $Repository, $AppName
                    continue
                }
                if ([string]::IsNullOrWhiteSpace($TargetDefinition.AssetFilter)) {
                    Write-UIMessage -UIKey "EmptyAssetFilter" -FormatArguments $Repository, $AppName
                    continue
                }
                [UpdateTarget]::new($TargetDefinition)
            }
        )
        $App = [App]::new($AppName, $Definition, $BaseDirectory, $UpdateTargets)
        $InstalledExecutable = Get-Item -LiteralPath $App.ExecutablePath -ErrorAction SilentlyContinue
        if ($null -ne $InstalledExecutable) { $App.ExecutableLastWriteTime = $InstalledExecutable.LastWriteTime }
        $App
    }
}

function Confirm-FirstInstall {
    param (
        [Parameter(Mandatory)] [App[]]$Apps,
        [Parameter(Mandatory)] [string]$BaseDirectory,
        [Parameter(Mandatory)] [string]$UpdateDirectory,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$ExcludedNames
    )

    foreach ($App in $Apps) {
        if ($null -ne $App.ExecutableLastWriteTime) { return $true }
    }
    # Test-FullUpdate returns $true when no executable is installed.
    $UnknownItems = @(
        Get-ChildItem -LiteralPath $BaseDirectory -Force | Where-Object {
            $_.FullName -ne $UpdateDirectory -and -not (Test-ExcludedName -Name $_.Name -ExcludedNames $ExcludedNames)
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
    param (
        [App[]]$Apps,
        [Parameter(Mandatory)] [string]$BaseDirectory
    )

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
    param (
        [Parameter(Mandatory)] [UpdateTarget[]]$Targets,
        [Parameter(Mandatory)] [string]$LatestEndpoint,
        [Parameter(Mandatory)] [string]$TagEndpoint,
        [Parameter(Mandatory)] [int]$TimeoutSeconds
    )

    foreach ($Target in $Targets) {
        $ApiEndpointUri = if ($Target.Tag -eq "latest") {
            $LatestEndpoint -f $Target.Repository
        } else {
            $TagEndpoint -f $Target.Repository, [Uri]::EscapeDataString($Target.Tag)
        }
        try {
            $ApiRelease = Invoke-RestMethod -Uri $ApiEndpointUri -TimeoutSec $TimeoutSeconds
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
    param (
        [Parameter(Mandatory)] [string]$AssetName,
        [Parameter(Mandatory)] [PSCustomObject]$AssetTypes
    )

    foreach ($Type in [Enum]::GetValues([AssetType])) {
        foreach ($Extension in $AssetTypes."$Type") {
            if ($AssetName -like "*$Extension") { return $Type }
        }
    }
    return $null
}

function Select-CandidateAsset {
    param (
        [Parameter(Mandatory)] [App[]]$Apps,
        [Parameter(Mandatory)] [Release[]]$Releases,
        [Parameter(Mandatory)] [PSCustomObject]$AssetTypes,
        [Parameter(Mandatory)] [string]$DownloadDirectory
    )

    foreach ($App in $Apps) {
        $MatchedAssets = @(
            foreach ($Target in $App.UpdateTargets) {
                $Release = $Releases | Where-Object {
                    $_.Repository -eq $Target.Repository -and $_.Tag -eq $Target.Tag
                }
                if ($null -eq $Release) { continue }
                $TargetAssets = @(
                    foreach ($Asset in $Release.Assets) {
                        if ($Asset.Name -notlike $Target.FilterPattern) { continue }
                        $Type = Get-AssetType -AssetName $Asset.Name -AssetTypes $AssetTypes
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
    param (
        [Parameter(Mandatory)] [UpdateAsset[]]$UpdateAssets,
        [Parameter(Mandatory)] [int]$LocalTimestampOffsetMinutes,
        [switch]$ForceUpdate
    )

    foreach ($UpdateAsset in $UpdateAssets) {
        $App = $UpdateAsset.App
        $Target = $UpdateAsset.Target
        $UpdatedAt = $UpdateAsset.Asset.UpdatedAt
        $ThresholdTime = [DateTime]::MinValue
        if ($null -ne $App.ExecutableLastWriteTime) {
            $ThresholdTime = $App.ExecutableLastWriteTime.AddMinutes($LocalTimestampOffsetMinutes)
        }
        $IsApplicable = $ForceUpdate -or $Target.Force -or $UpdatedAt -gt $ThresholdTime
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
    param (
        [Parameter(Mandatory)] [UpdateAsset[]]$UpdateAssets,
        [Parameter(Mandatory)] [string]$DownloadDirectory,
        [Parameter(Mandatory)] [int]$ConnectTimeoutSeconds,
        [Parameter(Mandatory)] [int]$LowSpeedLimitBytesPerSecond,
        [Parameter(Mandatory)] [int]$LowSpeedTimeSeconds
    )

    $CurlExecutablePath = Join-Path -Path ([Environment]::SystemDirectory) -ChildPath "curl.exe"
    $CurlOptions = @(
        "--silent", "--show-error", "--location", "--proto", "=https", "--fail", "--stderr", "-",
        "--connect-timeout", $ConnectTimeoutSeconds,
        "--speed-limit", $LowSpeedLimitBytesPerSecond,
        "--speed-time", $LowSpeedTimeSeconds
    )
    $null = Remove-DownloadDirectory -DownloadDirectory $DownloadDirectory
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

function Get-InstallItem {
    param ([Parameter(Mandatory)] [UpdateAsset]$UpdateAsset)

    $InstallSourceDirectory = $UpdateAsset.ExtractDirectory
    $ExtractedItems = @(Get-ChildItem -LiteralPath $InstallSourceDirectory)
    if ($ExtractedItems.Count -eq 1 -and $ExtractedItems[0].PSIsContainer) {
        $InstallSourceDirectory = $ExtractedItems[0].FullName
    }

    $InstallFilters = $UpdateAsset.App.InstallFilters
    if ($InstallFilters.Count -eq 0) {
        Get-ChildItem -LiteralPath $InstallSourceDirectory
        return
    }
    $MatchedItems = @(
        foreach ($InstallFilter in $InstallFilters) {
            Get-ChildItem -LiteralPath $InstallSourceDirectory -Filter $InstallFilter
        }
    )
    # An item can match several filters.
    $MatchedItems | Sort-Object -Property FullName -Unique
}

function Expand-AssetArchive {
    param ([Parameter(Mandatory)] [UpdateAsset[]]$UpdateAssets)

    $TarExecutablePath = Join-Path -Path ([Environment]::SystemDirectory) -ChildPath "tar.exe"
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
            # A full update removes the previous installation before installing.
            if (@(Get-InstallItem -UpdateAsset $UpdateAsset).Count -eq 0) {
                Write-UIMessage -UIKey "NoInstallItem" -FormatArguments $UpdateAsset.Asset.Name
                continue
            }
        }
        $UpdateAsset
    }
}

function Remove-InstalledItem {
    param (
        [Parameter(Mandatory)] [string]$Directory,
        [Parameter(Mandatory)] [string]$BaseDirectory,
        [Parameter(Mandatory)] [string]$UpdateDirectory,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$ExcludedNames
    )

    try {
        $InstalledItems = @(Get-ChildItem -LiteralPath $Directory -Force -ErrorAction Stop)
    } catch {
        Write-UIMessage -UIKey "RemoveFail" -FormatArguments (Split-Path -Path $Directory -Leaf), $_.Exception.Message
        return 1
    }
    $RemoveParameters = @{
        BaseDirectory   = $BaseDirectory
        UpdateDirectory = $UpdateDirectory
        ExcludedNames   = $ExcludedNames
    }
    $FailureCount = 0
    foreach ($InstalledItem in $InstalledItems) {
        $ItemPath = $InstalledItem.FullName
        $RelativePath = $ItemPath.Substring($BaseDirectory.Length + 1)
        if ($ItemPath -eq $UpdateDirectory -or (Test-ExcludedName -Name $InstalledItem.Name -ExcludedNames $ExcludedNames)) {
            Write-UIMessage -UIKey "SkipExcluded" -FormatArguments $RelativePath
            continue
        }
        if (Test-PathUnderDirectory -Path $UpdateDirectory -Directory $ItemPath) {
            $FailureCount += Remove-InstalledItem -Directory $ItemPath @RemoveParameters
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
    param (
        [Parameter(Mandatory)] [UpdateAsset]$UpdateAsset,
        [Parameter(Mandatory)] [string]$BaseDirectory
    )

    $DestinationPath = Join-Path -Path $BaseDirectory -ChildPath $UpdateAsset.Asset.Name
    Move-Item -LiteralPath $UpdateAsset.DownloadFilePath -Destination $DestinationPath -Force -ErrorAction Stop
    Write-UIMessage -UIKey "Moved" -FormatArguments $UpdateAsset.Asset.Name
    (Get-Item -LiteralPath $DestinationPath -ErrorAction Stop).LastWriteTime = $UpdateAsset.Asset.UpdatedAt
    Write-UIMessage -UIKey "TimestampSet" -FormatArguments $UpdateAsset.Asset.UpdatedAt
}

function Install-ExtractedItem {
    param (
        [Parameter(Mandatory)] [UpdateAsset]$UpdateAsset,
        [Parameter(Mandatory)] [string]$BaseDirectory,
        [Parameter(Mandatory)] [string]$UpdateDirectory
    )

    $MovedUIKey = if ($UpdateAsset.App.InstallFilters.Count -gt 0) { "MovedFiltered" } else { "MovedFullStructure" }
    $InstallItems = @(Get-InstallItem -UpdateAsset $UpdateAsset)
    foreach ($InstallItem in $InstallItems) {
        $DestinationPath = Join-Path -Path $BaseDirectory -ChildPath $InstallItem.Name
        if ($DestinationPath -eq $UpdateDirectory -or (Test-PathUnderDirectory -Path $UpdateDirectory -Directory $DestinationPath)) {
            Write-UIMessage -UIKey "SkipExcluded" -FormatArguments $InstallItem.Name
            continue
        }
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
        if ($null -ne $App.ExecutableLastWriteTime) { return $false }
    }
    return $true
}

function Install-Asset {
    param (
        [Parameter(Mandatory)] [UpdateAsset[]]$UpdateAssets,
        [Parameter(Mandatory)] [string]$BaseDirectory,
        [Parameter(Mandatory)] [string]$UpdateDirectory,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$ExcludedNames,
        [switch]$FullUpdate
    )

    $FailureCount = 0
    if ($FullUpdate) {
        Write-UIMessage -UIKey "FullUpdate"
        Write-UIMessage -UIKey "RemovePreviousInstall" -FormatArguments $BaseDirectory
        $RemoveParameters = @{
            Directory       = $BaseDirectory
            BaseDirectory   = $BaseDirectory
            UpdateDirectory = $UpdateDirectory
            ExcludedNames   = $ExcludedNames
        }
        $FailureCount += Remove-InstalledItem @RemoveParameters
    } else {
        Write-UIMessage -UIKey "PartialUpdate"
    }
    Write-UIMessage -UIKey "InstallAssets"
    foreach ($UpdateAsset in $UpdateAssets) {
        try {
            if ($UpdateAsset.Type -eq [AssetType]::Executable) {
                Write-UIMessage -UIKey "InstallExecutableItem" -FormatArguments $UpdateAsset.Asset.Name
                Install-Executable -UpdateAsset $UpdateAsset -BaseDirectory $BaseDirectory
            } else {
                Write-UIMessage -UIKey "InstallArchiveItem" -FormatArguments $UpdateAsset.Asset.Name
                Install-ExtractedItem -UpdateAsset $UpdateAsset -BaseDirectory $BaseDirectory -UpdateDirectory $UpdateDirectory
            }
        } catch {
            Write-UIMessage -UIKey "InstallItemFail" -FormatArguments $_.Exception.Message
            $FailureCount++
        }
    }
    return $FailureCount
}

function Remove-DownloadDirectory {
    param ([Parameter(Mandatory)] [string]$DownloadDirectory)

    if (-not (Test-Path -LiteralPath $DownloadDirectory -PathType Container)) { return $false }
    Remove-Item -LiteralPath $DownloadDirectory -Recurse -Force
    return $true
}

function Clear-AppCache {
    param (
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Directories,
        [switch]$Clear,
        [switch]$ClearOnPartialUpdate,
        [switch]$FullUpdate
    )

    if (-not $Clear) {
        Write-UIMessage -UIKey "CacheClearOff"
        return
    }
    if (-not $FullUpdate) {
        if (-not $ClearOnPartialUpdate) {
            Write-UIMessage -UIKey "CacheClearSkipped"
            return
        }
        Write-UIMessage -UIKey "CacheClearOnPartialUpdate"
    }
    foreach ($AppCacheDirectory in $Directories) {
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
    param (
        [Parameter(Mandatory)] [PSCustomObject]$Settings,
        [Parameter(Mandatory)] [string]$BaseDirectory,
        [Parameter(Mandatory)] [string]$UpdateDirectory,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$AppCacheDirectories
    )

    $UpdateRules = $Settings.UpdateRules
    $DownloadDirectory = Join-Path -Path $UpdateDirectory -ChildPath "download"
    $Apps = Get-ConfiguredApp -AppDefinitions $Settings.Apps -BaseDirectory $BaseDirectory
    if (-not (Test-Path -LiteralPath $BaseDirectory -PathType Container)) {
        throw [UpdateException]::new("NoBaseDirectory", $BaseDirectory)
    }
    if (-not (Test-Path -LiteralPath $UpdateDirectory -PathType Container)) {
        throw [UpdateException]::new("NoUpdateDirectory", $UpdateDirectory)
    }
    if ($UpdateDirectory -eq $BaseDirectory) {
        throw [UpdateException]::new("SameUpdateDirectory", $UpdateDirectory)
    }
    if (Test-ProtectedDirectory -Directory $BaseDirectory) {
        throw [UpdateException]::new("ProtectedBaseDirectory", $BaseDirectory)
    }
    foreach ($AppCacheDirectory in $AppCacheDirectories) {
        if (Test-ProtectedDirectory -Directory $AppCacheDirectory) {
            throw [UpdateException]::new("ProtectedCacheDirectory", $AppCacheDirectory)
        }
    }
    $ConfirmParameters = @{
        Apps            = $Apps
        BaseDirectory   = $BaseDirectory
        UpdateDirectory = $UpdateDirectory
        ExcludedNames   = $UpdateRules.ExcludedNames
    }
    if (-not (Confirm-FirstInstall @ConfirmParameters)) { return }
    $ReleaseTargets = @($Apps.UpdateTargets | Sort-Object -Property Repository, Tag -Unique)
    if ($ReleaseTargets.Count -eq 0) { throw [UpdateException]::new("NoUpdateTargets") }

    Write-UIMessage -UIKey "StepFetchMetadata"
    $ReleaseParameters = @{
        Targets        = $ReleaseTargets
        LatestEndpoint = $Settings.Api.LatestEndpoint
        TagEndpoint    = $Settings.Api.TagEndpoint
        TimeoutSeconds = $Settings.Api.TimeoutSeconds
    }
    $Releases = Get-Release @ReleaseParameters
    if ($Releases.Count -eq 0) { throw [UpdateException]::new("NoMetadata") }
    Write-UIMessage -UIKey "FetchedReleases"
    foreach ($Release in $Releases) {
        Write-UIMessage -UIKey "FetchedReleaseItem" -FormatArguments $Release.Repository, $Release.Tag
    }

    Write-UIMessage -UIKey "StepSelectAssets"
    $CandidateParameters = @{
        Apps              = $Apps
        Releases          = $Releases
        AssetTypes        = $UpdateRules.AssetTypes
        DownloadDirectory = $DownloadDirectory
    }
    $CandidateAssets = Select-CandidateAsset @CandidateParameters
    if ($CandidateAssets.Count -eq 0) { throw [UpdateException]::new("NoMatchedAssets") }
    # Apps without update targets are skipped by configuration.
    $UnmatchedApps = @($Apps | Where-Object { $_.UpdateTargets.Count -gt 0 -and $_ -notin $CandidateAssets.App })
    $ApplicableParameters = @{
        UpdateAssets                = $CandidateAssets
        LocalTimestampOffsetMinutes = $UpdateRules.LocalTimestampOffsetMinutes
        ForceUpdate                 = $UpdateRules.ForceUpdate
    }
    $ApplicableAssets = Select-ApplicableAsset @ApplicableParameters
    if ($ApplicableAssets.Count -eq 0) {
        if ($UnmatchedApps.Count -gt 0) {
            Write-UIMessage -UIKey "AppsNotUpdated" -FormatArguments ($UnmatchedApps.Name -join ", ")
        } else {
            Write-UIMessage -UIKey "NoUpdateRequired"
        }
        return
    }

    Write-UIMessage -UIKey "StepDownload"
    try {
        $SaveParameters = @{
            UpdateAssets                = $ApplicableAssets
            DownloadDirectory           = $DownloadDirectory
            ConnectTimeoutSeconds       = $Settings.Download.ConnectTimeoutSeconds
            LowSpeedLimitBytesPerSecond = $Settings.Download.LowSpeedLimitBytesPerSecond
            LowSpeedTimeSeconds         = $Settings.Download.LowSpeedTimeSeconds
        }
        $DownloadedAssets = Save-Asset @SaveParameters
        if ($DownloadedAssets.Count -eq 0) { throw [UpdateException]::new("NoDownloadedAssets") }
        Write-UIMessage -UIKey "StepVerify"
        $VerifiedAssets = Select-VerifiedAsset -UpdateAssets $DownloadedAssets
        if ($VerifiedAssets.Count -eq 0) { throw [UpdateException]::new("NoVerifiedAssets") }
        Write-UIMessage -UIKey "StepExtract"
        $InstallableAssets = Expand-AssetArchive -UpdateAssets $VerifiedAssets
        if ($InstallableAssets.Count -eq 0) { throw [UpdateException]::new("NoExtractedAssets") }
        Write-UIMessage -UIKey "StepInstall"
        $IsFullUpdate = Test-FullUpdate -Apps $Apps -InstallableApps $InstallableAssets.App
        # A full update removes the files of all apps.
        $AppsToStop = if ($IsFullUpdate) { $Apps } else { $InstallableAssets.App }
        $AppProcesses = Get-AppProcess -Apps $AppsToStop -BaseDirectory $BaseDirectory
        if ($AppProcesses.Count -gt 0 -and -not (Stop-AppProcess -AppProcesses $AppProcesses)) {
            return
        }
        $InstallParameters = @{
            UpdateAssets    = $InstallableAssets
            BaseDirectory   = $BaseDirectory
            UpdateDirectory = $UpdateDirectory
            ExcludedNames   = $UpdateRules.ExcludedNames
            FullUpdate      = $IsFullUpdate
        }
        $InstallFailureCount = Install-Asset @InstallParameters
    } finally {
        Write-UIMessage -UIKey "StepRemoveDownload"
        $DownloadDirectoryName = Split-Path -Path $DownloadDirectory -Leaf
        # An exception thrown in a finally block replaces the exception being propagated.
        try {
            if (Remove-DownloadDirectory -DownloadDirectory $DownloadDirectory) {
                Write-UIMessage -UIKey "RemovedDownloadDirectory" -FormatArguments $DownloadDirectoryName
            }
        } catch {
            Write-UIMessage -UIKey "RemoveDownloadFail" -FormatArguments $DownloadDirectoryName, $_.Exception.Message
        }
    }
    if ($InstallFailureCount -gt 0) { throw [UpdateException]::new("InstallFail", $InstallFailureCount) }

    Write-UIMessage -UIKey "StepClearCache"
    $ClearParameters = @{
        Directories          = $AppCacheDirectories
        Clear                = $Settings.AppCache.Clear
        ClearOnPartialUpdate = $Settings.AppCache.ClearOnPartialUpdate
        FullUpdate           = $IsFullUpdate
    }
    Clear-AppCache @ClearParameters
    if ($Settings.StartMenu.Create) {
        $StartMenuScriptPath = Join-Path -Path $PSScriptRoot -ChildPath $Settings.StartMenu.Script
        & $StartMenuScriptPath
    }
    $FailedApps = $UnmatchedApps + @($ApplicableAssets.App | Where-Object { $_ -notin $InstallableAssets.App })
    if ($FailedApps.Count -gt 0) {
        Write-UIMessage -UIKey "AppsNotUpdated" -FormatArguments ($FailedApps.Name -join ", ")
    } else {
        Write-UIMessage -UIKey "RunCompleted"
    }
}

try {
    $Settings = Import-JsonFile -FilePath (Join-Path -Path $PSScriptRoot -ChildPath "settings.json")
    $UITemplates = Import-JsonFile -FilePath (Join-Path -Path $PSScriptRoot -ChildPath "ui.json")
} catch {
    Write-Host " [X] $($_.Exception.Message)" -ForegroundColor Red
    $null = Read-Host
    exit 1
}

$BaseDirectory = Resolve-ConfiguredPath -Path $Settings.Paths.BaseDirectory
$UpdateDirectory = Resolve-ConfiguredPath -Path $Settings.Paths.UpdateDirectory
$AppCacheDirectories = @(
    foreach ($Directory in $Settings.AppCache.Directories) {
        Resolve-ConfiguredPath -Path $Directory
    }
)
$ProgressPreference = $Settings.ProgressPreference

try {
    $UpdateParameters = @{
        Settings            = $Settings
        BaseDirectory       = $BaseDirectory
        UpdateDirectory     = $UpdateDirectory
        AppCacheDirectories = $AppCacheDirectories
    }
    Invoke-Update @UpdateParameters
} catch [UpdateException] {
    Write-UIMessage -UIKey $_.Exception.UIKey -FormatArguments $_.Exception.FormatArguments
    Exit-Script -Fail
} catch {
    $ScriptFileName = [System.IO.Path]::GetFileName($_.InvocationInfo.ScriptName)
    Write-UIMessage -UIKey "UnexpectedFail" -FormatArguments $_.Exception.Message, $ScriptFileName, $_.InvocationInfo.ScriptLineNumber
    Exit-Script -Fail
}
Exit-Script
