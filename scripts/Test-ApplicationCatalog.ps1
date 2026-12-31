[CmdletBinding()]
param(
    [string]$CatalogPath,
    [string]$WorkflowPath
)

$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($CatalogPath)) {
    $CatalogPath = Join-Path $PSScriptRoot '..\apps\applications.json'
}
if ([string]::IsNullOrWhiteSpace($WorkflowPath)) {
    $WorkflowPath = Join-Path $PSScriptRoot '..\.github\workflows\intune-apps.yml'
}

$catalog = Get-Content -LiteralPath $CatalogPath -Raw | ConvertFrom-Json
if ($catalog.schemaVersion -ne 1) {
    throw "Unsupported catalog schema version '$($catalog.schemaVersion)'."
}
if (-not $catalog.applications -or $catalog.applications.Count -eq 0) {
    throw 'The catalog must contain at least one application.'
}

$duplicateIds = @($catalog.applications | Group-Object -Property id | Where-Object Count -gt 1)
if ($duplicateIds.Count -gt 0) {
    throw "Duplicate application IDs: $(($duplicateIds.Name) -join ', ')."
}

$supportedSourceTypes = @('github-release', 'direct-url', 'winscp-download')
$supportedMinOs = @('W10-21H2', 'W10-22H2', 'W11-21H2', 'W11-22H2', 'W11-23H2', 'W11-24H2')
$supportedDetectionTypes = @('file', 'msi', 'registry')
$supportedOperators = @('equal', 'notEqual', 'greaterThan', 'greaterThanOrEqual', 'lessThan', 'lessThanOrEqual')

