#Requires -Version 5.1

$ErrorActionPreference = "Stop"

# Data Model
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
        $this.Digest = $ApiAsset.digest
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

# Exception
class UpdateException : System.Exception {
    [string]$UiKey
    [object[]]$FormatArgs

    UpdateException([string]$UiKey) : base($UiKey) {
        $this.UiKey = $UiKey
    }

    UpdateException([string]$UiKey, [object[]]$FormatArgs) : base($UiKey) {
        $this.UiKey = $UiKey
        $this.FormatArgs = $FormatArgs
    }
}

# Configuration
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

# Console
function Write-UiMessage {
    param (
        [Parameter(Mandatory)] [string]$UiKey,
        [object[]]$FormatArgs,
        [switch]$NoNewline
    )

    $UiTemplate = $UiTemplates.$UiKey
    $DisplayText = $UiTemplate.Template
    if ($FormatArgs.Count -gt 0) {
        $DisplayText = $DisplayText -f $FormatArgs
    }
    Write-Host $DisplayText -ForegroundColor $UiTemplate.Color -NoNewline:$NoNewline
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
    Write-UiMessage -UiKey "PressEnterExit"
    $null = Read-Host
    exit $ExitCode
}

# Pipeline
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
    Write-UiMessage -UiKey "UnknownItems" -FormatArgs $BaseDirectory
    foreach ($UnknownItem in $UnknownItems) {
        Write-UiMessage -UiKey "UnknownItem" -FormatArgs $UnknownItem.Name
    }
    Write-UiMessage -UiKey "RemoveUnknownPrompt" -NoNewline
    if ((Read-Host) -notmatch "^y$") {
        Write-UiMessage -UiKey "UserCanceled"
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
    Write-UiMessage -UiKey "AppRunning"
    foreach ($AppProcess in $AppProcesses) {
        Write-UiMessage -UiKey "AppRunningItem" -FormatArgs $AppProcess.App.Name
    }
    Write-UiMessage -UiKey "AppContinuePrompt" -NoNewline
    if ((Read-Host) -notmatch "^y$") {
        Write-UiMessage -UiKey "UserCanceled"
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
    Write-UiMessage -UiKey "ProcessesStopped"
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
            Write-UiMessage -UiKey "ApiRequestFail" -FormatArgs $Target.Repository, $Target.Tag, $Reason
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
                    Write-UiMessage -UiKey "EmptyAssetFilter" -FormatArgs $Target.Repository, $App.Name
                    continue
                }
                if ([string]::IsNullOrWhiteSpace($Target.Tag)) {
                    Write-UiMessage -UiKey "EmptyReleaseTag" -FormatArgs $Target.Repository, $App.Name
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
                    Write-UiMessage -UiKey "NoTargetAsset" -FormatArgs $Target.Repository, $Target.AssetFilter
                }
                $TargetAssets
            }
        )
        if ($MatchedAssets.Count -eq 0) { continue }
        $PreferredAssets = @($MatchedAssets | Where-Object { $_.Target.Preferred })
        $EligibleAssets = if ($PreferredAssets.Count -gt 0) { $PreferredAssets } else { $MatchedAssets }
        $EligibleAssets | Sort-Object -Property { $_.Asset.UpdatedAt } -Descending | Select-Object -First 1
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
            Write-UiMessage -UiKey "SelectedAsset" -FormatArgs $App.Name, $Target.Repository -NoNewline
        } else {
            Write-UiMessage -UiKey "NoNewerAsset" -FormatArgs $Target.Repository, $UpdatedAt -NoNewline
        }
        if ($Target.Preferred) { Write-UiMessage -UiKey "PreferredLabel" -NoNewline }
        if ($Target.Force) { Write-UiMessage -UiKey "ForceLabel" -NoNewline }
        Write-UiMessage -UiKey "EndLine"
        if (-not $IsApplicable) { continue }
        Write-UiMessage -UiKey "SelectedAssetItem" -FormatArgs $UpdateAsset.Asset.Name, $UpdatedAt
        $UpdateAsset
    }
}

