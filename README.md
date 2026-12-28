# app-updater

Updates local apps from GitHub Releases. Configured through `settings.json`.

`updater.ps1` is app-agnostic. For another app, copy the folder with its own `settings.json`. The shortcut scripts (`shortcut.ps1`, `startmenu.ps1`) are hardcoded for mpv.

## Requirements

- PowerShell 5.1+ (built-in on Windows 10+)
- `curl.exe` and `tar.exe` (built-in on Windows 10 1803+)

## Installation

1. Click **Code** > **Download ZIP**
2. Extract to `%LOCALAPPDATA%\{APPNAME}\update`

## shortcut.ps1

Creates `update.lnk` in `BaseDirectory`, launching `updater.ps1` via `powershell.exe -ExecutionPolicy Bypass`.

Double-clicking a `.ps1` file opens it in an editor instead of running it. Use the shortcut to run the updater.

**Usage:**

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\shortcut.ps1
```

Run once, then double-click `update.lnk`.

## How it works

With no local executable, date comparison is skipped and the release named by `Tag` installs.

1. **Validate**: check paths
2. **Fetch metadata**: release info for each repository and tag from GitHub
3. **Select assets**: one per app, asset update dates against local timestamps
4. **Download**: fetch selected assets with `curl.exe`
5. **Verify**: compare the SHA256 hash with `digest`. An asset whose hash does not match is skipped. `[NONE]` is shown when `digest` is absent.
6. **Extract**: unpack archives with `tar.exe` in the download directory
7. **Install**: stop running apps that the installation replaces, remove the previous installation if full, then move files in
8. **Cleanup**: remove the download directory, optionally clear cache

### Multiple targets

List several targets to follow one app across build sources:

```json
"mpv": {
    "Executable": "mpv.exe",
    "UpdateTargets": [
        {
            "Preferred": false,
            "Force": false,
            "Repository": "sohnyj/mpv-winbuild",
            "Tag": "latest",
            "AssetFilter": "mpv-x86_64-v3"
        },
        {
            "Preferred": false,
            "Force": false,
            "Repository": "shinchiro/mpv-winbuild-cmake",
            "Tag": "latest",
            "AssetFilter": "mpv-x86_64-v3"
        },
        {
            "Preferred": false,
            "Force": false,
            "Repository": "mpv-player/mpv",
            "Tag": "git-release",
            "AssetFilter": "mpv-v*-x86_64-pc-windows-msvc.zip"
        }
    ],
    "InstallFilters": []
}
```

One asset is installed per app: the most recently updated asset among the matched targets wins. `Preferred` narrows the candidates to those targets, and falls back to the rest when none of them match.

### JavaScript runtime for yt-dlp

If yt-dlp requires [EJS](https://github.com/yt-dlp/yt-dlp/wiki/EJS), add [deno-x86_64-pc-windows-msvc](https://github.com/denoland/deno/releases/download/v2.9.10/deno-x86_64-pc-windows-msvc.zip) from the [latest Deno release](https://github.com/denoland/deno/releases/latest) to `Apps`:

```json
"deno": {
    "Executable": "deno.exe",
    "UpdateTargets": [
        {
            "Preferred": false,
            "Force": false,
            "Repository": "denoland/deno",
            "Tag": "latest",
            "AssetFilter": "deno-x86_64-pc-windows-msvc"
        }
    ],
    "InstallFilters": []
}
```

## settings.json

> [!CAUTION]
> A full update deletes everything in `BaseDirectory` except `UpdateDirectory` and `ExcludedNames` matches. `AppCache.Clear` also clears `AppCache.Directories`. ***Incorrect paths may cause data loss.***
>
> `BaseDirectory` and `AppCache.Directories` are refused if they are a drive root, a Windows special folder, or a parent of one. `BaseDirectory` is also refused if it is the same as `UpdateDirectory`. With no installed executable, other items in `BaseDirectory` are listed and the full update runs only after confirmation.

### `Paths`

| Key | Description |
|-----|-------------|
| `BaseDirectory` | App install path |
| `UpdateDirectory` | Directory that contains the updater scripts. Assets are downloaded to its `download\` subdirectory. A full update does not delete this directory. |

### `UpdateRules`

| Key | Description |
|-----|-------------|
| `ForceUpdate` | Update regardless of date |
| `LocalTimestampOffsetMinutes` | Minutes added to local `LastWriteTime`, offsetting the build-to-upload gap |
| `AssetTypes.Executable` | Installed as a single file. Its `LastWriteTime` is set to the asset update date. |
| `AssetTypes.Archive` | Extracted before installation. The original `LastWriteTime` is preserved. |
| `ExcludedNames` | Names kept during full-update deletion (exact match) |

### `Api`

| Key | Description |
|-----|-------------|
| `LatestEndpoint` | GitHub API endpoint for `Tag` = `latest` |
| `TagEndpoint` | GitHub API endpoint for other tags |
| `TimeoutSeconds` | Timeout for the metadata request |

### `Download`

| Key | Description |
|-----|-------------|
| `ConnectTimeoutSeconds` | Connection timeout for asset downloads |
| `LowSpeedLimitBytesPerSecond` | Transfer speed below which a download counts as stalled |
| `LowSpeedTimeSeconds` | Seconds below `LowSpeedLimitBytesPerSecond` before a download is aborted |

### `Apps`

| Key | Description |
|-----|-------------|
| `Executable` | Executable path relative to `BaseDirectory`. Used for date comparison, running-process detection, and first-install detection. |
| `UpdateTargets` | Repository, tag, and asset filter sets |
| `InstallFilters` | Items to install from an archive. Empty = all |

### `UpdateTargets`

| Key | Description |
|-----|-------------|
| `Preferred` | Prefer over the app's other targets |
| `Force` | Update regardless of date |
| `Repository` | GitHub repository as `owner/repo` |
| `Tag` | Release tag, such as `git-release`, or `latest`. Empty = skipped |
| `AssetFilter` | Substring matched against asset names. With wildcards (`*`, `?`, `[ ]`), matched against the whole name instead. Only `AssetTypes` extensions are matched |

### Misc options

| Key | Description |
|-----|-------------|
| `AppCache.Clear` | Clear `AppCache.Directories` after a full update |
| `AppCache.ClearOnPartialUpdate` | Clear on partial updates too |
| `AppCache.Directories` | Cache directories cleared after update |
| `StartMenu.Create` | Run the Start Menu script after a successful update |
| `StartMenu.Script` | Script file name, resolved beside the updater |
| `ProgressPreference` | PowerShell progress bar visibility for the metadata request (`SilentlyContinue` to hide) |

## License

Licensed under the GNU General Public License v3.0 or later.