foreach ($app in $catalog.applications) {
    if ([string]::IsNullOrWhiteSpace($app.id) -or
        [string]::IsNullOrWhiteSpace($app.displayName) -or
        [string]::IsNullOrWhiteSpace($app.publisher)) {
        throw 'Every application needs an id, displayName, and publisher.'
    }

    if ($app.status -eq 'pending-validation') {
        if ([string]::IsNullOrWhiteSpace($app.pendingReason)) {
            throw "$($app.id): pending-validation entries need a pendingReason."
        }
        if ($app.source.referenceUrl -and $app.source.referenceUrl -notmatch '^https?://') {
            throw "$($app.id): source.referenceUrl must be an HTTP or HTTPS URL."
        }
        continue
    }

    if ($app.status -and $app.status -ne 'active') {
        throw "$($app.id): unsupported status '$($app.status)'."
    }
    if ($app.source.type -notin $supportedSourceTypes) {
        throw "$($app.id): unsupported package source '$($app.source.type)'."
    }
    if ($app.source.sha256 -and $app.source.sha256 -notmatch '^[0-9a-fA-F]{64}$') {
        throw "$($app.id): source.sha256 must contain exactly 64 hexadecimal characters."
    }
    if ($app.source.type -eq 'winscp-download' -and
        ([string]::IsNullOrWhiteSpace($app.source.downloadPageUrl) -or
            [string]::IsNullOrWhiteSpace($app.source.fileName) -or
            [string]::IsNullOrWhiteSpace($app.source.signerSubject) -or
            [string]::IsNullOrWhiteSpace($app.source.sha256))) {
        throw "$($app.id): winscp-download requires downloadPageUrl, fileName, signerSubject, and sha256."
    }
    foreach ($property in 'installerType', 'architecture', 'currentVersion') {
        if ([string]::IsNullOrWhiteSpace([string]$app.$property)) {
            throw "$($app.id): active application is missing '$property'."
        }
    }
    if ($app.installerType -notin @('msi', 'exe')) {
        throw "$($app.id): unsupported installerType '$($app.installerType)'."
    }
    foreach ($property in 'setupFile', 'downloadUrl', 'installCommand', 'uninstallCommand') {
        if ([string]::IsNullOrWhiteSpace($app.package.$property)) {
            throw "$($app.id): active application is missing package.$property."
        }
    }
    if ($app.package.installExperience -notin @('system', 'user')) {
        throw "$($app.id): unsupported package.installExperience '$($app.package.installExperience)'."
    }
    if ($app.package.restartBehavior -notin @('suppress', 'allow', 'basedOnReturnCode', 'force')) {
        throw "$($app.id): unsupported package.restartBehavior '$($app.package.restartBehavior)'."
    }
    if ($app.package.installScript) {
        $installScriptName = [IO.Path]::GetFileName($app.package.installScript)
        if ($installScriptName -ne $app.package.installScript -or
            -not (Test-Path -LiteralPath (Join-Path $PSScriptRoot $installScriptName) -PathType Leaf) -or
            $app.package.installCommand -notlike "*-File $installScriptName") {
            throw "$($app.id): package.installScript must name an existing script used by package.installCommand."
        }
    }
    else {
        $setupFileEscaped = [regex]::Escape($app.package.setupFile)
        if ($app.package.installCommand -notmatch $setupFileEscaped) {
            throw "$($app.id): package.installCommand ('$($app.package.installCommand)') does not reference package.setupFile ('$($app.package.setupFile)')."
        }
    }

    if (-not $app.package.detectionRule) {
        throw "$($app.id): active application is missing package.detectionRule."
    }
    $rule = $app.package.detectionRule
    if ($rule.type -notin $supportedDetectionTypes) {
        throw "$($app.id): unsupported detection rule type '$($rule.type)'."
    }
    if ($rule.type -eq 'msi') {
        if ([string]::IsNullOrWhiteSpace($rule.productCode) -or
            $rule.productCode -notmatch '^\{[0-9a-fA-F-]{36}\}$') {
            throw "$($app.id): MSI detection requires a valid GUID productCode."
        }
    }
    elseif ($rule.type -eq 'file') {
        if ([string]::IsNullOrWhiteSpace($rule.path) -or [string]::IsNullOrWhiteSpace($rule.fileOrFolderName)) {
            throw "$($app.id): file detection requires path and fileOrFolderName."
        }
        $fileMethod = if ($rule.detectionMethod) { $rule.detectionMethod } else { 'exists' }
        if ($fileMethod -notin @('exists', 'version')) {
            throw "$($app.id): unsupported file detectionMethod '$fileMethod'."
        }
        if ($rule.operator -and $rule.operator -notin $supportedOperators) {
            throw "$($app.id): unsupported file detection operator '$($rule.operator)'."
        }
    }
    elseif ($rule.type -eq 'registry') {
        if ([string]::IsNullOrWhiteSpace($rule.keyPath)) {
            throw "$($app.id): registry detection requires keyPath."
        }
        $regMethod = if ($rule.detectionMethod) { $rule.detectionMethod } else { 'exists' }
        if ($regMethod -notin @('exists', 'string', 'version', 'integer')) {
            throw "$($app.id): unsupported registry detectionMethod '$regMethod'."
        }
        if ($regMethod -ne 'exists' -and [string]::IsNullOrWhiteSpace($rule.valueName)) {
            throw "$($app.id): registry detection method '$regMethod' requires valueName."
        }
    }

    if (-not $app.package.requirements) {
        throw "$($app.id): active application is missing package.requirements."
    }
    if ($app.package.requirements.minimumOS -notin $supportedMinOs) {
        throw "$($app.id): unsupported requirements.minimumOS '$($app.package.requirements.minimumOS)'."
    }
    if ($app.package.requirements.architecture -notin @('x86', 'x64', 'All')) {
        throw "$($app.id): unsupported requirements.architecture '$($app.package.requirements.architecture)'."
    }
    if ([int]$app.package.requirements.minimumDiskSpaceInMB -le 0) {
        throw "$($app.id): requirements.minimumDiskSpaceInMB must be greater than zero."
    }

    foreach ($assignment in (@($app.assignments) + @($app.pilotAssignments))) {
        if ($null -eq $assignment) { continue }
        if ($assignment.groupId -notmatch '^[0-9a-fA-F-]{36}$') {
            throw "$($app.id): assignment has invalid Entra groupId '$($assignment.groupId)'."
        }
        if ($assignment.intent -notin @('available', 'required', 'uninstall')) {
            throw "$($app.id): assignment has unsupported intent '$($assignment.intent)'."
        }
        if ($assignment.notifications -and $assignment.notifications -notin @('showAll', 'showReboot', 'hideAll')) {
            throw "$($app.id): assignment has unsupported notifications '$($assignment.notifications)'."
        }
    }
}

$workflow = Get-Content -LiteralPath $WorkflowPath -Raw
$optionsMatch = [regex]::Match($workflow, '(?m)^\s+options:\s*\r?\n(?<options>(?:\s+-\s+[^\r\n]+\r?\n)+)')
if (-not $optionsMatch.Success) {
    throw 'The Intune workflow application selector was not found.'
}
$workflowIds = @($optionsMatch.Groups['options'].Value -split '\r?\n' |
    ForEach-Object { $_ -replace '^\s+-\s+', '' } |
    Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
    Sort-Object -Unique)
