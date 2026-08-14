$ErrorActionPreference = 'SilentlyContinue'

$LogDir  = 'C:\NovaOS\Logs'
$LogFile = "$LogDir\disable-device-power-saving.log"

if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }

function Log($msg) {
    Add-Content -Path $LogFile -Value "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $msg"
}

$results = New-Object System.Collections.Generic.List[object]

function Add-Result {
    param([string]$Area, [string]$Target, [bool]$Success, [string]$Message)
    $null = $results.Add([pscustomobject]@{ Area = $Area; Target = $Target; Success = $Success; Message = $Message })
    $status = if ($Success) { 'OK' } else { 'FAIL' }
    Log "$status [$Area] $Target - $Message"
}

Log 'Starting device power saving disable'

$computerSystem = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
$enclosures = @(Get-CimInstance Win32_SystemEnclosure -ErrorAction SilentlyContinue)
$batteries = @(Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)
$internalBatteryDevices = @(
    Get-PnpDevice -Class Battery -ErrorAction SilentlyContinue |
        Where-Object { $_.InstanceId -match '^ACPI\\' -or $_.FriendlyName -match 'Control Method Battery' }
)
$chassisTypes = @($enclosures | ForEach-Object { $_.ChassisTypes } | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ } | Sort-Object -Unique)
$portableChassisTypes = @(8, 9, 10, 11, 12, 14, 30, 31, 32)
$pcSystemType = if ($null -ne $computerSystem) { [int]$computerSystem.PCSystemType } else { 0 }
$isPortableChassis = @($chassisTypes | Where-Object { $_ -in $portableChassisTypes }).Count -gt 0
$isPortableSystemType = $pcSystemType -in @(2, 8)
$hasChassisClassification = @($chassisTypes | Where-Object { $_ -gt 2 }).Count -gt 0
$hasSystemTypeClassification = $pcSystemType -in @(1, 2, 3, 4, 5, 6, 7, 8)
$batteryFallback = (-not $hasChassisClassification) -and (-not $hasSystemTypeClassification) -and $batteries.Count -gt 0
$isLaptop = $isPortableChassis -or $isPortableSystemType -or ($internalBatteryDevices.Count -gt 0) -or $batteryFallback
Log ("Hardware classification: Laptop={0}; PCSystemType={1}; ChassisTypes={2}; Batteries={3}; InternalBatteryDevices={4}" -f $isLaptop, $computerSystem.PCSystemType, ($chassisTypes -join ','), $batteries.Count, $internalBatteryDevices.Count)

$pnpNameMap = @{}
try {
    @(Get-WmiObject -Class Win32_PnPEntity -ErrorAction Stop) | ForEach-Object {
        if ($_.PNPDeviceID -and -not $pnpNameMap.ContainsKey($_.PNPDeviceID)) {
            if ([string]::IsNullOrWhiteSpace($_.Name)) {
                $pnpNameMap[$_.PNPDeviceID] = $_.PNPDeviceID
            } else {
                $pnpNameMap[$_.PNPDeviceID] = $_.Name
            }
        }
    }
} catch {
    Add-Result 'Environment' 'Win32_PnPEntity' $false $_.Exception.Message
}

function Resolve-DeviceLabel {
    param([string]$Id)
    if ([string]::IsNullOrWhiteSpace($Id)) { return $Id }
    if ($pnpNameMap.ContainsKey($Id)) { return $pnpNameMap[$Id] }
    if ($Id -match '^(.*)_\d+$') {
        if ($pnpNameMap.ContainsKey($matches[1])) { return $pnpNameMap[$matches[1]] }
    }
    return $Id
}

function Apply-WmiDisable {
    param([string]$ClassName, [string]$Area)
    try {
        $items = @(Get-WmiObject -Namespace root\wmi -Class $ClassName -ErrorAction Stop)
    } catch {
        Add-Result $Area $ClassName $false ("Query failed: " + $_.Exception.Message)
        return
    }
    if (-not $items -or $items.Count -eq 0) {
        Add-Result $Area $ClassName $true 'No applicable devices found.'
        return
    }
    foreach ($item in $items) {
        $instanceName = [string]$item.InstanceName
        $label = Resolve-DeviceLabel $instanceName
        try {
            $current = $false
            if ($null -ne $item.Enable) { $current = [bool]$item.Enable }
            if ($current) {
                $item.Enable = $false
                $null = $item.Put()
                Add-Result $Area $label $true ("Disabled. InstanceName=" + $instanceName)
            } else {
                Add-Result $Area $label $true ("Already disabled. InstanceName=" + $instanceName)
            }
        } catch {
            Add-Result $Area $label $false ("Failed. InstanceName=" + $instanceName + " Error=" + $_.Exception.Message)
        }
    }
}

