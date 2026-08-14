$ErrorActionPreference = 'Continue'

$logDirectory = 'C:\NovaOS\Logs'
$logFile = Join-Path $logDirectory 'hardware-aware-tweaks.log'
if (-not (Test-Path -LiteralPath $logDirectory)) {
    New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
}

$script:failureCount = 0
$script:storNvmeDeviceParametersPath = 'HKLM:\SYSTEM\CurrentControlSet\Services\stornvme\Parameters\Device'
$script:pnpDevicePropertyAvailable = [bool](Get-Command Get-PnpDeviceProperty -ErrorAction SilentlyContinue)

function Write-NovaHardwareLog {
    param([string]$Message)
    Add-Content -LiteralPath $logFile -Value ('[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message)
}

function Register-Failure {
    param([string]$Message)
    $script:failureCount++
    Write-NovaHardwareLog ('FAIL: ' + $Message)
}

function Set-ServiceStartValue {
    param([string]$Name, [int]$Start)
    $path = 'HKLM:\SYSTEM\CurrentControlSet\Services\' + $Name
    if (-not (Test-Path -LiteralPath $path)) {
        Write-NovaHardwareLog ("Service/driver not present; skipped: {0}" -f $Name)
        return
    }
    try {
        New-ItemProperty -LiteralPath $path -Name Start -PropertyType DWord -Value $Start -Force -ErrorAction Stop | Out-Null
        Write-NovaHardwareLog ("Service/driver start restored: {0}={1}" -f $Name, $Start)
    } catch {
        Register-Failure ("Could not set {0} Start={1}: {2}" -f $Name, $Start, $_.Exception.Message)
    }
}

function Start-ServiceIfPresent {
    param([string]$Name)
    $path = 'HKLM:\SYSTEM\CurrentControlSet\Services\' + $Name
    if (-not (Test-Path -LiteralPath $path)) { return }
    try {
        $service = Get-Service -Name $Name -ErrorAction Stop
        if ($service.Status -eq 'Running') {
            Write-NovaHardwareLog ("Service already running: {0}" -f $Name)
            return
        }
        Start-Service -Name $Name -ErrorAction Stop
        Write-NovaHardwareLog ("Service started: {0}" -f $Name)
    } catch {
        Register-Failure ("Could not start service {0}: {1}" -f $Name, $_.Exception.Message)
    }
}

function Invoke-PowerCfgSetting {
    param([string]$Setting, [int]$Value)
    $arguments = @('-setacvalueindex', 'scheme_current', 'SUB_DISK', $Setting, [string]$Value)
    $output = @(& powercfg.exe @arguments 2>&1)
    if ($LASTEXITCODE -eq 0) {
        Write-NovaHardwareLog ("Power setting applied: SUB_DISK {0}={1}" -f $Setting, $Value)
    } else {
        Register-Failure ("powercfg failed for {0}={1}: {2}" -f $Setting, $Value, (($output -join ' ') -replace '\s+', ' '))
    }
}

function Remove-LegacyNvmeWildcard {
    param([string]$Name, [string]$LegacyRule)
    $path = $script:storNvmeDeviceParametersPath
    if (-not (Test-Path -LiteralPath $path)) { return }
    try {
        $property = Get-ItemProperty -LiteralPath $path -Name $Name -ErrorAction SilentlyContinue
        if ($null -eq $property) { return }
        $existing = @($property.$Name)
        $remaining = @($existing | Where-Object { [string]$_ -cne $LegacyRule })
        if ($remaining.Count -eq $existing.Count) { return }
        if ($remaining.Count -eq 0) {
            Remove-ItemProperty -LiteralPath $path -Name $Name -Force -ErrorAction Stop
        } else {
            New-ItemProperty -LiteralPath $path -Name $Name -PropertyType MultiString -Value $remaining -Force -ErrorAction Stop | Out-Null
        }
        Write-NovaHardwareLog ("Removed legacy wildcard NVMe rule: {0}" -f $Name)
    } catch {
        Register-Failure ("Could not clean legacy NVMe rule {0}: {1}" -f $Name, $_.Exception.Message)
    }
}

function Set-ControllerNvmeRule {
    param([string]$Name, [string]$ControllerMatch, [int]$Value)
    $path = $script:storNvmeDeviceParametersPath
    try {
        if (-not (Test-Path -LiteralPath $path)) {
            New-Item -Path $path -Force -ErrorAction Stop | Out-Null
        }
        $property = Get-ItemProperty -LiteralPath $path -Name $Name -ErrorAction SilentlyContinue
        $existing = @()
        if ($null -ne $property) { $existing = @($property.$Name) }
        $prefix = '^' + [regex]::Escape($ControllerMatch) + '\s+'
        $rules = @($existing | Where-Object { $_ -notmatch $prefix })
        $rules += ('{0} {1}' -f $ControllerMatch, $Value)
        New-ItemProperty -LiteralPath $path -Name $Name -PropertyType MultiString -Value $rules -Force -ErrorAction Stop | Out-Null
        Write-NovaHardwareLog ("NVMe controller rule applied: {0} -> {1}={2}" -f $ControllerMatch, $Name, $Value)
    } catch {
        Register-Failure ("Could not set NVMe controller rule {0}: {1}" -f $Name, $_.Exception.Message)
    }
}

function Get-DeviceParentId {
    param([string]$InstanceId)
    if (-not $script:pnpDevicePropertyAvailable) { return $null }
    try {
        return [string](Get-PnpDeviceProperty -InstanceId $InstanceId -KeyName 'DEVPKEY_Device_Parent' -ErrorAction Stop).Data
    } catch {
        return $null
    }
}

function Get-DeviceServiceName {
    param([string]$InstanceId)
    if (-not $script:pnpDevicePropertyAvailable) { return $null }
    try {
        return [string](Get-PnpDeviceProperty -InstanceId $InstanceId -KeyName 'DEVPKEY_Device_Service' -ErrorAction Stop).Data
    } catch {
        return $null
    }
}

Write-NovaHardwareLog 'Starting hardware-aware configuration.'

$computerSystem = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
$enclosures = @(Get-CimInstance Win32_SystemEnclosure -ErrorAction SilentlyContinue)
$batteries = @(Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)
$internalBatteryDevices = @(
    Get-PnpDevice -Class Battery -ErrorAction SilentlyContinue |
        Where-Object { $_.InstanceId -match '^ACPI\\' -or $_.FriendlyName -match 'Control Method Battery' }
)
$chassisTypes = @($enclosures | ForEach-Object { $_.ChassisTypes } | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ } | Sort-Object -Unique)
$portableChassisTypes = @(8, 9, 10, 11, 12, 14, 30, 31, 32)
$isPortableChassis = @($chassisTypes | Where-Object { $_ -in $portableChassisTypes }).Count -gt 0
$pcSystemType = if ($null -ne $computerSystem) { [int]$computerSystem.PCSystemType } else { 0 }
$isPortableSystemType = $pcSystemType -in @(2, 8)
$hasChassisClassification = @($chassisTypes | Where-Object { $_ -gt 2 }).Count -gt 0
$hasSystemTypeClassification = $pcSystemType -in @(1, 2, 3, 4, 5, 6, 7, 8)
$batteryFallback = (-not $hasChassisClassification) -and (-not $hasSystemTypeClassification) -and $batteries.Count -gt 0
$isLaptop = $isPortableChassis -or $isPortableSystemType -or ($internalBatteryDevices.Count -gt 0) -or $batteryFallback