function Save-Asset {
    param ([Parameter(Mandatory)] [UpdateAsset[]]$UpdateAssets)

    $null = Remove-DownloadDirectory
    foreach ($UpdateAsset in $UpdateAssets) {
        $null = New-Item -ItemType Directory -Path $UpdateAsset.AppDownloadDirectory -Force
        Write-UiMessage -UiKey "DownloadItem" -FormatArgs $UpdateAsset.App.Name, $UpdateAsset.Asset.Name -NoNewline
        $CurlErrorMessage = & $CurlExecutablePath @CurlOptions --output $UpdateAsset.DownloadFilePath $UpdateAsset.Asset.DownloadUrl
        if ($LASTEXITCODE -ne 0) {
            Write-UiMessage -UiKey "StatusFail"
            Write-UiMessage -UiKey "DownloadFail" -FormatArgs "$CurlErrorMessage"
            continue
        }
        Write-UiMessage -UiKey "StatusOk"
        $UpdateAsset
    }
}

function Select-VerifiedAsset {
    param ([Parameter(Mandatory)] [UpdateAsset[]]$UpdateAssets)

    foreach ($UpdateAsset in $UpdateAssets) {
        Write-UiMessage -UiKey "VerifyItem" -FormatArgs $UpdateAsset.App.Name, $UpdateAsset.Asset.Name
        $FileHash = Get-FileHash -LiteralPath $UpdateAsset.DownloadFilePath -Algorithm SHA256
        $CalculatedDigest = "sha256:$($FileHash.Hash.ToLowerInvariant())"
        Write-UiMessage -UiKey "VerifyItemDigest" -FormatArgs $CalculatedDigest -NoNewline
        if ([string]::IsNullOrEmpty($UpdateAsset.Asset.Digest)) {
            Write-UiMessage -UiKey "DigestNotProvided"
        } elseif ($CalculatedDigest -eq $UpdateAsset.Asset.Digest) {
            Write-UiMessage -UiKey "DigestMatch"
        } else {
            Write-UiMessage -UiKey "DigestMismatch"
            continue
        }
        $UpdateAsset
    }
}

function Expand-AssetArchive {
    param ([Parameter(Mandatory)] [UpdateAsset[]]$UpdateAssets)

    foreach ($UpdateAsset in $UpdateAssets) {
        if ($UpdateAsset.Type -eq [AssetType]::Archive) {
            Write-UiMessage -UiKey "ExtractItem" -FormatArgs $UpdateAsset.App.Name, $UpdateAsset.Asset.Name -NoNewline
            $null = New-Item -ItemType Directory -Path $UpdateAsset.ExtractDirectory -Force
            $null = & $TarExecutablePath -x -f $UpdateAsset.DownloadFilePath -C $UpdateAsset.ExtractDirectory
            if ($LASTEXITCODE -ne 0) {
                Write-UiMessage -UiKey "StatusFail"
                continue
            }
            Write-UiMessage -UiKey "StatusOk"
        }
        $UpdateAsset
    }
}

function Remove-InstalledContent {
    param ([Parameter(Mandatory)] [string]$Directory)

    try {
        $InstalledItems = @(Get-ChildItem -LiteralPath $Directory -Force -ErrorAction Stop)
    } catch {
        Write-UiMessage -UiKey "RemoveFail" -FormatArgs (Split-Path -Path $Directory -Leaf), $_.Exception.Message
        return 1
    }
    $FailureCount = 0
    foreach ($InstalledItem in $InstalledItems) {
        $ItemPath = $InstalledItem.FullName
        $RelativePath = $ItemPath.Substring($BaseDirectory.Length + 1)
        if ($ItemPath -eq $UpdateDirectory -or (Test-ExcludedName -Name $InstalledItem.Name)) {
            Write-UiMessage -UiKey "SkipExcluded" -FormatArgs $RelativePath
            continue
        }
        if (Test-PathUnderDirectory -Path $UpdateDirectory -Directory $ItemPath) {
            $FailureCount += Remove-InstalledContent -Directory $ItemPath
            continue
        }
        try {
            Remove-Item -LiteralPath $ItemPath -Recurse -Force -ErrorAction Stop
        } catch {
            Write-UiMessage -UiKey "RemoveFail" -FormatArgs $RelativePath, $_.Exception.Message
            $FailureCount++
        }
    }
    return $FailureCount
}