if ($isLaptop) {
    Add-Result 'Allow turn-off to save power' 'Laptop non-network devices' $true 'Broad device power-management disable skipped; network and USB handling remains enabled.'
} else {
    Apply-WmiDisable -ClassName 'MSPower_DeviceEnable' -Area 'Allow turn-off to save power'
}
Apply-WmiDisable -ClassName 'MSPower_DeviceWakeEnable' -Area 'Allow wake computer'

try {
    $wakeDevices = @(& powercfg -devicequery wake_programmable 2>$null | Where-Object { $_ -and $_.Trim() })
    if (-not $wakeDevices -or $wakeDevices.Count -eq 0) {
        Add-Result 'Wake disable via powercfg' 'wake_programmable' $true 'No wake-programmable devices found.'
    } else {
        foreach ($deviceName in $wakeDevices) {
            try {
                $output = @(& powercfg -devicedisablewake "$deviceName" 2>&1)
                if ($LASTEXITCODE -eq 0) {
                    Add-Result 'Wake disable via powercfg' $deviceName $true 'Wake disabled via powercfg.'
                } else {
                    Add-Result 'Wake disable via powercfg' $deviceName $false (($output -join ' ') -replace '\s+', ' ')
                }
            } catch {
                Add-Result 'Wake disable via powercfg' $deviceName $false $_.Exception.Message
            }
        }
    }
} catch {
    Add-Result 'Wake disable via powercfg' 'powercfg' $false $_.Exception.Message
}

try {
    Import-Module NetAdapter -ErrorAction Stop | Out-Null
} catch {
    Add-Result 'Network adapter power management' 'NetAdapter module' $false $_.Exception.Message
}

if (Get-Command Disable-NetAdapterPowerManagement -ErrorAction SilentlyContinue) {
    try {
        $adapters = @(Get-NetAdapter -IncludeHidden -ErrorAction Stop)
    } catch {
        $adapters = @()
        Add-Result 'Network adapter power management' 'Get-NetAdapter' $false $_.Exception.Message
    }
    if (-not $adapters -or $adapters.Count -eq 0) {
        Add-Result 'Network adapter power management' 'Adapters' $true 'No network adapters found.'
    } else {
        foreach ($adapter in $adapters) {
            $target = $adapter.Name
            if (-not [string]::IsNullOrWhiteSpace($adapter.InterfaceDescription)) {
                $target = $adapter.Name + ' | ' + $adapter.InterfaceDescription
            }
            try {
                Disable-NetAdapterPowerManagement -Name $adapter.Name -IncludeHidden -ErrorAction Stop | Out-Null
                Add-Result 'Network adapter power management' $target $true 'Disable-NetAdapterPowerManagement applied.'
            } catch {
                Add-Result 'Network adapter power management' $target $false $_.Exception.Message
            }
        }
    }
} else {
    Add-Result 'Network adapter power management' 'Disable-NetAdapterPowerManagement' $false 'Cmdlet not available on this system.'
}

function Format-RegistryValue {
    param($Value, [string]$Kind)
    if ($null -eq $Value) { return '<missing>' }
    $suffix = ''
    if (-not [string]::IsNullOrWhiteSpace($Kind)) {
        $suffix = ' (' + $Kind + ')'
    }
    if ($Value -is [byte[]]) {
        if ($Value.Length -eq 0) { return '[]' + $suffix }
        return ('[' + (($Value | ForEach-Object { $_.ToString('X2') }) -join ' ') + ']') + $suffix
    }
    if ($Value -is [System.Array]) {
        return ('[' + (($Value | ForEach-Object { [string]$_ }) -join ', ') + ']') + $suffix
    }
    return ([string]$Value) + $suffix
}

