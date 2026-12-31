[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$InstallerPath,
    [Parameter(Mandatory)][ValidateSet('msi', 'exe')][string]$InstallerType
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $InstallerPath -PathType Leaf)) {
    throw "Installer was not found: $InstallerPath"
}

function Release-ComObjectSafely {
    param([object]$ComObject)
    if ($null -ne $ComObject) {
        try {
            [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($ComObject)
        }
        catch {
            # Ignore cleanup errors when object is already released.
        }
    }
}

function Get-MsiPropertyValue {
    param(
        [Parameter(Mandatory)][object]$Database,
        [Parameter(Mandatory)][string]$PropertyName
    )

    $view = $null
    $record = $null
    try {
        $query = "SELECT ``Value`` FROM Property WHERE ``Property``='$PropertyName'"
        $view = $Database.OpenView($query)
        $view.Execute()
        $record = $view.Fetch()
        if ($record) {
            return $record.StringData(1)
        }
        return $null
    }
    finally {
        if ($view) {
            try { $view.Close() } catch {}
        }
        Release-ComObjectSafely -ComObject $record
        Release-ComObjectSafely -ComObject $view
    }
}

if ($InstallerType -eq 'msi') {
    $resolvedPath = (Resolve-Path -LiteralPath $InstallerPath).Path
    $installer = $null
    $database = $null
    try {
        $installer = New-Object -ComObject WindowsInstaller.Installer
        $database = $installer.OpenDatabase($resolvedPath, 0)
        $productCode = Get-MsiPropertyValue -Database $database -PropertyName 'ProductCode'
        $version = Get-MsiPropertyValue -Database $database -PropertyName 'ProductVersion'
    }
    finally {
        Release-ComObjectSafely -ComObject $database
        Release-ComObjectSafely -ComObject $installer
        [GC]::Collect()
        [GC]::WaitForPendingFinalizers()
    }

    $metadata = [pscustomobject]@{
        version          = $version
        productCode      = $productCode
        installCommand   = "msiexec /i $([IO.Path]::GetFileName($InstallerPath)) /qn /norestart"
        uninstallCommand = if ($productCode) { "msiexec /x $productCode /qn /norestart" } else { $null }
        detectionRule    = [pscustomobject]@{ type = 'msi'; productCode = $productCode }
    }
    $metadata | ConvertTo-Json -Depth 10 -Compress
    exit 0
}

$file = Get-Item -LiteralPath $InstallerPath
$version = if (-not [string]::IsNullOrWhiteSpace($file.VersionInfo.ProductVersion)) {
    $file.VersionInfo.ProductVersion
}
else {
    $file.VersionInfo.FileVersion
}
if ([string]::IsNullOrWhiteSpace($version)) {
    throw "The EXE has no ProductVersion or FileVersion resource. Add install/uninstall commands and an explicit detection rule to the catalog."
}
$metadata = [pscustomobject]@{
    version          = $version
    productCode      = $null
    installCommand   = $null
    uninstallCommand = $null
    detectionRule    = [pscustomobject]@{ type = 'file'; path = $null; fileOrFolderName = $null; detectionMethod = 'exists' }
}
$metadata | ConvertTo-Json -Depth 10 -Compress
