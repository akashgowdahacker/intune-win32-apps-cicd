[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ApplicationId,
    [string]$CatalogPath,
    [string]$PackageRoot,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($CatalogPath)) {
    $CatalogPath = Join-Path $PSScriptRoot '..\apps\applications.json'
}
if ([string]::IsNullOrWhiteSpace($PackageRoot)) {
    $PackageRoot = Join-Path $PSScriptRoot '..\artifacts'
}

function Get-ComparableVersion {
    param([AllowNull()][string]$Version)
    if ([string]::IsNullOrWhiteSpace($Version)) { return [version]'0.0.0' }
    try {
        return [version]$Version.Trim()
    }
    catch {
        return [version]'0.0.0'
    }
}

function Test-IntuneAppDisplayNameMatch {
    param(
        [Parameter(Mandatory)][string]$CandidateName,
        [Parameter(Mandatory)][string]$ExpectedName
    )

    if ($CandidateName -ceq $ExpectedName) {
        return $true
    }
    $stagedPattern = '^' + [regex]::Escape($ExpectedName) + ' \([^()]+\)$'
    return $CandidateName -cmatch $stagedPattern
}

function Assert-PackageManifestIntegrity {
    param(
        [Parameter(Mandatory)][System.IO.FileInfo]$PackageFile,
        [Parameter(Mandatory)][pscustomobject]$Application
    )

    $manifestPath = Join-Path $PackageFile.DirectoryName 'package-manifest.json'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        Write-Warning "$($Application.id): package-manifest.json not found alongside '$($PackageFile.Name)'; skipping manifest checksum verification."
        return
    }

    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    if ($manifest.applicationId -cne $Application.id) {
        throw "$($Application.id): manifest applicationId '$($manifest.applicationId)' does not match target application."
    }
    if ($manifest.version -cne [string]$Application.currentVersion) {
        throw "$($Application.id): manifest version '$($manifest.version)' does not match catalog currentVersion '$($Application.currentVersion)'."
    }
    if ($manifest.intunewinFile -cne $PackageFile.Name) {
        throw "$($Application.id): manifest intunewinFile '$($manifest.intunewinFile)' does not match package '$($PackageFile.Name)'."
    }
    $actualSha256 = (Get-FileHash -LiteralPath $PackageFile.FullName -Algorithm SHA256).Hash
    if ([string]::IsNullOrWhiteSpace($manifest.intunewinSha256) -or $actualSha256 -ine $manifest.intunewinSha256) {
        throw "$($Application.id): package SHA-256 '$actualSha256' does not match manifest checksum '$($manifest.intunewinSha256)'."
    }
    Write-Host "$($Application.id): verified .intunewin SHA-256 against package-manifest.json ($actualSha256)."
}

function Invoke-GraphRestMethodWithRetry {
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][hashtable]$Headers,
        [string]$ContentType,
        [string]$Body,
        [int]$MaxAttempts = 4
    )

    $retryableStatusCodes = @(429, 500, 502, 503, 504)
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            $invokeParams = @{
                Method  = $Method
                Uri     = $Uri
                Headers = $Headers
            }
            if ($ContentType) { $invokeParams.ContentType = $ContentType }
            if ($Body) { $invokeParams.Body = $Body }
            return Invoke-RestMethod @invokeParams
        }
        catch {
            $statusCode = $null
            $retryAfterSeconds = $null
            if ($_.Exception.Response) {
                try {
                    $statusCode = [int]$_.Exception.Response.StatusCode
                    $retryAfterHeader = $_.Exception.Response.Headers['Retry-After']
                    if ($retryAfterHeader -and [int]::TryParse([string]$retryAfterHeader, [ref]$retryAfterSeconds)) {
                        $retryAfterSeconds = [math]::Max(1, $retryAfterSeconds)
                    }
                }
                catch {
                    $statusCode = $null
                }
            }
            if ($attempt -ge $MaxAttempts -or ($statusCode -and $statusCode -notin $retryableStatusCodes)) {
                throw
            }
            $waitSeconds = if ($retryAfterSeconds) { $retryAfterSeconds } else { [math]::Pow(2, $attempt) }
            Write-Warning "Graph $Method $Uri failed on attempt $attempt/$MaxAttempts (HTTP $statusCode): $($_.Exception.Message). Retrying in ${waitSeconds}s..."
            Start-Sleep -Seconds $waitSeconds
        }
    }
}

