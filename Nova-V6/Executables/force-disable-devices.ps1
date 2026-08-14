$ErrorActionPreference = 'Continue'

$LogDir = 'C:\NovaOS\Logs'
$LogFile = Join-Path $LogDir 'force-disable-devices.log'

if (-not (Test-Path -LiteralPath $LogDir)) {
    New-Item -Path $LogDir -ItemType Directory -Force | Out-Null
}

function Write-DeviceLog {
    param([string]$Message)
    Add-Content -LiteralPath $LogFile -Value ('[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message)
}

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

Write-DeviceLog ("Hardware classification: Laptop={0}; PCSystemType={1}; ChassisTypes={2}; Batteries={3}; InternalBatteryDevices={4}" -f $isLaptop, $pcSystemType, ($chassisTypes -join ','), $batteries.Count, $internalBatteryDevices.Count)

$friendlyNames = @(
    'Virtual Device Enumerator',
    'System speaker',
    'Microsoft GS Wavetable Synth',
    'High Precision Event Timer',
    'Microsoft Kernel Debug Network Adapter',
    'Microsoft Virtual Drive Enumerator',
    'Microsoft RRAS Root Enumerator',
    'Numeric Data Processor',
    'System Timer',
    'WAN Miniport (IKEv2)',
    'WAN Miniport (IP)',
    'WAN Miniport (IPv6)',
    'WAN Miniport (L2TP)',
    'WAN Miniport (Network Monitor)',
    'WAN Miniport (PPPOE)',
    'WAN Miniport (PPTP)',
    'WAN Miniport (SSTP)',
    'NVIDIA Virtual Audio Device (Wave Extensible) (WDM)',
    'NvModuleTracker Device'
)

$desktopOnlyFriendlyNames = @(
    'ACPI Processor Aggregator',
    'ACPI Wake Alarm',
    'ACPI Thermal Zone',
    'Microsoft Windows Management Interface for ACPI',
    'Intel(R) Platform Monitoring Technology Device',
    'Direct memory access controller',
    'UMBus Root Bus Enumerator',
    'AMD PSP',
    'Base System Device',
    'Composite Bus Enumerator',
    'Intel Management Engine',
    'Programmable interrupt controller',
    'NDIS Virtual Network Adapter Enumerator',
    'PCI Encryption/Decryption Controller',
    'PCI Memory Controller',
    'PCI standard ISA bridge',
    'System board',
    'Microsoft Device Association Root Enumerator'
)

$instanceIds = @('ROOT\SPACEPORT\0000')

$desktopOnlyInstanceIds = @(
    'ACPI\PNP0C0C\AA',
    'ACPI\PNP0C14\ASUSLEDCONTROLWMI',
    'ACPI\PNP0C14\ASUSMBSWINTERFACE',
    'ACPI\PNP0C14\AOD',
    'ACPI\PNP0C14\AWW',
    'SWD\RADIO{3DB5895D-CC28-44B3-AD3D-6F01A782B8D2}'
)

if (-not $isLaptop) {
    $friendlyNames += $desktopOnlyFriendlyNames
    $instanceIds += $desktopOnlyInstanceIds
}

function Get-DeviceServiceName {
    param([string]$InstanceId)
    try {
        return [string](Get-PnpDeviceProperty -InstanceId $InstanceId -KeyName 'DEVPKEY_Device_Service' -ErrorAction Stop).Data
    } catch {
        return ''
    }
}

function Test-IsProtectedDevice {
    param($Device)

    if ("$($Device.Class)" -match '^(Battery|Keyboard|HIDClass)$') { return $true }
    if (-not $isLaptop) { return $false }

    $service = Get-DeviceServiceName -InstanceId $Device.InstanceId
    $identity = "$($Device.InstanceId) $($Device.FriendlyName) $service"
    return ($identity -match '(^|\s)(ACPI|HID|I2C|GPIO|SD)\\|Battery|Keyboard|Touchpad|Touchscreen|Control Method Battery|AC Adapter|UMBus|Composite Bus|CmBatt|HidBatt|HIDI2C|HidSpi|SpbCx|SDBus|SDStor|GPIO|I2C|KbdClass|KbdHid|i8042prt|UcmUcsi')
}

$devices = [System.Collections.Generic.List[object]]::new()

foreach ($friendlyName in $friendlyNames) {
    Get-PnpDevice -FriendlyName $friendlyName -ErrorAction SilentlyContinue |
        ForEach-Object { $devices.Add($_) }
}

foreach ($instanceId in $instanceIds) {
    Get-PnpDevice -InstanceId $instanceId -ErrorAction SilentlyContinue |
        ForEach-Object { $devices.Add($_) }
}

$failures = 0
foreach ($device in ($devices | Sort-Object InstanceId -Unique)) {
    if (Test-IsProtectedDevice -Device $device) {
        Write-DeviceLog "PROTECTED $($device.FriendlyName) [$($device.InstanceId)]"
        continue
    }
    & pnputil.exe /disable-device $device.InstanceId 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) {
        Write-DeviceLog "DISABLED $($device.FriendlyName) [$($device.InstanceId)]"
    } else {
        $failures++
        Write-DeviceLog "FAILED $($device.FriendlyName) [$($device.InstanceId)] exit=$LASTEXITCODE"
    }
}

Write-DeviceLog "Completed: matched=$($devices.Count), failures=$failures"

if ($failures -gt 0) {
    exit 10
}

exit 0