Write-NovaHardwareLog ("System type: Laptop={0}; PCSystemType={1}; ChassisTypes={2}; Batteries={3}; InternalBatteryDevices={4}" -f $isLaptop, $computerSystem.PCSystemType, ($chassisTypes -join ','), $batteries.Count, $internalBatteryDevices.Count)

if ($isLaptop) {
    foreach ($entry in @(
        @{ Name = 'acpiex'; Start = 0 },
        @{ Name = 'DisplayEnhancementService'; Start = 3 },
        @{ Name = 'acpipagr'; Start = 3 },
        @{ Name = 'AcpiPmi'; Start = 3 },
        @{ Name = 'acpitime'; Start = 3 },
        @{ Name = 'GpuEnergyDrv'; Start = 3 },
        @{ Name = 'intelpmt'; Start = 3 },
        @{ Name = 'PRM'; Start = 0 },
        @{ Name = 'WmiAcpi'; Start = 3 },
        @{ Name = 'sdbus'; Start = 3 },
        @{ Name = 'sdstor'; Start = 3 },
        @{ Name = 'SpbCx'; Start = 3 },
        @{ Name = 'hidi2c'; Start = 3 },
        @{ Name = 'hidspi'; Start = 3 },
        @{ Name = 'HidSpiCx'; Start = 3 },
        @{ Name = 'mshidkmdf'; Start = 3 },
        @{ Name = 'mshidumdf'; Start = 3 },
        @{ Name = 'hidinterrupt'; Start = 3 },
        @{ Name = 'HidUsb'; Start = 3 },
        @{ Name = 'kbdclass'; Start = 3 },
        @{ Name = 'kbdhid'; Start = 3 },
        @{ Name = 'i8042prt'; Start = 3 },
        @{ Name = 'GPIOClx0101'; Start = 3 },
        @{ Name = 'CmBatt'; Start = 3 },
        @{ Name = 'HidBatt'; Start = 3 },
        @{ Name = 'UcmUcsiAcpiClient'; Start = 3 },
        @{ Name = 'umbus'; Start = 3 },
        @{ Name = 'CompositeBus'; Start = 3 },
        @{ Name = 'TabletInputService'; Start = 2 },
        @{ Name = 'TextInputManagementService'; Start = 2 },
        @{ Name = 'hidserv'; Start = 3 },
        @{ Name = 'GameInputSvc'; Start = 3 },
        @{ Name = 'stisvc'; Start = 3 }
    )) {
        Set-ServiceStartValue -Name $entry.Name -Start $entry.Start
    }
    foreach ($serviceName in @('TabletInputService', 'TextInputManagementService', 'hidserv', 'GameInputSvc', 'stisvc')) {
        Start-ServiceIfPresent -Name $serviceName
    }
    $isaBridges = @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -eq 'PCI standard ISA bridge' })
    foreach ($isaBridge in $isaBridges) {
        $enableOutput = @(& pnputil.exe /enable-device $isaBridge.InstanceId 2>&1)
        if ($LASTEXITCODE -eq 0) {
            Write-NovaHardwareLog ("PCI standard ISA bridge enabled: {0}" -f $isaBridge.InstanceId)
        } else {
            Register-Failure ("Could not enable PCI standard ISA bridge {0}: {1}" -f $isaBridge.InstanceId, (($enableOutput -join ' ') -replace '\s+', ' '))
        }
    }
    Write-NovaHardwareLog ("PCI standard ISA bridge devices found: {0}" -f $isaBridges.Count)
    Write-NovaHardwareLog 'Laptop service restoration completed; bam and dam were left disabled.'
} else {
    Write-NovaHardwareLog 'Desktop detected; laptop service restoration skipped.'
}