function Convert-RegistryValueToInt {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [byte[]]) {
        if ($Value.Length -eq 0) { return 0 }
        $buffer = New-Object byte[] 4
        [Array]::Copy($Value, $buffer, [Math]::Min($Value.Length, 4))
        return [BitConverter]::ToInt32($buffer, 0)
    }
    if ($Value -is [System.Array]) {
        if ($Value.Count -eq 0) { return 0 }
        try { return [int]$Value[0] } catch { return $null }
    }
    try { return [int]$Value } catch { return $null }
}

# Create/force core USB power values under Device Parameters (creates if missing)
$usbRoots = @(
    'HKLM:\SYSTEM\CurrentControlSet\Enum\USB',
    'HKLM:\SYSTEM\CurrentControlSet\Enum\USBSTOR',
    'HKLM:\SYSTEM\CurrentControlSet\Enum\USBPRINT',
    'HKLM:\SYSTEM\CurrentControlSet\Enum\BTHUSB'
)
$usbValueNames = @(
    'EnhancedPowerManagementEnabled',
    'SelectiveSuspendEnabled',
    'EnableSelectiveSuspend',
    'AllowIdleIrpInD3'
)
$usbDeviceParamPaths = @()
foreach ($root in $usbRoots) {
    if (Test-Path -LiteralPath $root) {
        $found = @(Get-ChildItem -LiteralPath $root -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.PSChildName -eq 'Device Parameters' } |
            Select-Object -ExpandProperty PSPath)
        if ($found.Count -gt 0) {
            $usbDeviceParamPaths += $found
        } else {
            Add-Result 'USB per-device registry' $root $true 'Root present but no Device Parameters keys found.'
        }
    } else {
        Add-Result 'USB per-device registry' $root $true 'Root not present on this system.'
    }
}
$usbDeviceParamPaths = @($usbDeviceParamPaths | Sort-Object -Unique)
if (-not $usbDeviceParamPaths -or $usbDeviceParamPaths.Count -eq 0) {
    Add-Result 'USB per-device registry' 'USB roots' $true 'No USB Device Parameters keys found.'
} else {
    foreach ($path in $usbDeviceParamPaths) {
        try {
            $keyItem = Get-Item -LiteralPath $path -ErrorAction Stop
            $relative = $keyItem.Name -replace '^HKEY_LOCAL_MACHINE\\SYSTEM\\CurrentControlSet\\Enum\\', ''
            $pnpId = $relative -replace '\\Device Parameters$', ''
            $label = Resolve-DeviceLabel $pnpId
            $notes = New-Object System.Collections.Generic.List[string]
            $allOk = $true
            foreach ($valueName in $usbValueNames) {
                try {
                    $before = $null
                    $beforeKind = $null
                    $valueExists = $false
                    try {
                        if ($keyItem.GetValueNames() -contains $valueName) {
                            $valueExists = $true
                            $beforeKind = [string]$keyItem.GetValueKind($valueName)
                            $before = $keyItem.GetValue($valueName, $null, 'DoNotExpandEnvironmentNames')
                        }
                    } catch {
                        $valueExists = $false
                        $before = $null
                        $beforeKind = $null
                    }
                    if (-not $valueExists) {
                        New-ItemProperty -LiteralPath $path -Name $valueName -PropertyType DWord -Value 0 -Force -ErrorAction Stop | Out-Null
                        $notes.Add($valueName + '=0 created')
                        continue
                    }
                    if ($beforeKind -ne 'DWord') {
                        Remove-ItemProperty -LiteralPath $path -Name $valueName -Force -ErrorAction Stop
                        New-ItemProperty -LiteralPath $path -Name $valueName -PropertyType DWord -Value 0 -Force -ErrorAction Stop | Out-Null
                        $notes.Add($valueName + ': ' + (Format-RegistryValue -Value $before -Kind $beforeKind) + ' -> 0 (recreated as DWord)')
                        continue
                    }
                    Set-ItemProperty -LiteralPath $path -Name $valueName -Value 0 -ErrorAction Stop
                    $beforeInt = Convert-RegistryValueToInt -Value $before
                    if ($null -eq $beforeInt) {
                        $notes.Add($valueName + ': ' + (Format-RegistryValue -Value $before -Kind $beforeKind) + ' -> 0')
                    } elseif ($beforeInt -eq 0) {
                        $notes.Add($valueName + ' already 0')
                    } else {
                        $notes.Add($valueName + ': ' + [string]$beforeInt + ' -> 0')
                    }
                } catch {
                    $allOk = $false
                    $notes.Add($valueName + ' failed: ' + $_.Exception.Message)
                }
            }
            Add-Result 'USB per-device registry' ($label + ' | ' + $pnpId) $allOk ($notes -join '; ')
        } catch {
            Add-Result 'USB per-device registry' $path $false $_.Exception.Message
        }
    }
}

