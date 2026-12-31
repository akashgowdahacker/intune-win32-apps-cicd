[CmdletBinding()]
param(
    [Parameter(Mandatory)][pscustomobject]$Application,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [string]$ToolPath,
    [string]$CatalogPath
)

$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($ToolPath)) {
    $ToolPath = Join-Path $PSScriptRoot '..\IntuneWinAppUtil.exe'
}

if ($Application.status -eq 'pending-validation') {
    throw "$($Application.id): application is pending vendor validation and cannot be packaged."
}
if ([string]::IsNullOrWhiteSpace($Application.package.downloadUrl)) {
    throw "$($Application.id): package.downloadUrl is missing. Run the catalog update first."
}

function Invoke-WebRequestWithRetry {
    param(
        [Parameter(Mandatory)][string]$Uri,
        [string]$OutFile,
        [int]$MaxAttempts = 3,
        [int]$DelaySeconds = 3
    )

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            if ($OutFile) {
                Invoke-WebRequest -Uri $Uri -OutFile $OutFile -UseBasicParsing
                return
            }
            return Invoke-WebRequest -Uri $Uri -UseBasicParsing
        }
        catch {
            if ($attempt -ge $MaxAttempts) {
                throw
            }
            Write-Warning "Download from '$Uri' failed on attempt $attempt/$MaxAttempts ($($_.Exception.Message)). Retrying in $($DelaySeconds * $attempt)s..."
            Start-Sleep -Seconds ($DelaySeconds * $attempt)
        }
    }
}

function Assert-ValidAuthenticodeSigner {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string]$ExpectedSigner,
        [Parameter(Mandatory)][string]$Label
    )

    $signature = Get-AuthenticodeSignature -FilePath $FilePath
    if ($signature.Status -ne 'Valid' -or
        $signature.SignerCertificate.Subject -notlike "*$ExpectedSigner*") {
        throw "$($Application.id): $Label signature is invalid ($($signature.Status)) or is not signed by '$ExpectedSigner'."
    }
}

New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
$source = Join-Path $OutputDirectory 'source'
$package = Join-Path $OutputDirectory 'package'
foreach ($dir in $source, $package) {
    if (Test-Path -LiteralPath $dir) {
        Remove-Item -LiteralPath $dir -Recurse -Force
    }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
}

$installScriptName = $null
if ($Application.package.installScript) {
    $installScriptName = [IO.Path]::GetFileName($Application.package.installScript)
    if ($installScriptName -ne $Application.package.installScript) {
        throw "$($Application.id): package.installScript must be a file name."
    }
    $installScriptPath = Join-Path $PSScriptRoot $installScriptName
    if (-not (Test-Path -LiteralPath $installScriptPath -PathType Leaf)) {
        throw "$($Application.id): install script was not found at '$installScriptPath'."
    }
    Copy-Item -LiteralPath $installScriptPath -Destination (Join-Path $source $installScriptName)
}

$installer = Join-Path $source $Application.package.setupFile
$downloadUrl = $Application.package.downloadUrl
if ($Application.source.type -eq 'winscp-download') {
    $downloadPage = Invoke-WebRequestWithRetry -Uri $Application.source.downloadPageUrl
    $fileNamePattern = [regex]::Escape($Application.package.setupFile)
    $downloadMatch = [regex]::Match(
        $downloadPage.Content,
        "href=[""'](?<url>https://cdn\.winscp\.net/files/$fileNamePattern\?secure=[^""']+)[""']"
    )
    if (-not $downloadMatch.Success) {
        throw "$($Application.id): vendor download page did not provide a signed CDN URL for '$($Application.package.setupFile)'."
    }
    $downloadUrl = [Net.WebUtility]::HtmlDecode($downloadMatch.Groups['url'].Value)
}