function ConvertTo-PlainHashtable {
    param([Parameter(Mandatory)][object]$InputObject)

    if ($InputObject -is [System.Collections.IDictionary]) {
        $result = @{}
        foreach ($key in $InputObject.Keys) {
            $result[$key] = if ($null -ne $InputObject[$key]) {
                ConvertTo-PlainHashtable -InputObject $InputObject[$key]
            }
            else {
                $null
            }
        }
        return $result
    }
    if ($InputObject -is [pscustomobject]) {
        $result = @{}
        foreach ($prop in $InputObject.PSObject.Properties) {
            $result[$prop.Name] = if ($null -ne $prop.Value) {
                ConvertTo-PlainHashtable -InputObject $prop.Value
            }
            else {
                $null
            }
        }
        return $result
    }
    if ($InputObject -is [System.Collections.IEnumerable] -and -not ($InputObject -is [string])) {
        $items = @()
        foreach ($item in $InputObject) {
            $items += if ($null -ne $item) { ConvertTo-PlainHashtable -InputObject $item } else { $null }
        }
        return ,$items
    }
    return $InputObject
}

function New-CatalogDetectionRule {
    param([Parameter(Mandatory)][pscustomobject]$Application)

    $rule = $Application.package.detectionRule
    switch ($rule.type) {
        'file' {
            $method = if ($rule.detectionMethod) { $rule.detectionMethod } else { 'exists' }
            if ($method -eq 'version') {
                $operator = if ($rule.operator) { $rule.operator } else { 'greaterThanOrEqual' }
                $versionValue = if ($rule.versionValue) { $rule.versionValue } else { $Application.currentVersion }
                return New-IntuneWin32AppDetectionRuleFile `
                    -Version `
                    -Path $rule.path `
                    -FileOrFolder $rule.fileOrFolderName `
                    -Operator $operator `
                    -VersionValue $versionValue
            }
            return New-IntuneWin32AppDetectionRuleFile `
                -Existence `
                -Path $rule.path `
                -FileOrFolder $rule.fileOrFolderName `
                -DetectionType $method
        }
        'msi' {
            if ([string]::IsNullOrWhiteSpace($rule.productCode)) {
                throw "$($Application.id) has an MSI detection rule without a product code."
            }
            return New-IntuneWin32AppDetectionRuleMSI `
                -ProductCode $rule.productCode
        }
        'registry' {
            if ([string]::IsNullOrWhiteSpace($rule.keyPath)) {
                throw "$($Application.id) has a registry detection rule without a keyPath."
            }
            $method = if ($rule.detectionMethod) { $rule.detectionMethod } else { 'exists' }
            $commonParams = @{ KeyPath = $rule.keyPath }
            if (-not [string]::IsNullOrWhiteSpace($rule.valueName)) {
                $commonParams.ValueName = $rule.valueName
            }
            if ($rule.check32BitOn64System) {
                $commonParams.Check32BitOn64System = [bool]$rule.check32BitOn64System
            }
            switch ($method) {
                'exists' {
                    return New-IntuneWin32AppDetectionRuleRegistry -Existence -DetectionType 'exists' @commonParams
                }
                'string' {
                    $operator = if ($rule.operator) { $rule.operator } else { 'equal' }
                    return New-IntuneWin32AppDetectionRuleRegistry -StringComparison -Operator $operator -StringComparisonValue ([string]$rule.value) @commonParams
                }
                'version' {
                    $operator = if ($rule.operator) { $rule.operator } else { 'greaterThanOrEqual' }
                    $versionValue = if ($rule.value) { [string]$rule.value } else { [string]$Application.currentVersion }
                    return New-IntuneWin32AppDetectionRuleRegistry -VersionComparison -Operator $operator -VersionComparisonValue $versionValue @commonParams
                }
                'integer' {
                    $operator = if ($rule.operator) { $rule.operator } else { 'equal' }
                    return New-IntuneWin32AppDetectionRuleRegistry -IntegerComparison -Operator $operator -IntegerComparisonValue ([int]$rule.value) @commonParams
                }
                default {
                    throw "Unsupported registry detectionMethod '$method' for '$($Application.id)'."
                }
            }
        }
        default {
            throw "Detection rule type '$($rule.type)' is not supported by the deployment adapter."
        }
    }
}

function New-CatalogRequirementRule {
    param([Parameter(Mandatory)][pscustomobject]$Application)

    $osReleaseMap = @{
        'W10-21H2' = 'W10_21H2'
        'W10-22H2' = 'W10_22H2'
        'W11-21H2' = 'W11_21H2'
        'W11-22H2' = 'W11_22H2'
        'W11-23H2' = 'W11_23H2'
        'W11-24H2' = 'W11_24H2'
    }
    $minOs = $Application.package.requirements.minimumOS
    if (-not $osReleaseMap.ContainsKey($minOs)) {
        throw "Unsupported minimumOS value '$minOs'."
    }

    return New-IntuneWin32AppRequirementRule `
        -Architecture $Application.package.requirements.architecture `
        -MinimumSupportedWindowsRelease $osReleaseMap[$minOs] `
        -MinimumFreeDiskSpaceInMB $Application.package.requirements.minimumDiskSpaceInMB
}

function Publish-CatalogWin32App {
    param(
        [Parameter(Mandatory)][pscustomobject]$Application,
        [Parameter(Mandatory)][string]$PackageFilePath,
        [Parameter(Mandatory)][string]$DisplayName
    )

    $detectionRule = New-CatalogDetectionRule -Application $Application
    $requirementRule = New-CatalogRequirementRule -Application $Application

    $created = Add-IntuneWin32App `
        -FilePath $PackageFilePath `
        -DisplayName $DisplayName `
        -Description $Application.description `
        -Publisher $Application.publisher `
        -AppVersion $Application.currentVersion `
        -InstallCommandLine $Application.package.installCommand `
        -UninstallCommandLine $Application.package.uninstallCommand `
        -InstallExperience $Application.package.installExperience `
        -RestartBehavior $Application.package.restartBehavior `
        -DetectionRule $detectionRule `
        -RequirementRule $requirementRule `
        -ErrorAction Stop

    if (-not $created -or [string]::IsNullOrWhiteSpace($created.id)) {
        throw "Intune did not return a created app ID for '$DisplayName'."
    }
    return $created
}

function Sync-CatalogAssignments {
    param(
        [Parameter(Mandatory)][pscustomobject]$Application,
        [Parameter(Mandatory)][object]$IntuneApp,
        [Parameter(Mandatory)][array]$Assignments,
        [Parameter(Mandatory)][hashtable]$AuthHeader,
        [Parameter(Mandatory)][string]$RingLabel,
        [switch]$DryRun
    )

    if (-not $Assignments -or $Assignments.Count -eq 0) {
        return
    }

    if ($DryRun -and [string]::IsNullOrWhiteSpace($IntuneApp.id)) {
        foreach ($assignment in $Assignments) {
            $notif = if ($assignment.notifications) { $assignment.notifications } else { 'hideAll' }
            Write-Host "[DRY RUN] Would create '$($assignment.intent)' $RingLabel assignment for group $($assignment.groupId) (notifications: $notif) on new app '$($IntuneApp.displayName)'."
        }
        return
    }

    $assignmentsUri = "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps/$($IntuneApp.id)/assignments"
    $existingAssignments = Invoke-GraphRestMethodWithRetry -Method Get -Uri $assignmentsUri -Headers $AuthHeader

    foreach ($assignment in $Assignments) {
        if ($assignment.intent -notin @('available', 'required', 'uninstall')) {
            throw "Unsupported assignment intent '$($assignment.intent)' for '$($Application.id)'."
        }
        $notifications = if ($assignment.notifications) { $assignment.notifications } else { 'hideAll' }
        if ($notifications -notin @('showAll', 'showReboot', 'hideAll')) {
            throw "Unsupported assignment notification setting '$notifications' for '$($Application.id)'."
        }
        if ($assignment.groupId -notmatch '^[0-9a-fA-F-]{36}$') {
            throw "Invalid Entra group object ID '$($assignment.groupId)' for '$($Application.id)'."
        }

        $assignmentBody = @{
            '@odata.type' = '#microsoft.graph.mobileAppAssignment'
            intent        = $assignment.intent
            source        = 'direct'
            target        = @{
                '@odata.type'                            = '#microsoft.graph.groupAssignmentTarget'
                groupId                                  = $assignment.groupId
                deviceAndAppManagementAssignmentFilterId = $null
                deviceAndAppManagementAssignmentFilterType = 'none'
            }
            settings      = @{
                '@odata.type'                = '#microsoft.graph.win32LobAppAssignmentSettings'
                notifications                = $notifications
                restartSettings              = $null
                deliveryOptimizationPriority = 'notConfigured'
                installTimeSettings          = $null
            }
        }

        $targetAssignments = @($existingAssignments.value | Where-Object {
            $_.target.'@odata.type' -like '*groupAssignmentTarget' -and
            $_.target.groupId -eq $assignment.groupId
        })
        if ($targetAssignments.Count -gt 1) {
            throw "The group '$($assignment.groupId)' already has multiple include assignments on '$($IntuneApp.displayName)'; refusing to modify them."
        }
        if ($targetAssignments.Count -eq 1) {
            if ($targetAssignments[0].target.'@odata.type' -ne '#microsoft.graph.groupAssignmentTarget') {
                throw "The group '$($assignment.groupId)' is already excluded from '$($IntuneApp.displayName)'; refusing to add an include assignment."
            }
            if ($targetAssignments[0].intent -ne $assignment.intent) {
                throw "The group '$($assignment.groupId)' already has intent '$($targetAssignments[0].intent)' on '$($IntuneApp.displayName)', not '$($assignment.intent)'; refusing to alter an existing assignment."
            }
            if ($targetAssignments[0].target.deviceAndAppManagementAssignmentFilterId) {
                throw "The existing assignment for group '$($assignment.groupId)' has a filter; refusing to treat it as the unfiltered catalog assignment."
            }
            if ($targetAssignments[0].source -eq 'policySets') {
                throw "The existing assignment for group '$($assignment.groupId)' is managed by a policy set and cannot be updated directly."
            }
            if ($targetAssignments[0].settings.notifications -ne $notifications) {
                if ($DryRun) {
                    Write-Host "[DRY RUN] Would replace $RingLabel assignment for group $($assignment.groupId) on '$($IntuneApp.displayName)' with notifications '$notifications' (current: '$($targetAssignments[0].settings.notifications)')."
                    continue
                }
                $replacementSettings = ConvertTo-PlainHashtable -InputObject $targetAssignments[0].settings
                $replacementSettings.notifications = $notifications
                $replacementBody = @{
                    '@odata.type' = '#microsoft.graph.mobileAppAssignment'
                    intent        = $targetAssignments[0].intent
                    source        = 'direct'
                    target        = $targetAssignments[0].target
                    settings      = $replacementSettings
                }
                $restoreBody = @{
                    '@odata.type' = '#microsoft.graph.mobileAppAssignment'
                    intent        = $targetAssignments[0].intent
                    target        = $targetAssignments[0].target
                    settings      = $targetAssignments[0].settings
                }
                Invoke-GraphRestMethodWithRetry `
                    -Method Delete `
                    -Uri "$assignmentsUri/$($targetAssignments[0].id)" `
                    -Headers $AuthHeader | Out-Null
                try {
                    $replacementAssignment = Invoke-GraphRestMethodWithRetry `
                        -Method Post `
                        -Uri $assignmentsUri `
                        -Headers $AuthHeader `
                        -ContentType 'application/json' `
                        -Body ($replacementBody | ConvertTo-Json -Depth 20)
                    if (-not $replacementAssignment -or
                        -not $replacementAssignment.id -or
                        $replacementAssignment.settings.notifications -ne $notifications) {
                        throw "Graph did not confirm the replacement assignment with notifications '$notifications'."
                    }
                }
                catch {
                    $replacementError = $_
                    try {
                        $restoredAssignment = Invoke-GraphRestMethodWithRetry `
                            -Method Post `
                            -Uri $assignmentsUri `
                            -Headers $AuthHeader `
                            -ContentType 'application/json' `
                            -Body ($restoreBody | ConvertTo-Json -Depth 20)
                        if (-not $restoredAssignment -or -not $restoredAssignment.id) {
                            throw 'Graph did not confirm restoration of the previous assignment.'
                        }
                    }
                    catch {
                        throw "Could not apply notification setting '$notifications' and could not restore the previous assignment. Update error: $($replacementError.Exception.Message). Restore error: $($_.Exception.Message)"
                    }
                    throw "Could not apply notification setting '$notifications'; restored the previous assignment. Update error: $($replacementError.Exception.Message)"
                }
                Write-Host "Replaced $RingLabel assignment for group $($assignment.groupId) with notifications '$notifications' (assignment ID: $($replacementAssignment.id))."
            }
            else {
                Write-Host "$RingLabel assignment already matches catalog: group $($assignment.groupId), intent $($assignment.intent), notifications $notifications."
            }
            continue
        }

        if ($DryRun) {
            Write-Host "[DRY RUN] Would create '$($assignment.intent)' $RingLabel assignment for group $($assignment.groupId) on '$($IntuneApp.displayName)' with notifications '$notifications'."
            continue
        }

        $createdAssignment = Invoke-GraphRestMethodWithRetry `
            -Method Post `
            -Uri $assignmentsUri `
            -Headers $AuthHeader `
            -ContentType 'application/json' `
            -Body ($assignmentBody | ConvertTo-Json -Depth 10)
        if (-not $createdAssignment -or -not $createdAssignment.id) {
            throw "Graph did not confirm creation of the '$($assignment.intent)' assignment for group '$($assignment.groupId)'."
        }
        if ($createdAssignment.settings.notifications -ne $notifications) {
            throw "Assignment was created but Graph returned notification setting '$($createdAssignment.settings.notifications)' instead of '$notifications'."
        }
        Write-Host "Created '$($assignment.intent)' $RingLabel assignment for group $($assignment.groupId) on '$($IntuneApp.displayName)' with notifications '$notifications' (assignment ID: $($createdAssignment.id))."
    }
}

$catalog = Get-Content -LiteralPath $CatalogPath -Raw | ConvertFrom-Json
$app = $catalog.applications | Where-Object id -eq $ApplicationId | Select-Object -First 1
if (-not $app) { throw "Application '$ApplicationId' was not found in '$CatalogPath'." }
if ($app.status -eq 'pending-validation') {
    throw "$ApplicationId is pending vendor validation and cannot be deployed."
}
if ([string]::IsNullOrWhiteSpace($app.package.installCommand) -or
    [string]::IsNullOrWhiteSpace($app.package.uninstallCommand)) {
    throw "$ApplicationId is missing installCommand or uninstallCommand."
}
foreach ($name in 'INTUNE_TENANT_ID', 'INTUNE_CLIENT_ID', 'INTUNE_CLIENT_SECRET') {
    if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
        throw "Required GitHub Actions secret is not configured: $name"
    }
}

$package = Get-ChildItem -LiteralPath (Join-Path $PackageRoot $ApplicationId) -Filter '*.intunewin' -File -Recurse |
    Select-Object -First 1
if (-not $package) { throw "No .intunewin package found for '$ApplicationId' under '$PackageRoot'." }
Assert-PackageManifestIntegrity -PackageFile $package -Application $app

$moduleVersion = '1.5.0'
$installedModule = Get-Module -ListAvailable -Name IntuneWin32App |
    Where-Object Version -eq ([version]$moduleVersion) |
    Select-Object -First 1
if (-not $installedModule) {
    Install-Module -Name IntuneWin32App -RequiredVersion $moduleVersion -Repository PSGallery -Scope CurrentUser -Force -AllowClobber
}
Import-Module -Name IntuneWin32App -RequiredVersion $moduleVersion -Force
$authenticationHeader = Connect-MSIntuneGraph `
    -TenantID $env:INTUNE_TENANT_ID `
    -ClientID $env:INTUNE_CLIENT_ID `
    -ClientSecret $env:INTUNE_CLIENT_SECRET `
    -Scopes @('DeviceManagementApps.ReadWrite.All')
if (-not $authenticationHeader) {
    throw 'Microsoft Graph authentication did not return an authorization header.'
}

$matchingApps = @(Get-IntuneWin32App -DisplayName $app.displayName |
    Where-Object {
        $_.publisher -ceq $app.publisher -and
        (Test-IntuneAppDisplayNameMatch -CandidateName $_.displayName -ExpectedName $app.displayName)
    })

$catalogVersion = Get-ComparableVersion $app.currentVersion
$productionApp = $null
$productionVersion = [version]'0.0.0'
foreach ($candidate in $matchingApps) {
    $candidateVersion = if ($candidate.appVersion) { $candidate.appVersion } else { $candidate.displayName -replace '^.*\((?<version>.*)\)$', '$1' }
    $candidateComparable = Get-ComparableVersion $candidateVersion
    if (-not $productionApp -or $candidateComparable -gt $productionVersion) {
        $productionApp = $candidate
        $productionVersion = $candidateComparable
    }
}

$lowerVersionApps = @($matchingApps | Where-Object {
    $candidateVersion = if ($_.appVersion) { $_.appVersion } else { $_.displayName -replace '^.*\((?<version>.*)\)$', '$1' }
    (Get-ComparableVersion $candidateVersion) -lt $productionVersion
})
if ($lowerVersionApps.Count -gt 0) {
    $staleDetails = ($lowerVersionApps | ForEach-Object { "$($_.displayName) [$($_.id)]" }) -join ', '
    Write-Host "Ignoring $($lowerVersionApps.Count) stale lower-version Intune app(s) for '$($app.displayName)' ($staleDetails) while keeping the latest production version as the active app."
}

$versionedName = "$($app.displayName) ($($app.currentVersion))"
$versionedApp = $matchingApps | Where-Object { $_.displayName -ceq $versionedName } | Select-Object -First 1
$stagedNewVersion = $false
$deployAction = ''
$intuneApp = $null

if ($matchingApps.Count -gt 0 -and $productionApp -and $catalogVersion -le $productionVersion) {
    $intuneApp = $productionApp
    if ($intuneApp.publisher -cne $app.publisher) {
        throw "The existing '$($app.displayName)' app has publisher '$($intuneApp.publisher)', not '$($app.publisher)'; refusing to assign a potentially unrelated app."
    }
    if ($catalogVersion -eq $productionVersion) {
        Write-Host "No staged upgrade created for '$($app.displayName)' because the catalog version ($catalogVersion) matches the newest Intune production version ($productionVersion); ignoring lower-version duplicates."
        $deployAction = if ($DryRun) { "[DRY RUN] Reuse existing ($productionVersion)" } else { "Reused existing ($productionVersion)" }
    }
    else {
        Write-Host "No staged upgrade created for '$($app.displayName)' because the catalog version ($catalogVersion) is lower than the newest Intune production version ($productionVersion); ignoring stale lower-version app(s)."
        $deployAction = if ($DryRun) { "[DRY RUN] Keep newer Intune version ($productionVersion)" } else { "Kept newer Intune version ($productionVersion)" }
    }
}
elseif ($matchingApps.Count -gt 0 -and $productionApp -and $catalogVersion -gt $productionVersion) {
    $stagedNewVersion = $true
    if (-not $versionedApp) {
        if ($DryRun) {
            $intuneApp = [pscustomobject]@{ id = $null; displayName = $versionedName }
            Write-Host "[DRY RUN] Would create staged Intune Win32 app '$versionedName' from '$($package.Name)'."
            $deployAction = "[DRY RUN] Create staged app '$versionedName'"
        }
        else {
            $intuneApp = Publish-CatalogWin32App `
                -Application $app `
                -PackageFilePath $package.FullName `
                -DisplayName $versionedName
            Write-Host "Created staged Intune Win32 app '$versionedName' (ID: $($intuneApp.id)) so the current production app remains active while the new version is tested."
            $deployAction = "Created staged app '$versionedName'"
        }
    }
    else {
        $intuneApp = $versionedApp
        Write-Host "Reusing staged Intune Win32 app '$($intuneApp.displayName)' (ID: $($intuneApp.id)); package content and production assignments will not be changed."
        $deployAction = if ($DryRun) { "[DRY RUN] Reuse staged app '$versionedName'" } else { "Reused staged app '$versionedName'" }
    }
}
else {
    if ($DryRun) {
        $intuneApp = [pscustomobject]@{ id = $null; displayName = $app.displayName }
        Write-Host "[DRY RUN] Would create new Intune Win32 app '$($app.displayName)' ($($app.currentVersion)) from '$($package.Name)'."
        $deployAction = "[DRY RUN] Create new app ($($app.currentVersion))"
    }
    else {
        $intuneApp = Publish-CatalogWin32App `
            -Application $app `
            -PackageFilePath $package.FullName `
            -DisplayName $app.displayName
        Write-Host "Created Intune Win32 app '$($app.displayName)' (ID: $($intuneApp.id))."
        $deployAction = "Created new app ($($app.currentVersion))"
    }
}

if ($stagedNewVersion) {
    $pilotAssignments = @($app.pilotAssignments | Where-Object { $null -ne $_ })
    if ($pilotAssignments.Count -gt 0) {
        Sync-CatalogAssignments `
            -Application $app `
            -IntuneApp $intuneApp `
            -Assignments $pilotAssignments `
            -AuthHeader $authenticationHeader `
            -RingLabel 'pilot' `
            -DryRun:$DryRun
    }
    else {
        Write-Host "Skipping assignments for the staged version '$versionedName' (no pilotAssignments configured) to keep the current production app active while the newer build is validated."
    }
}
else {
    $prodAssignments = @($app.assignments | Where-Object { $null -ne $_ })
    Sync-CatalogAssignments `
        -Application $app `
        -IntuneApp $intuneApp `
        -Assignments $prodAssignments `
        -AuthHeader $authenticationHeader `
        -RingLabel 'production' `
        -DryRun:$DryRun
}

$appIdDisplay = if ($intuneApp.id) { "``$($intuneApp.id)``" } else { '_pending (dry run)_' }
if ($env:GITHUB_STEP_SUMMARY) {
    $staleCell = if ($lowerVersionApps.Count -gt 0) { "$($lowerVersionApps.Count) stale" } else { '0' }
    "| ``$($app.id)`` | $($app.currentVersion) | $appIdDisplay | $deployAction | $staleCell |" |
        Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Encoding utf8
}

[pscustomobject]@{
    applicationId  = $app.id
    version        = $app.currentVersion
    intuneAppId    = $intuneApp.id
    action         = $deployAction
    dryRun         = [bool]$DryRun
    staged         = [bool]$stagedNewVersion
    staleAppsCount = $lowerVersionApps.Count
}