# Full Enum sweep: update existing power-related values across all devices
if ($isLaptop) {
    $enumZeroNames = @(
        'EnhancedPowerManagementEnabled', 'DeviceSelectiveSuspended', 'EnableSelectiveSuspend',
        'SelectiveSuspendEnabled', 'SelectiveSuspendOn', 'SelectiveSuspendTimeout',
        'D3ColdSupported'
    )
    $enumOneNames = @('DisableD3Cold')
} else {
    $enumZeroNames = @(
        'EnhancedPowerManagementEnabled', 'AllowIdleIrpInD3', 'DeviceSelectiveSuspended',
        'DeviceResetNotificationEnabled', 'EnableSelectiveSuspend', 'SelectiveSuspendEnabled',
        'SelectiveSuspendOn', 'SelectiveSuspendTimeout', 'WaitWakeEnabled', 'WakeEnabled',
        'D3ColdSupported', 'WdfDirectedPowerTransitionEnable', 'EnableIdlePowerManagement',
        'IdleInWorkingState', 'IdleTimeoutInMS', 'IdleTimeoutPeriodInMilliSec',
        'MinimumIdleTimeoutInMS', 'EnableHIPM', 'EnableHDDParking', 'EnableDIPM',
        'SuppressInputInCS', 'SystemInputSuppressionEnabled', 'WdfDefaultIdleInWorkingState',
        'WdfDirectedPowerTransitionChildrenOptional', 'WdfUseWdfTimerForPofx', 'SleepstudyState'
    )
    $enumOneNames = @(
        'DisableD3Cold', 'DisableIdlePowerManagement', 'DisableRuntimePowerManagement',
        'EnhancedPowerManagementUseMonitor'
    )
}

$enumTouched = 0
$enumFailed = 0
Get-ChildItem HKLM:\SYSTEM\CurrentControlSet\Enum -Recurse -ErrorAction SilentlyContinue | ForEach-Object {
    $p = $_.PSPath
    try {
        $props = Get-ItemProperty $p -ErrorAction Stop
        if (-not $props) { return }
        $props.PSObject.Properties | ForEach-Object {
            try {
                if ($_.Name -in $enumZeroNames) {
                    Set-ItemProperty $p $_.Name 0 -Type DWord -Force -ErrorAction Stop
                    $script:enumTouched++
                } elseif ($_.Name -in $enumOneNames) {
                    Set-ItemProperty $p $_.Name 1 -Type DWord -Force -ErrorAction Stop
                    $script:enumTouched++
                }
            } catch {
                $script:enumFailed++
            }
        }
    } catch {}
}
Add-Result 'Enum power registry sweep' 'HKLM\SYSTEM\CurrentControlSet\Enum' ($enumFailed -eq 0) ("Updated $enumTouched existing values; $enumFailed failures")

$successCount = @($results | Where-Object { $_.Success }).Count
$failureCount = @($results | Where-Object { -not $_.Success }).Count
$totalCount = $successCount + $failureCount
$successRatio = 0
if ($totalCount -gt 0) {
    $successRatio = $successCount / $totalCount
}

if ($failureCount -eq 0) {
    Log "Done - success: $successCount, failed: $failureCount"
    exit 0
} elseif ($totalCount -gt 0 -and $successRatio -ge 0.75) {
    Log "Done - partial success: $successCount succeeded, $failureCount failed, rate: $([math]::Round(($successRatio * 100), 2))%"
    exit 10
} else {
    Log "Done - too many failures: $successCount succeeded, $failureCount failed, rate: $([math]::Round(($successRatio * 100), 2))%"
    exit 1
}