$systemDisk = $null
$physicalDisk = $null
$diskDrive = $null
$driveLetter = $env:SystemDrive.TrimEnd(':')
$primaryDiskError = $null
try {
    $systemPartition = Get-Partition -DriveLetter $driveLetter -ErrorAction Stop
    $systemDisk = $systemPartition | Get-Disk -ErrorAction Stop
    $diskDrive = Get-CimInstance Win32_DiskDrive -Filter ("Index={0}" -f $systemDisk.Number) -ErrorAction SilentlyContinue
} catch {
    $primaryDiskError = $_.Exception.Message
}

if ($null -eq $systemDisk -or $null -eq $diskDrive) {
    try {
        $systemDrive = $env:SystemDrive
        $legacyPartition = $null
        try {
            $legacyLogicalDisk = Get-CimInstance Win32_LogicalDisk -Filter ("DeviceID='{0}'" -f $systemDrive) -ErrorAction Stop
            if ($null -ne $legacyLogicalDisk) {
                $legacyPartition = Get-CimAssociatedInstance -InputObject $legacyLogicalDisk -Association Win32_LogicalDiskToPartition -ErrorAction Stop | Select-Object -First 1
            }
        } catch {
            Write-NovaHardwareLog ('CIM disk association fallback was unavailable: ' + $_.Exception.Message)
        }

        if ($null -eq $legacyPartition -and (Get-Command Get-WmiObject -ErrorAction SilentlyContinue)) {
            $legacyLogicalDisk = Get-WmiObject Win32_LogicalDisk -Filter ("DeviceID='{0}'" -f $systemDrive) -ErrorAction Stop
            if ($null -ne $legacyLogicalDisk) {
                $legacyPartition = @($legacyLogicalDisk.GetRelated('Win32_DiskPartition')) | Select-Object -First 1
            }
        }
        if ($null -eq $legacyPartition) { throw 'No Win32 disk partition is associated with the Windows drive.' }

        $legacyDisk = Get-CimInstance Win32_DiskDrive -Filter ("Index={0}" -f $legacyPartition.DiskIndex) -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $legacyDisk -and (Get-Command Get-WmiObject -ErrorAction SilentlyContinue)) {
            $legacyDisk = Get-WmiObject Win32_DiskDrive -Filter ("Index={0}" -f $legacyPartition.DiskIndex) -ErrorAction Stop | Select-Object -First 1
        }
        if ($null -eq $legacyDisk) { throw 'No Win32 disk drive is associated with the Windows partition.' }

        $diskDrive = $legacyDisk
        $legacyBusType = if ($legacyDisk.PNPDeviceID -match 'NVME' -or $legacyDisk.Model -match 'NVMe') {
            'NVMe'
        } elseif ([string]$legacyDisk.InterfaceType -in @('IDE', 'SCSI')) {
            'SATA'
        } else {
            [string]$legacyDisk.InterfaceType
        }
        $systemDisk = [pscustomobject]@{
            Number = [int]$legacyDisk.Index
            BusType = $legacyBusType
            Model = [string]$legacyDisk.Model
            UniqueId = [string]$legacyDisk.SerialNumber
        }
        if ([string]::IsNullOrWhiteSpace($primaryDiskError)) { $primaryDiskError = 'Storage cmdlets returned incomplete disk information.' }
        Write-NovaHardwareLog ("Windows system disk resolved through Win32 fallback after Storage cmdlet failure: {0}" -f $primaryDiskError)
    } catch {
        Register-Failure ("Could not resolve the Windows system disk. Storage cmdlets: {0}; Win32 fallback: {1}" -f $primaryDiskError, $_.Exception.Message)
    }
}

