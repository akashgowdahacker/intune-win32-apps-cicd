[CmdletBinding()]
param(
    [string]$CatalogPath,
    [string]$DownloadRoot,
    [string]$ApplicationId,
    [switch]$Apply
)

$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($CatalogPath)) {
    $CatalogPath = Join-Path $PSScriptRoot '..\apps\applications.json'
}
if ([string]::IsNullOrWhiteSpace($DownloadRoot)) {
    $DownloadRoot = Join-Path $PSScriptRoot '..\downloads'
}

function Invoke-WithRetry {
    param(
        [Parameter(Mandatory)][scriptblock]$ScriptBlock,
        [Parameter(Mandatory)][string]$Operation,
        [int]$MaxAttempts = 3,
        [int]$DelaySeconds = 3
    )

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            return & $ScriptBlock
        }
        catch {
            if ($attempt -ge $MaxAttempts) {
                throw
            }
            Write-Warning "$Operation failed on attempt $attempt/$MaxAttempts ($($_.Exception.Message)). Retrying in $DelaySeconds second(s)..."
            Start-Sleep -Seconds ($DelaySeconds * $attempt)
        }
    }
}

function Update-InstallCommandSetupFile {
    param(
        [AllowNull()][string]$InstallCommand,
        [AllowNull()][string]$OldSetupFile,
        [Parameter(Mandatory)][string]$NewSetupFile
    )

    if ([string]::IsNullOrWhiteSpace($InstallCommand) -or
        [string]::IsNullOrWhiteSpace($OldSetupFile) -or
        $OldSetupFile -ceq $NewSetupFile) {
        return $InstallCommand
    }

    $pattern = [regex]::Escape($OldSetupFile)
    if ([regex]::IsMatch($InstallCommand, $pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) {
        return [regex]::Replace(
            $InstallCommand,
            $pattern,
            [System.Text.RegularExpressions.MatchEvaluator] { param($m) $NewSetupFile },
            [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
        )
    }

    return $InstallCommand
}

$catalog = Get-Content -LiteralPath $CatalogPath -Raw | ConvertFrom-Json
$applications = if ($ApplicationId) {
    @($catalog.applications | Where-Object id -eq $ApplicationId)
}
else {
    @($catalog.applications | Where-Object status -ne 'pending-validation')
}
if ($ApplicationId -and $applications.Count -eq 0) {
    throw "Application '$ApplicationId' was not found in '$CatalogPath'."
}
if ($ApplicationId -and $applications[0].status -eq 'pending-validation') {
    throw "Application '$ApplicationId' is pending vendor validation and cannot be updated."
}
if (-not $ApplicationId) {
    $pendingCount = @($catalog.applications | Where-Object status -eq 'pending-validation').Count
    if ($pendingCount -gt 0) {
        Write-Host "Skipping $pendingCount application(s) pending vendor validation."
    }
}

$githubHeaders = @{ 'User-Agent' = 'intune-packaging'; 'Accept' = 'application/vnd.github+json' }
if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_TOKEN)) {
    $githubHeaders.Authorization = "Bearer $($env:GITHUB_TOKEN)"
}

