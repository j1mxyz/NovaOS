$ErrorActionPreference = 'Stop'

$sourceRoot = Join-Path $PSScriptRoot 'Nova'
$destinationRoot = Join-Path $env:ProgramFiles 'Nova'
$managedFiles = @(
    'NovaTaskbar.exe',
    'NovaSnipping.exe',
    'NovaToolbox.exe',
    'NvidiaContainerToggle.ps1'
)

function Invoke-WithRetry {
    param(
        [Parameter(Mandatory)]
        [scriptblock]$Action,
        [int]$Attempts = 5
    )

    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        try {
            & $Action
            return
        } catch {
            if ($attempt -eq $Attempts) { throw }
            Start-Sleep -Seconds 1
        }
    }
}

foreach ($fileName in $managedFiles) {
    $sourcePath = Join-Path $sourceRoot $fileName
    if (-not (Test-Path -LiteralPath $sourcePath -PathType Leaf)) {
        throw "Required packaged Nova file is missing: $sourcePath"
    }
}

New-Item -Path $destinationRoot -ItemType Directory -Force | Out-Null

$filesToUpdate = foreach ($fileName in $managedFiles) {
    $sourcePath = Join-Path $sourceRoot $fileName
    $destinationPath = Join-Path $destinationRoot $fileName

    if (-not (Test-Path -LiteralPath $destinationPath -PathType Leaf)) {
        $fileName
        continue
    }

    $sourceHash = (Get-FileHash -LiteralPath $sourcePath -Algorithm SHA256).Hash
    $destinationHash = (Get-FileHash -LiteralPath $destinationPath -Algorithm SHA256).Hash
    if ($sourceHash -cne $destinationHash) { $fileName }
}

if (@($filesToUpdate).Count -eq 0) {
    Write-Output 'Nova applications are already current.'
    exit 0
}

$stageRoot = Join-Path $env:ProgramData ('Nova\InstallStage-' + [guid]::NewGuid().ToString('N'))
New-Item -Path $stageRoot -ItemType Directory -Force | Out-Null

try {
    foreach ($fileName in $filesToUpdate) {
        $sourcePath = Join-Path $sourceRoot $fileName
        $stagePath = Join-Path $stageRoot $fileName
        Copy-Item -LiteralPath $sourcePath -Destination $stagePath -Force

        $sourceHash = (Get-FileHash -LiteralPath $sourcePath -Algorithm SHA256).Hash
        $stageHash = (Get-FileHash -LiteralPath $stagePath -Algorithm SHA256).Hash
        if ($sourceHash -cne $stageHash) {
            throw "Staging verification failed for $fileName"
        }
    }

    Get-Process -Name 'NovaTaskbar','NovaSnipping','NovaToolbox' -ErrorAction SilentlyContinue |
        Stop-Process -Force -ErrorAction SilentlyContinue

    $deadline = (Get-Date).AddSeconds(10)
    while ((Get-Process -Name 'NovaTaskbar','NovaSnipping','NovaToolbox' -ErrorAction SilentlyContinue) -and
           (Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 250
    }

    if (Get-Process -Name 'NovaTaskbar','NovaSnipping','NovaToolbox' -ErrorAction SilentlyContinue) {
        throw 'A Nova application is still running and its files cannot be safely replaced.'
    }

    foreach ($fileName in $filesToUpdate) {
        $stagePath = Join-Path $stageRoot $fileName
        $destinationPath = Join-Path $destinationRoot $fileName
        $backupPath = "$destinationPath.nova-backup"
        $hadExistingFile = Test-Path -LiteralPath $destinationPath -PathType Leaf

        try {
            if ($hadExistingFile) {
                Invoke-WithRetry { Copy-Item -LiteralPath $destinationPath -Destination $backupPath -Force }
            }

            Invoke-WithRetry { Copy-Item -LiteralPath $stagePath -Destination $destinationPath -Force }

            $stageHash = (Get-FileHash -LiteralPath $stagePath -Algorithm SHA256).Hash
            $installedHash = (Get-FileHash -LiteralPath $destinationPath -Algorithm SHA256).Hash
            if ($stageHash -cne $installedHash) {
                throw "Installed-file verification failed for $fileName"
            }

            Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
            Write-Output "Updated and verified: $destinationPath"
        } catch {
            if ($hadExistingFile -and (Test-Path -LiteralPath $backupPath -PathType Leaf)) {
                Copy-Item -LiteralPath $backupPath -Destination $destinationPath -Force
            }
            throw
        }
    }
} finally {
    Remove-Item -LiteralPath $stageRoot -Recurse -Force -ErrorAction SilentlyContinue
}

exit 0