if ($null -ne $systemDisk) {
    $physicalDisk = Get-PhysicalDisk -ErrorAction SilentlyContinue | Where-Object {
        ([string]$_.DeviceId -eq [string]$systemDisk.Number) -or
        ($systemDisk.UniqueId -and $_.UniqueId -and ([string]$_.UniqueId -eq [string]$systemDisk.UniqueId)) -or
        ($diskDrive.Model -and $_.FriendlyName -and ([string]$_.FriendlyName -eq [string]$diskDrive.Model))
    } | Select-Object -First 1
}

$busType = if ($null -ne $systemDisk) { [string]$systemDisk.BusType } else { 'Unknown' }
$mediaType = if ($null -ne $physicalDisk) { [string]$physicalDisk.MediaType } else { 'Unknown' }
$diskModel = if ($null -ne $systemDisk -and $systemDisk.Model) { [string]$systemDisk.Model } elseif ($null -ne $diskDrive) { [string]$diskDrive.Model } else { 'Unknown' }
$storageClass = 'Unknown'
if ($busType -eq 'NVMe') {
    $storageClass = 'NVMe'
} elseif ($mediaType -eq 'HDD') {
    $storageClass = 'HDD'
} elseif ($busType -eq 'SATA' -and $mediaType -eq 'SSD') {
    $storageClass = 'SATA SSD'
} elseif ($mediaType -eq 'SSD') {
    $storageClass = 'SSD'
} elseif ($diskModel -match 'NVMe') {
    $storageClass = 'NVMe'
} elseif ($diskModel -match 'SSD') {
    $storageClass = 'SSD'
}