$bulkOption = @($workflowIds | Where-Object { $_ -eq 'all-validated' })
$workflowIds = @($workflowIds | Where-Object { $_ -ne 'all-validated' })
$activeIds = @($catalog.applications |
    Where-Object status -ne 'pending-validation' |
    ForEach-Object id |
    Sort-Object -Unique)
if (Compare-Object -ReferenceObject $activeIds -DifferenceObject $workflowIds) {
    throw "Workflow selector IDs do not match packageable catalog IDs. Catalog=[$($activeIds -join ', ')], workflow=[$($workflowIds -join ', ')]."
}
if ($bulkOption.Count -ne 1) {
    throw "Workflow selector must include exactly one 'all-validated' option."
}
if ($workflow -notmatch '(?m)^\s+ref:\s+\$\{\{\s*github\.ref\s*\}\}\s*$') {
    throw 'Package and deployment jobs must check out the workflow ref instead of hardcoding main.'
}
if ($workflow -notmatch '(?m)^concurrency:\s*$') {
    throw 'The Intune workflow must declare a concurrency group to prevent catalog commit races.'
}
if ($workflow -notmatch '(?m)^\s+dry_run:\s*$') {
    throw 'The Intune workflow must expose a dry_run input for safe deployment previews.'
}
if ($workflow -notmatch 'package-manifest\.json') {
    throw 'The Intune workflow must upload package-manifest.json alongside .intunewin packages.'
}

foreach ($scriptPath in Get-ChildItem -LiteralPath "$PSScriptRoot" -Filter '*.ps1' -File) {
    $tokens = $null
    $parseErrors = $null
    [System.Management.Automation.Language.Parser]::ParseFile(
        $scriptPath.FullName,
        [ref]$tokens,
        [ref]$parseErrors
    ) | Out-Null
    if ($parseErrors.Count -gt 0) {
        throw "$($scriptPath.Name): $($parseErrors[0].Message)"
    }
}
if ($workflow -notmatch '(?m)^\s+(?:\$\w+\s*=\s*)?\.\s*\\scripts\\Test-IntuneInstaller\.ps1\s+-Application\s+\$app') {
    throw 'The Intune packaging job must smoke-test each installer before deployment.'
}

