[CmdletBinding()]
param(
    [Parameter(Mandatory)][pscustomobject]$Application,
    [Parameter(Mandatory)][string]$InstallerPath,
    [ValidateRange(1, 3600)][int]$TimeoutSeconds = 600,
    [string]$LogDirectory
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $InstallerPath -PathType Leaf)) {
    throw "$($Application.id): installer not found at '$InstallerPath'."
}

function Compare-DetectionVersion {
    param(
        [Parameter(Mandatory)][string]$Actual,
        [Parameter(Mandatory)][string]$Expected,
        [Parameter(Mandatory)][string]$Operator
    )

    $actualVersion = [version](($Actual.Trim() -replace '[^0-9.].*$', ''))
    $expectedVersion = [version](($Expected.Trim() -replace '[^0-9.].*$', ''))
    switch ($Operator) {
        'equal'              { return $actualVersion -eq $expectedVersion }
        'notEqual'           { return $actualVersion -ne $expectedVersion }
        'greaterThan'        { return $actualVersion -gt $expectedVersion }
        'greaterThanOrEqual' { return $actualVersion -ge $expectedVersion }
        'lessThan'           { return $actualVersion -lt $expectedVersion }
        'lessThanOrEqual'    { return $actualVersion -le $expectedVersion }
        default              { throw "Unsupported version comparison operator '$Operator'." }
    }
}

function ConvertTo-PowerShellRegistryPath {
    param([Parameter(Mandatory)][string]$KeyPath)

    $normalized = $KeyPath.Trim()
    if ($normalized -match '^HKLM:\\|^HKCU:\\|^HKEY_LOCAL_MACHINE\\|^HKEY_CURRENT_USER\\') {
        $normalized = $normalized -replace '^HKEY_LOCAL_MACHINE\\', 'HKLM:\'
        $normalized = $normalized -replace '^HKEY_CURRENT_USER\\', 'HKCU:\'
        return $normalized
    }
    return "HKLM:\$normalized"
}

function Test-ApplicationDetected {
    param([Parameter(Mandatory)][pscustomobject]$App)

    $rule = $App.package.detectionRule
    switch ($rule.type) {
        'msi' {
            $productCode = $rule.productCode
            if ([string]::IsNullOrWhiteSpace($productCode)) {
                throw "$($App.id): MSI detection rule has no productCode."
            }
            $windowsInstaller = New-Object -ComObject WindowsInstaller.Installer
            try {
                $productState = $windowsInstaller.ProductState($productCode)
                Write-Host "$($App.id): Windows Installer ProductState for $productCode is $productState."
                $registrationPaths = @(
                    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$productCode",
                    "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\$productCode",
                    "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$productCode"
                )
                $registeredPaths = @($registrationPaths | Where-Object { Test-Path -LiteralPath $_ })
                Write-Host "$($App.id): MSI uninstall registrations: $($registeredPaths -join ', ')."
                return $productState -eq 5
            }
            finally {
                [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($windowsInstaller)
            }
        }
        'file' {
            $directory = [Environment]::ExpandEnvironmentVariables($rule.path)
            $fileOrFolder = $rule.fileOrFolderName
            $fullPath = Join-Path $directory $fileOrFolder
            if (-not (Test-Path -LiteralPath $fullPath)) {
                return $false
            }
            $method = if ($rule.detectionMethod) { $rule.detectionMethod } else { 'exists' }
            if ($method -eq 'exists') {
                return $true
            }
            if ($method -eq 'version') {
                $item = Get-Item -LiteralPath $fullPath
                $actualVersion = if (-not [string]::IsNullOrWhiteSpace($item.VersionInfo.FileVersion)) {
                    $item.VersionInfo.FileVersion
                }
                else {
                    $item.VersionInfo.ProductVersion
                }
                if ([string]::IsNullOrWhiteSpace($actualVersion)) {
                    return $false
                }
                $operator = if ($rule.operator) { $rule.operator } else { 'greaterThanOrEqual' }
                $expectedVersion = if ($rule.versionValue) { $rule.versionValue } else { $App.currentVersion }
                return Compare-DetectionVersion -Actual $actualVersion -Expected $expectedVersion -Operator $operator
            }
            throw "$($App.id): unsupported file detectionMethod '$method'."
        }
        'registry' {
            $psKeyPath = ConvertTo-PowerShellRegistryPath -KeyPath $rule.keyPath
            if (-not (Test-Path -LiteralPath $psKeyPath)) {
                return $false
            }
            $method = if ($rule.detectionMethod) { $rule.detectionMethod } else { 'exists' }
            if ([string]::IsNullOrWhiteSpace($rule.valueName)) {
                return $method -eq 'exists'
            }
            $props = Get-ItemProperty -LiteralPath $psKeyPath -ErrorAction SilentlyContinue
            if (-not $props -or -not ($props.PSObject.Properties.Name -contains $rule.valueName)) {
                return $false
            }
            $actualValue = $props.$($rule.valueName)
            switch ($method) {
                'exists'  { return $true }
                'string'  {
                    $operator = if ($rule.operator) { $rule.operator } else { 'equal' }
                    if ($operator -eq 'equal') { return [string]$actualValue -eq [string]$rule.value }
                    if ($operator -eq 'notEqual') { return [string]$actualValue -ne [string]$rule.value }
                    throw "$($App.id): unsupported registry string operator '$operator'."
                }
                'version' {
                    $operator = if ($rule.operator) { $rule.operator } else { 'greaterThanOrEqual' }
                    $expectedVersion = if ($rule.value) { [string]$rule.value } else { [string]$App.currentVersion }
                    return Compare-DetectionVersion -Actual ([string]$actualValue) -Expected $expectedVersion -Operator $operator
                }
                'integer' {
                    $operator = if ($rule.operator) { $rule.operator } else { 'equal' }
                    $actualInt = [int64]$actualValue
                    $expectedInt = [int64]$rule.value
                    switch ($operator) {
                        'equal'              { return $actualInt -eq $expectedInt }
                        'notEqual'           { return $actualInt -ne $expectedInt }
                        'greaterThan'        { return $actualInt -gt $expectedInt }
                        'greaterThanOrEqual' { return $actualInt -ge $expectedInt }
                        'lessThan'           { return $actualInt -lt $expectedInt }
                        'lessThanOrEqual'    { return $actualInt -le $expectedInt }
                        default              { throw "$($App.id): unsupported registry integer operator '$operator'." }
                    }
                }
                default {
                    throw "$($App.id): unsupported registry detectionMethod '$method'."
                }
            }
        }
        default {
            throw "$($App.id): unsupported detection rule '$($rule.type)'."
        }
    }
}

function Wait-ForApplicationRemoval {
    param(
        [Parameter(Mandatory)][pscustomobject]$App,
        [ValidateRange(1, 600)][int]$TimeoutSeconds = 180
    )

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        if (-not (Test-ApplicationDetected -App $App)) {
            return $true
        }
        Start-Sleep -Seconds 5
    }
    return -not (Test-ApplicationDetected -App $App)
}