function Install-Executable {
    param ([Parameter(Mandatory)] [UpdateAsset]$UpdateAsset)

    $DestinationPath = Join-Path -Path $BaseDirectory -ChildPath $UpdateAsset.Asset.Name
    Move-Item -LiteralPath $UpdateAsset.DownloadFilePath -Destination $DestinationPath -Force -ErrorAction Stop
    Write-UiMessage -UiKey "Moved" -FormatArgs $UpdateAsset.Asset.Name
    (Get-Item -LiteralPath $DestinationPath -ErrorAction Stop).LastWriteTime = $UpdateAsset.Asset.UpdatedAt
    Write-UiMessage -UiKey "TimestampSet" -FormatArgs $UpdateAsset.Asset.UpdatedAt
}

function Install-ExtractedContent {
    param ([Parameter(Mandatory)] [UpdateAsset]$UpdateAsset)

    $InstallSourceDirectory = $UpdateAsset.ExtractDirectory
    $ExtractedItems = @(Get-ChildItem -LiteralPath $InstallSourceDirectory)
    if ($ExtractedItems.Count -eq 1 -and $ExtractedItems[0].PSIsContainer) {
        $InstallSourceDirectory = $ExtractedItems[0].FullName
    }

    $InstallFilters = $UpdateAsset.App.InstallFilters
    if ($InstallFilters.Count -gt 0) {
        $MovedUiKey = "MovedFiltered"
        $InstallItems = @(
            foreach ($InstallFilter in $InstallFilters) {
                Get-ChildItem -LiteralPath $InstallSourceDirectory -Filter $InstallFilter
            }
        )
    } else {
        $MovedUiKey = "MovedFullStructure"
        $InstallItems = @(Get-ChildItem -LiteralPath $InstallSourceDirectory)
    }
    foreach ($InstallItem in $InstallItems) {
        $DestinationPath = Join-Path -Path $BaseDirectory -ChildPath $InstallItem.Name
        if (Test-Path -LiteralPath $DestinationPath) {
            Remove-Item -LiteralPath $DestinationPath -Recurse -Force -ErrorAction Stop
        }
        Move-Item -LiteralPath $InstallItem.FullName -Destination $DestinationPath -Force -ErrorAction Stop
        Write-UiMessage -UiKey $MovedUiKey -FormatArgs $InstallItem.Name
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
        Write-UiMessage -UiKey "FullUpdate"
        Write-UiMessage -UiKey "RemovePreviousInstall" -FormatArgs $BaseDirectory
        $FailureCount += Remove-InstalledContent -Directory $BaseDirectory
    } else {
        Write-UiMessage -UiKey "PartialUpdate"
    }
    Write-UiMessage -UiKey "InstallAssets"
    foreach ($UpdateAsset in $UpdateAssets) {
        try {
            if ($UpdateAsset.Type -eq [AssetType]::Executable) {
                Write-UiMessage -UiKey "InstallExecutableItem" -FormatArgs $UpdateAsset.Asset.Name
                Install-Executable -UpdateAsset $UpdateAsset
            } else {
                Write-UiMessage -UiKey "InstallArchiveItem" -FormatArgs $UpdateAsset.Asset.Name
                Install-ExtractedContent -UpdateAsset $UpdateAsset
            }
        } catch {
            Write-UiMessage -UiKey "InstallItemFail" -FormatArgs $_.Exception.Message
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
        Write-UiMessage -UiKey "CacheClearOff"
        return
    }
    if (-not $FullUpdate) {
        if (-not $Settings.AppCache.ClearOnPartialUpdate) {
            Write-UiMessage -UiKey "CacheClearSkipped"
            return
        }
        Write-UiMessage -UiKey "CacheClearOnPartialUpdate"
    }
    foreach ($AppCacheDirectory in $AppCacheDirectories) {
        if (-not (Test-Path -LiteralPath $AppCacheDirectory -PathType Container)) { continue }
        $AppCacheDirectoryName = Split-Path -Path $AppCacheDirectory -Leaf
        try {
            Get-ChildItem -LiteralPath $AppCacheDirectory -Force | Remove-Item -Recurse -Force
        } catch {
            Write-UiMessage -UiKey "CacheClearFail" -FormatArgs $AppCacheDirectoryName, $_.Exception.Message
            continue
        }
        Write-UiMessage -UiKey "CacheCleared" -FormatArgs $AppCacheDirectoryName
    }
}

function Invoke-Update {
    $Apps = Get-ConfiguredApp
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

    Write-UiMessage -UiKey "StepFetchMetadata"
    $Releases = Get-Release -Targets $ReleaseTargets
    if ($Releases.Count -eq 0) { throw [UpdateException]::new("NoMetadata") }
    Write-UiMessage -UiKey "FetchedReleases"
    foreach ($Release in $Releases) {
        Write-UiMessage -UiKey "FetchedReleaseItem" -FormatArgs $Release.Repository, $Release.Tag
    }

    Write-UiMessage -UiKey "StepSelectAssets"
    $CandidateAssets = Select-CandidateAsset -Apps $Apps -Releases $Releases
    if ($CandidateAssets.Count -eq 0) { throw [UpdateException]::new("NoMatchedAssets") }
    $ApplicableAssets = Select-ApplicableAsset -UpdateAssets $CandidateAssets
    if ($ApplicableAssets.Count -eq 0) {
        Write-UiMessage -UiKey "NoUpdateRequired"
        return
    }

    Write-UiMessage -UiKey "StepDownload"
    try {
        $DownloadedAssets = Save-Asset -UpdateAssets $ApplicableAssets
        if ($DownloadedAssets.Count -eq 0) { throw [UpdateException]::new("NoDownloadedAssets") }
        Write-UiMessage -UiKey "StepVerify"
        $VerifiedAssets = Select-VerifiedAsset -UpdateAssets $DownloadedAssets
        if ($VerifiedAssets.Count -eq 0) { throw [UpdateException]::new("NoVerifiedAssets") }
        Write-UiMessage -UiKey "StepExtract"
        $InstallableAssets = Expand-AssetArchive -UpdateAssets $VerifiedAssets
        if ($InstallableAssets.Count -eq 0) { throw [UpdateException]::new("NoExtractedAssets") }
        Write-UiMessage -UiKey "StepInstall"
        $IsFullUpdate = Test-FullUpdate -Apps $Apps -InstallableApps $InstallableAssets.App
        # A full update removes the files of all apps.
        $AppsToStop = if ($IsFullUpdate) { $Apps } else { $InstallableAssets.App }
        $AppProcesses = Get-AppProcess -Apps $AppsToStop
        if ($AppProcesses.Count -gt 0 -and -not (Stop-AppProcess -AppProcesses $AppProcesses)) {
            return
        }
        $InstallFailureCount = Install-Asset -UpdateAssets $InstallableAssets -FullUpdate:$IsFullUpdate
    } finally {
        Write-UiMessage -UiKey "StepRemoveDownload"
        $DownloadDirectoryName = Split-Path -Path $DownloadDirectory -Leaf
        # An exception thrown in a finally block replaces the exception being propagated.
        try {
            if (Remove-DownloadDirectory) {
                Write-UiMessage -UiKey "RemovedDownloadDirectory" -FormatArgs $DownloadDirectoryName
            }
        } catch {
            Write-UiMessage -UiKey "RemoveDownloadFail" -FormatArgs $DownloadDirectoryName, $_.Exception.Message
        }
    }
    if ($InstallFailureCount -gt 0) { throw [UpdateException]::new("InstallFail", $InstallFailureCount) }

    Write-UiMessage -UiKey "StepClearCache"
    Clear-AppCache -FullUpdate:$IsFullUpdate
    if ($Settings.StartMenu.Create) {
        $StartMenuScriptPath = Join-Path -Path $PSScriptRoot -ChildPath $Settings.StartMenu.Script
        & $StartMenuScriptPath
    }
    Write-UiMessage -UiKey "RunCompleted"
}

# Main
try {
    $Settings = Import-JsonFile -FilePath (Join-Path -Path $PSScriptRoot -ChildPath "settings.json")
    $UiTemplates = Import-JsonFile -FilePath (Join-Path -Path $PSScriptRoot -ChildPath "ui.json")
} catch {
    Write-Host " [X] $($_.Exception.Message)" -ForegroundColor Red
    $null = Read-Host
    exit 1
}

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

try {
    Invoke-Update
} catch [UpdateException] {
    Write-UiMessage -UiKey $_.Exception.UiKey -FormatArgs $_.Exception.FormatArgs
    Exit-Script -Fail
} catch {
    $ScriptFileName = [System.IO.Path]::GetFileName($_.InvocationInfo.ScriptName)
    Write-UiMessage -UiKey "UnexpectedFail" -FormatArgs $_.Exception.Message, $ScriptFileName, $_.InvocationInfo.ScriptLineNumber
    Exit-Script -Fail
}
Exit-Script