# Regression check: verify display-name matching does not collide across sibling apps (e.g. "7-Zip" vs "7-Zip x86")
$deployAst = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $PSScriptRoot 'Deploy-IntuneApplication.ps1'),
    [ref]$null,
    [ref]$null
)
$matchFnAst = $deployAst.FindAll(
    { param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Test-IntuneAppDisplayNameMatch' },
    $true
) | Select-Object -First 1
if (-not $matchFnAst) {
    throw 'Deploy-IntuneApplication.ps1 must define Test-IntuneAppDisplayNameMatch.'
}
Invoke-Expression $matchFnAst.Extent.Text
if (-not (Test-IntuneAppDisplayNameMatch -CandidateName '7-Zip' -ExpectedName '7-Zip') -or
    -not (Test-IntuneAppDisplayNameMatch -CandidateName '7-Zip (26.06)' -ExpectedName '7-Zip') -or
    (Test-IntuneAppDisplayNameMatch -CandidateName '7-Zip x86' -ExpectedName '7-Zip') -or
    (Test-IntuneAppDisplayNameMatch -CandidateName '7-Zip x86 (26.06)' -ExpectedName '7-Zip')) {
    throw 'Test-IntuneAppDisplayNameMatch failed sibling-app isolation regression test.'
}

# Regression check: verify package-manifest.json SHA-256 verification detects tampering
$manifestFnAst = $deployAst.FindAll(
    { param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Assert-PackageManifestIntegrity' },
    $true
) | Select-Object -First 1
if (-not $manifestFnAst) {
    throw 'Deploy-IntuneApplication.ps1 must define Assert-PackageManifestIntegrity.'
}
Invoke-Expression $manifestFnAst.Extent.Text
$manifestTestRoot = Join-Path ([IO.Path]::GetTempPath()) ("manifest-test-" + [guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Path $manifestTestRoot -Force | Out-Null
    $fakePkg = Join-Path $manifestTestRoot 'sample.intunewin'
    Set-Content -LiteralPath $fakePkg -Value 'valid-intunewin-bytes' -Encoding ascii
    $goodHash = (Get-FileHash -LiteralPath $fakePkg -Algorithm SHA256).Hash
    $fakeApp = [pscustomobject]@{ id = 'sample-app'; currentVersion = '1.2.3' }
    $manifestPath = Join-Path $manifestTestRoot 'package-manifest.json'
    [pscustomobject]@{
        applicationId   = 'sample-app'
        version         = '1.2.3'
        intunewinFile   = 'sample.intunewin'
        intunewinSha256 = $goodHash
    } | ConvertTo-Json | Set-Content -LiteralPath $manifestPath -Encoding utf8
    Assert-PackageManifestIntegrity -PackageFile (Get-Item -LiteralPath $fakePkg) -Application $fakeApp

    Set-Content -LiteralPath $fakePkg -Value 'tampered-bytes' -Encoding ascii
    $tamperCaught = $false
    try {
        Assert-PackageManifestIntegrity -PackageFile (Get-Item -LiteralPath $fakePkg) -Application $fakeApp
    }
    catch {
        $tamperCaught = $_.Exception.Message -like '*does not match manifest checksum*'
    }
    if (-not $tamperCaught) {
        throw 'Assert-PackageManifestIntegrity failed to reject a tampered .intunewin package.'
    }
}
finally {
    if (Test-Path -LiteralPath $manifestTestRoot) {
        Remove-Item -LiteralPath $manifestTestRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Regression check: verify installCommand setupFile synchronization helper
$updateAst = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $PSScriptRoot 'Update-ApplicationCatalog.ps1'),
    [ref]$null,
    [ref]$null
)
$syncFnAst = $updateAst.FindAll(
    { param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Update-InstallCommandSetupFile' },
    $true
) | Select-Object -First 1
if (-not $syncFnAst) {
    throw 'Update-ApplicationCatalog.ps1 must define Update-InstallCommandSetupFile.'
}
Invoke-Expression $syncFnAst.Extent.Text
$syncedExe = Update-InstallCommandSetupFile -InstallCommand '7z2603-x64.exe /S' -OldSetupFile '7z2603-x64.exe' -NewSetupFile '7z2606-x64.exe'
if ($syncedExe -cne '7z2606-x64.exe /S') {
    throw "Update-InstallCommandSetupFile failed for EXE command: got '$syncedExe'."
}
$syncedMsi = Update-InstallCommandSetupFile -InstallCommand 'msiexec /i 7z2603.msi /qn /norestart' -OldSetupFile '7z2603.msi' -NewSetupFile '7z2606.msi'
if ($syncedMsi -cne 'msiexec /i 7z2606.msi /qn /norestart') {
    throw "Update-InstallCommandSetupFile failed for MSI command: got '$syncedMsi'."
}

$pendingApp = $catalog.applications |
    Where-Object status -eq 'pending-validation' |
    Select-Object -First 1
if ($pendingApp) {
    $guardRoot = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
    $updateRejected = $false
    try {
        & "$PSScriptRoot\Update-ApplicationCatalog.ps1" `
            -CatalogPath $CatalogPath `
            -ApplicationId $pendingApp.id `
            -DownloadRoot (Join-Path $guardRoot 'update')
    }
    catch {
        $updateRejected = $_.Exception.Message -like '*pending vendor validation*'
    }
    if (-not $updateRejected) {
        throw 'Catalog updater did not reject a pending application.'
    }

    $packageRejected = $false
    try {
        & "$PSScriptRoot\Package-IntuneApplication.ps1" `
            -Application $pendingApp `
            -OutputDirectory (Join-Path $guardRoot 'package')
    }
    catch {
        $packageRejected = $_.Exception.Message -like '*pending vendor validation*'
    }
    if (-not $packageRejected) {
        throw 'Packager did not reject a pending application.'
    }

    $deployRejected = $false
    try {
        & "$PSScriptRoot\Deploy-IntuneApplication.ps1" `
            -ApplicationId $pendingApp.id `
            -CatalogPath $CatalogPath `
            -PackageRoot (Join-Path $guardRoot 'deploy')
    }
    catch {
        $deployRejected = $_.Exception.Message -like '*pending vendor validation*'
    }
    if (-not $deployRejected) {
        throw 'Deployment script did not reject a pending application.'
    }
    if (Test-Path -LiteralPath $guardRoot) {
        throw 'A pending-application guard created files before rejecting the request.'
    }
}

Write-Host "Catalog validation passed: $($catalog.applications.Count) applications, $($activeIds.Count) packageable, $(@($catalog.applications | Where-Object status -eq 'pending-validation').Count) pending validation."