function Save-DiagnosticLog {
    param(
        [AllowNull()][string]$SourceLogPath,
        [Parameter(Mandatory)][string]$StageName
    )

    if ([string]::IsNullOrWhiteSpace($SourceLogPath) -or -not (Test-Path -LiteralPath $SourceLogPath)) {
        return
    }
    if ([string]::IsNullOrWhiteSpace($LogDirectory)) {
        return
    }
    New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
    $safeStage = ($StageName -replace '[^a-zA-Z0-9_-]', '-')
    $destPath = Join-Path $LogDirectory "$($Application.id)-$safeStage.log"
    Copy-Item -LiteralPath $SourceLogPath -Destination $destPath -Force
    Write-Host "$($Application.id): saved diagnostic log to '$destPath'."
}

function Invoke-CatalogCommand {
    param(
        [Parameter(Mandatory)][string]$Command,
        [Parameter(Mandatory)][string]$Description,
        [Parameter(Mandatory)][string]$WorkingDirectory,
        [switch]$AllowProductNotInstalled
    )

    $expandedCommand = [Environment]::ExpandEnvironmentVariables($Command)
    $commandMatch = [regex]::Match(
        $expandedCommand,
        '^\s*(?:"(?<executable>[^"]+)"|(?<executable>\S+))\s*(?<arguments>.*)$'
    )
    if (-not $commandMatch.Success) {
        throw "$($Application.id): could not parse the $Description command."
    }

    $executable = $commandMatch.Groups['executable'].Value
    if (-not [IO.Path]::IsPathRooted($executable)) {
        $localExecutable = Join-Path $WorkingDirectory $executable
        if (Test-Path -LiteralPath $localExecutable -PathType Leaf) {
            $executable = $localExecutable
        }
        else {
            $resolvedCommand = Get-Command -Name $executable -CommandType Application -ErrorAction Stop |
                Select-Object -First 1
            $executable = $resolvedCommand.Source
        }
    }
    if (-not (Test-Path -LiteralPath $executable -PathType Leaf)) {
        throw "$($Application.id): $Description executable was not found: '$executable'."
    }

    $arguments = [Environment]::ExpandEnvironmentVariables($commandMatch.Groups['arguments'].Value)
    $logPath = $null
    if ([IO.Path]::GetFileName($executable) -match '^msiexec(\.exe)?$') {
        $logPath = Join-Path ([IO.Path]::GetTempPath()) "$($Application.id)-$([guid]::NewGuid().ToString('N')).log"
        $arguments = "$arguments /l*v `"$logPath`""
    }
    Write-Host "$($Application.id): running $Description using '$executable' with arguments '$arguments'."
    $process = Start-Process `
        -FilePath $executable `
        -ArgumentList $arguments `
        -WorkingDirectory $WorkingDirectory `
        -PassThru
    if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
        Stop-Process -Id $process.Id -Force
        Save-DiagnosticLog -SourceLogPath $logPath -StageName "$Description-timeout"
        throw "$($Application.id): $Description exceeded the $TimeoutSeconds second timeout."
    }
    $process.Refresh()
    if ($process.ExitCode -notin @(0, 3010) -and
        -not ($AllowProductNotInstalled -and $process.ExitCode -eq 1605)) {
        if ($logPath -and (Test-Path -LiteralPath $logPath)) {
            Save-DiagnosticLog -SourceLogPath $logPath -StageName "$Description-failed"
            Get-Content -LiteralPath $logPath -Tail 30 | ForEach-Object { Write-Host $_ }
        }
        throw "$($Application.id): $Description exited with code $($process.ExitCode)."
    }
    Write-Host "$($Application.id): $Description completed with exit code $($process.ExitCode)."
    if ($process.ExitCode -eq 1605) {
        Write-Host "$($Application.id): Windows Installer reports the product was not installed."
    }
    if ($logPath -and (Test-Path -LiteralPath $logPath)) {
        $completion = Get-Content -LiteralPath $logPath |
            Where-Object { $_ -match 'Product: .+ -- Installation (completed successfully|failed)\.' } |
            Select-Object -Last 1
        if ($completion) {
            Write-Host "$($Application.id): $completion"
        }
        Remove-Item -LiteralPath $logPath -Force
    }
    return $process.ExitCode
}

if ([string]::IsNullOrWhiteSpace($Application.package.installCommand) -or
    [string]::IsNullOrWhiteSpace($Application.package.uninstallCommand) -or
    -not $Application.package.detectionRule) {
    throw "$($Application.id): install, uninstall, and detection metadata are required for smoke testing."
}

$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$workingDirectory = Split-Path -Parent (Resolve-Path -LiteralPath $InstallerPath).Path
if (Test-ApplicationDetected -App $Application) {
    $stopwatch.Stop()
    Write-Warning "$($Application.id): smoke test skipped because the app is already present on the runner; the existing installation was left unchanged."
    return [pscustomobject]@{
        applicationId     = $Application.id
        status            = 'skipped'
        reason            = 'Already installed on runner'
        installExitCode   = $null
        reinstallExitCode = $null
        uninstallExitCode = $null
        durationSeconds   = [math]::Round($stopwatch.Elapsed.TotalSeconds, 1)
    }
}

$installCommandCompleted = $false
$installExitCode = $null
$reinstallExitCode = $null
$uninstallExitCode = $null
try {
    $installExitCode = Invoke-CatalogCommand `
        -Command $Application.package.installCommand `
        -Description 'install' `
        -WorkingDirectory $workingDirectory
    $installCommandCompleted = $true
    if (-not (Test-ApplicationDetected -App $Application)) {
        Invoke-CatalogCommand `
            -Command $Application.package.uninstallCommand `
            -Description 'cleanup after undetected install' `
            -WorkingDirectory $workingDirectory `
            -AllowProductNotInstalled | Out-Null
        $installCommandCompleted = $false
        throw "$($Application.id): install completed but the catalog detection rule did not match."
    }
    Write-Host "$($Application.id): catalog detection confirmed the installation."

    Write-Host "$($Application.id): running upgrade validation by reinstalling the same package silently."
    $reinstallExitCode = Invoke-CatalogCommand `
        -Command $Application.package.installCommand `
        -Description 'upgrade validation' `
        -WorkingDirectory $workingDirectory
    if (-not (Test-ApplicationDetected -App $Application)) {
        Invoke-CatalogCommand `
            -Command $Application.package.uninstallCommand `
            -Description 'cleanup after undetected upgrade validation' `
            -WorkingDirectory $workingDirectory `
            -AllowProductNotInstalled | Out-Null
        throw "$($Application.id): upgrade validation completed but the catalog detection rule did not match after the reinstall."
    }
    Write-Host "$($Application.id): upgrade validation confirmed the app remains detected after a no-prompt reinstall."

    $uninstallExitCode = Invoke-CatalogCommand `
        -Command $Application.package.uninstallCommand `
        -Description 'uninstall' `
        -WorkingDirectory $workingDirectory
    $installCommandCompleted = $false
    if (-not (Wait-ForApplicationRemoval -App $Application -TimeoutSeconds 180)) {
        throw "$($Application.id): uninstall completed but the catalog detection rule still matches after a 180s grace period."
    }
    Write-Host "$($Application.id): catalog detection confirmed removal."

    $stopwatch.Stop()
    return [pscustomobject]@{
        applicationId     = $Application.id
        status            = 'passed'
        reason            = 'Install, reinstall, detection, and uninstall verified'
        installExitCode   = $installExitCode
        reinstallExitCode = $reinstallExitCode
        uninstallExitCode = $uninstallExitCode
        durationSeconds   = [math]::Round($stopwatch.Elapsed.TotalSeconds, 1)
    }
}
finally {
    if ($installCommandCompleted) {
        Invoke-CatalogCommand `
            -Command $Application.package.uninstallCommand `
            -Description 'cleanup uninstall' `
            -WorkingDirectory $workingDirectory `
            -AllowProductNotInstalled | Out-Null
        $installCommandCompleted = $false
        if (-not (Wait-ForApplicationRemoval -App $Application -TimeoutSeconds 180)) {
            throw "$($Application.id): cleanup uninstall completed but the app is still detected after a 180s grace period."
        }
    }
}