Write-NovaHardwareLog ("Windows disk: Number={0}; Class={1}; Bus={2}; Media={3}; Model={4}; PNP={5}" -f $systemDisk.Number, $storageClass, $busType, $mediaType, $diskModel, $diskDrive.PNPDeviceID)
if ($storageClass -eq 'Unknown') {
    Register-Failure 'Windows system-drive storage class could not be determined; storage-specific tuning was skipped.'
}

$legacyNvmeRules = @{
    IdlePowerMode = '* 0'
    DisableDSTThrottle = '* 1'
    InterruptCoalescingTime = '* 0'
    InterruptCoalescingEntry = '* 0'
}
foreach ($name in $legacyNvmeRules.Keys) {
    Remove-LegacyNvmeWildcard -Name $name -LegacyRule $legacyNvmeRules[$name]
}

if ($storageClass -eq 'HDD') {
    Set-ServiceStartValue -Name 'SysMain' -Start 2
    $prefetchPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management\PrefetchParameters'
    try {
        if (-not (Test-Path -LiteralPath $prefetchPath)) { New-Item -Path $prefetchPath -Force -ErrorAction Stop | Out-Null }
        New-ItemProperty -LiteralPath $prefetchPath -Name EnablePrefetcher -PropertyType DWord -Value 3 -Force -ErrorAction Stop | Out-Null
        New-ItemProperty -LiteralPath $prefetchPath -Name EnableSuperfetch -PropertyType DWord -Value 3 -Force -ErrorAction Stop | Out-Null
        New-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\WMI\Autologger\ReadyBoot' -Name Start -PropertyType DWord -Value 1 -Force -ErrorAction Stop | Out-Null
        foreach ($taskName in @('ResPriStaticDbSync', 'WsSwapAssessmentTask')) {
            Enable-ScheduledTask -TaskPath '\Microsoft\Windows\SysMain\' -TaskName $taskName -ErrorAction SilentlyContinue | Out-Null
        }
        Write-NovaHardwareLog 'HDD support applied: SysMain, Prefetch, Superfetch, ReadyBoot and SysMain tasks enabled.'
    } catch {
        Register-Failure ('Could not restore HDD support: ' + $_.Exception.Message)
    }
} elseif ($storageClass -in @('SATA SSD', 'SSD', 'NVMe')) {
    foreach ($setting in @(
        @{ Name = '0b2d69d7-a2a1-449c-9680-f91c70521c60'; Value = 0 },
        @{ Name = 'DISKMAXPOWER'; Value = 100 },
        @{ Name = 'DISKIDLE'; Value = 0 },
        @{ Name = 'DISKBURSTIGNORE'; Value = 0 }
    )) {
        Invoke-PowerCfgSetting -Setting $setting.Name -Value $setting.Value
    }
}

if ($storageClass -eq 'NVMe') {
    foreach ($setting in @(
        'd3d55efd-c1ff-424e-9dc3-441be7833010',
        'd639518a-e56d-4345-8af2-b9f32fb26109',
        'dab60367-53fe-4fbc-825e-521d069d2456',
        'dbc9e238-6de9-49e3-92cd-8c2b4946b472',
        'fc95af4d-40e7-4b6d-835a-56d131dbc80e',
        'DISKNVMENOPPME'
    )) {
        Invoke-PowerCfgSetting -Setting $setting -Value 0
    }

    $controllerMatch = $null
    $controllerService = $null
    $currentDeviceId = if ($null -ne $diskDrive) { [string]$diskDrive.PNPDeviceID } else { $null }
    for ($depth = 0; $depth -lt 10 -and $currentDeviceId; $depth++) {
        if ($currentDeviceId -match 'VEN_([0-9A-Fa-f]{4}).*DEV_([0-9A-Fa-f]{4}).*REV_([0-9A-Fa-f]{2})') {
            $controllerService = Get-DeviceServiceName -InstanceId $currentDeviceId
            if ($controllerService -ieq 'stornvme') {
                $controllerMatch = ('VEN_{0}&DEV_{1}&REV_{2}' -f $matches[1].ToUpperInvariant(), $matches[2].ToUpperInvariant(), $matches[3].ToUpperInvariant())
            }
            break
        }
        $parentId = Get-DeviceParentId -InstanceId $currentDeviceId
        if ([string]::IsNullOrWhiteSpace($parentId) -or $parentId -eq $currentDeviceId) { break }
        $currentDeviceId = $parentId
    }

    if ($controllerMatch) {
        Set-ControllerNvmeRule -Name 'IdlePowerMode' -ControllerMatch $controllerMatch -Value 0
        Set-ControllerNvmeRule -Name 'DisableDSTThrottle' -ControllerMatch $controllerMatch -Value 1
        Set-ControllerNvmeRule -Name 'InterruptCoalescingTime' -ControllerMatch $controllerMatch -Value 0
        Set-ControllerNvmeRule -Name 'InterruptCoalescingEntry' -ControllerMatch $controllerMatch -Value 0
    } else {
        Write-NovaHardwareLog ("StorNVMe controller was not resolved or uses another driver (Service={0}); device-specific StorNVMe rules were skipped." -f $controllerService)
    }

    try {
        New-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Classpnp' -Name NVMeDisablePerfThrottling -PropertyType DWord -Value 1 -Force -ErrorAction Stop | Out-Null
        Write-NovaHardwareLog 'NVMeDisablePerfThrottling enabled because the Windows system drive is NVMe.'
    } catch {
        Register-Failure ('Could not enable NVMeDisablePerfThrottling: ' + $_.Exception.Message)
    }
} else {
    Remove-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Classpnp' -Name NVMeDisablePerfThrottling -Force -ErrorAction SilentlyContinue
    Write-NovaHardwareLog 'NVMe-only system-drive settings skipped.'
}