Invoke-WebRequestWithRetry -Uri $downloadUrl -OutFile $installer
$installerSha256 = (Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash
if ($Application.source.sha256 -and $installerSha256 -ine $Application.source.sha256) {
    throw "$($Application.id): installer SHA-256 '$installerSha256' did not match the catalog value."
}
if ($Application.source.signerSubject) {
    Assert-ValidAuthenticodeSigner `
        -FilePath $installer `
        -ExpectedSigner $Application.source.signerSubject `
        -Label 'installer'
}

$metadata = [pscustomobject]@{
    version          = $Application.currentVersion
    productCode      = $null
    installCommand   = $Application.package.installCommand
    uninstallCommand = $Application.package.uninstallCommand
    detectionRule    = $Application.package.detectionRule
}
if ($Application.installerType -eq 'msi') {
    $metadataJson = & "$PSScriptRoot\Get-InstallerMetadata.ps1" -InstallerPath $installer -InstallerType msi
    if ([string]::IsNullOrWhiteSpace(($metadataJson -join ''))) {
        throw "Installer metadata extraction returned no output for '$installer'."
    }
    $metadata = ($metadataJson -join [Environment]::NewLine) | ConvertFrom-Json
    $Application.package.installCommand = if ($installScriptName) {
        "powershell.exe -NoProfile -ExecutionPolicy Bypass -File $installScriptName"
    }
    else {
        $metadata.installCommand
    }
    $Application.package.uninstallCommand = $metadata.uninstallCommand
    $Application.package.detectionRule = $metadata.detectionRule
    if (-not $Application.package.upgradeBehavior) {
        $Application.package.upgradeBehavior = 'in-place'
    }
}

$toolParent = Split-Path -Parent $ToolPath
if (-not [string]::IsNullOrWhiteSpace($toolParent)) {
    New-Item -ItemType Directory -Path $toolParent -Force | Out-Null
}
if (-not (Test-Path -LiteralPath $ToolPath)) {
    Invoke-WebRequestWithRetry `
        -Uri 'https://github.com/microsoft/Microsoft-Win32-Content-Prep-Tool/raw/master/IntuneWinAppUtil.exe' `
        -OutFile $ToolPath
}
Assert-ValidAuthenticodeSigner `
    -FilePath $ToolPath `
    -ExpectedSigner 'Microsoft Corporation' `
    -Label 'IntuneWinAppUtil.exe'

& $ToolPath -c $source -s $Application.package.setupFile -o $package -q
if ($LASTEXITCODE -ne 0) { throw "IntuneWinAppUtil failed with exit code $LASTEXITCODE." }
$result = Get-ChildItem -LiteralPath $package -Filter '*.intunewin' | Select-Object -First 1
if (-not $result) { throw "No .intunewin package was produced." }

$intunewinSha256 = (Get-FileHash -LiteralPath $result.FullName -Algorithm SHA256).Hash
$manifestPath = Join-Path $package 'package-manifest.json'
$manifest = [pscustomobject]@{
    schemaVersion    = 1
    applicationId    = $Application.id
    displayName      = $Application.displayName
    publisher        = $Application.publisher
    version          = $Application.currentVersion
    setupFile        = $Application.package.setupFile
    installerSha256  = $installerSha256
    intunewinFile    = $result.Name
    intunewinSha256  = $intunewinSha256
    intunewinBytes   = $result.Length
    installCommand   = $Application.package.installCommand
    uninstallCommand = $Application.package.uninstallCommand
    detectionRule    = $Application.package.detectionRule
    packagedAtUtc    = [DateTime]::UtcNow.ToString('o')
}
$manifest | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $manifestPath -Encoding utf8

if ($CatalogPath) {
    $catalog = Get-Content -LiteralPath $CatalogPath -Raw | ConvertFrom-Json
    $catalogApplication = $catalog.applications | Where-Object id -eq $Application.id | Select-Object -First 1
    if (-not $catalogApplication) {
        throw "Application '$($Application.id)' was not found in catalog '$CatalogPath'."
    }
    $catalogApplication.package.setupFile = $Application.package.setupFile
    $catalogApplication.package.downloadUrl = $Application.package.downloadUrl
    $catalogApplication.package.installCommand = $Application.package.installCommand
    $catalogApplication.package.uninstallCommand = $Application.package.uninstallCommand
    $catalogApplication.package.detectionRule = $Application.package.detectionRule
    $catalog | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $CatalogPath -Encoding utf8
    Write-Host "Persisted installer metadata for $($Application.id) to $CatalogPath"
}

[pscustomobject]@{
    packagePath     = $result.FullName
    manifestPath    = $manifestPath
    installerPath   = $installer
    installerSha256 = $installerSha256
    intunewinSha256 = $intunewinSha256
    metadata        = $metadata
}