$summaryRows = New-Object System.Collections.Generic.List[string]
foreach ($app in $applications) {
    if ($app.source.type -eq 'github-release') {
        $release = Invoke-WithRetry -Operation "$($app.id) GitHub release lookup" -ScriptBlock {
            Invoke-RestMethod -Uri "https://api.github.com/repos/$($app.source.repository)/releases/latest" -Headers $githubHeaders
        }
        $asset = $release.assets | Where-Object { $_.name -match $app.source.assetRegex } | Select-Object -First 1
        if (-not $asset) { throw "$($app.id): no release asset matched $($app.source.assetRegex)" }
        $assetName = $asset.name
        $downloadUrl = $asset.browser_download_url
    }
    elseif ($app.source.type -in @('direct-url', 'winscp-download')) {
        if ($app.source.type -eq 'winscp-download') {
            $assetName = $app.source.fileName
            $downloadUrl = $app.source.downloadPageUrl
        }
        else {
            $downloadUrl = $app.source.downloadUrl
            $assetName = if ($app.source.fileName) {
                $app.source.fileName
            }
            else {
                [IO.Path]::GetFileName(([Uri]$downloadUrl).AbsolutePath)
            }
        }
        if ([string]::IsNullOrWhiteSpace($assetName) -or
            [IO.Path]::GetFileName($assetName) -ne $assetName) {
            throw "$($app.id): source needs a valid fileName when its download URL has no installer filename."
        }
    }
    else {
        throw "$($app.id): unsupported source type '$($app.source.type)'."
    }

    $versionPattern = if ($app.source.versionRegex) {
        $app.source.versionRegex
    }
    elseif ($app.source.assetRegex) {
        $app.source.assetRegex
    }
    elseif ($app.source.versionSource -eq 'installer') {
        $null
    }
    else {
        throw "$($app.id): source.versionRegex or source.assetRegex is required."
    }
    $match = if ($versionPattern) { [regex]::Match($assetName, $versionPattern) } else { $null }
    if ($app.source.versionSource -eq 'installer') {
        New-Item -ItemType Directory -Path $DownloadRoot -Force | Out-Null
        $probePath = Join-Path $DownloadRoot "$($app.id)-probe-$assetName"
        try {
            Invoke-WithRetry -Operation "$($app.id) installer probe download" -ScriptBlock {
                Invoke-WebRequest -Uri $downloadUrl -OutFile $probePath -UseBasicParsing
            }
            if ($app.source.sha256) {
                $actualHash = (Get-FileHash -LiteralPath $probePath -Algorithm SHA256).Hash
                if ($actualHash -ine $app.source.sha256) {
                    throw "$($app.id): probed installer SHA-256 '$actualHash' did not match the catalog value."
                }
            }
            if ($app.source.signerSubject) {
                $signature = Get-AuthenticodeSignature -FilePath $probePath
                if ($signature.Status -ne 'Valid' -or
                    $signature.SignerCertificate.Subject -notlike "*$($app.source.signerSubject)*") {
                    throw "$($app.id): probed installer signature is invalid or is not signed by '$($app.source.signerSubject)'."
                }
            }
            $metadataJson = & "$PSScriptRoot\Get-InstallerMetadata.ps1" -InstallerPath $probePath -InstallerType $app.installerType
            if ([string]::IsNullOrWhiteSpace(($metadataJson -join ''))) {
                throw "$($app.id): installer metadata returned no version."
            }
            $newVersion = (($metadataJson -join [Environment]::NewLine) | ConvertFrom-Json).version
        }
        finally {
            if (Test-Path -LiteralPath $probePath) {
                Remove-Item -LiteralPath $probePath -Force -ErrorAction SilentlyContinue
            }
        }
    }
    elseif (
        -not $match.Success -or
        ($app.source.versionFormat -and
            (-not $match.Groups['major'].Success -or -not $match.Groups['minor'].Success)) -or
        (-not $app.source.versionFormat -and -not $match.Groups['version'].Success)
    ) {
        throw "$($app.id): version pattern did not produce the required version groups for '$assetName'."
    }
    else {
        if ($app.source.versionFormat) {
            $newVersion = $app.source.versionFormat -f $match.Groups['major'].Value, $match.Groups['minor'].Value
        }
        else {
            $newVersion = $match.Groups['version'].Value
        }
    }

    if (-not ($app.package.PSObject.Properties.Name -contains 'downloadUrl')) {
        $app.package | Add-Member -NotePropertyName 'downloadUrl' -NotePropertyValue $null
    }
    if (-not ($app.PSObject.Properties.Name -contains 'availableVersion')) {
        $app | Add-Member -NotePropertyName 'availableVersion' -NotePropertyValue $null
    }

    $currentVer = [version]$app.currentVersion
    $availableVer = [version]$newVersion
    $isNewer = $availableVer -gt $currentVer
    $packageNeedsInit = [string]::IsNullOrWhiteSpace($app.package.setupFile) -or [string]::IsNullOrWhiteSpace($app.package.downloadUrl)

    $app.availableVersion = $newVersion
    Write-Host "$($app.id): deployed=$($app.currentVersion), available=$newVersion"

    $statusNote = if ($isNewer) { 'Update available' } else { 'Up to date' }
    if (($Apply -and $isNewer) -or $packageNeedsInit) {
        $previousSetupFile = $app.package.setupFile
        $app.package.setupFile = $assetName
        $app.package.downloadUrl = $downloadUrl
        if (-not $app.package.installScript) {
            $app.package.installCommand = Update-InstallCommandSetupFile `
                -InstallCommand $app.package.installCommand `
                -OldSetupFile $previousSetupFile `
                -NewSetupFile $assetName
        }
        if ($Apply -and $isNewer) {
            $app.previousVersion = $app.currentVersion
            $app.currentVersion = $newVersion
            $app.availableVersion = $null
            $statusNote = "Applied ($($app.previousVersion) -> $($app.currentVersion))"
        }
    }

    $summaryRows.Add("| ``$($app.id)`` | $($app.currentVersion) | $newVersion | $statusNote |")
}

$catalog | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $CatalogPath -Encoding utf8

if ($env:GITHUB_STEP_SUMMARY -and $summaryRows.Count -gt 0) {
    $modeLabel = if ($Apply) { 'Apply updates' } else { 'Check only' }
    $lines = @(
        "### Catalog Update ($modeLabel)",
        "",
        "| Application | Catalog Version | Latest Vendor Version | Status |",
        "| --- | --- | --- | --- |"
    ) + $summaryRows
    $lines -join "`n" | Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Encoding utf8
}