if (-not $isLaptop) {
    try {
        $storagePowerValuesUpdated = 0
        $storagePowerFailures = 0
        Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Services' -Recurse -ErrorAction Stop | ForEach-Object {
            $serviceKey = $_
            foreach ($name in @('EnableHIPM', 'EnableDIPM', 'EnableHDDParking')) {
                if ($serviceKey.GetValueNames() -contains $name) {
                    try {
                        Set-ItemProperty -LiteralPath $serviceKey.PSPath -Name $name -Type DWord -Value 0 -Force -ErrorAction Stop
                        $storagePowerValuesUpdated++
                    } catch {
                        $storagePowerFailures++
                        Register-Failure ("Could not set {0}=0 at {1}: {2}" -f $name, $serviceKey.Name, $_.Exception.Message)
                    }
                }
            }
        }
        $storPortKeys = @(
            foreach ($enumRoot in @('HKLM:\SYSTEM\CurrentControlSet\Enum\PCI', 'HKLM:\SYSTEM\CurrentControlSet\Enum\SCSI')) {
                if (Test-Path -LiteralPath $enumRoot) {
                    Get-ChildItem -LiteralPath $enumRoot -Recurse -ErrorAction Stop | Where-Object { $_.PSChildName -ieq 'StorPort' }
                }
            }
        )
        foreach ($storPortKey in $storPortKeys) {
            try {
                New-ItemProperty -LiteralPath $storPortKey.PSPath -Name EnableIdlePowerManagement -PropertyType DWord -Value 0 -Force -ErrorAction Stop | Out-Null
            } catch {
                Register-Failure ("Could not disable StorPort idle power management at {0}: {1}" -f $storPortKey.Name, $_.Exception.Message)
            }
        }
        Write-NovaHardwareLog ("Desktop-only HIPM, DIPM, HDD parking and StorPort idle changes applied; values updated={0}; value failures={1}; StorPort keys={2}." -f $storagePowerValuesUpdated, $storagePowerFailures, $storPortKeys.Count)
    } catch {
        Register-Failure ('Desktop storage power sweep failed: ' + $_.Exception.Message)
    }
} else {
    Write-NovaHardwareLog 'Desktop-only storage power sweep skipped on laptop.'
}

$activateOutput = @(& powercfg.exe -setactive scheme_current 2>&1)
if ($LASTEXITCODE -ne 0) {
    Register-Failure ('Could not reactivate the current power scheme: ' + (($activateOutput -join ' ') -replace '\s+', ' '))
}

Write-NovaHardwareLog ("Hardware-aware configuration completed with {0} failure(s)." -f $script:failureCount)
if ($script:failureCount -eq 0) { exit 0 }
if ($script:failureCount -le 3) { exit 10 }
exit 1
