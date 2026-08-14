#Requires -RunAsAdministrator

$MP = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
$MMCSS = 'HKLM:\SYSTEM\CurrentControlSet\Services\MMCSS'
$LogDir = 'C:\NovaOS\Logs'
$LogFile = "$LogDir\mmcss-nic.log"

if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }

function Log($msg) {
    Add-Content -Path $LogFile -Value "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $msg"
}

function Set-Reg($Path, $Name, $Type, $Value) {
    if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
    Set-ItemProperty -Path $Path -Name $Name -Type $Type -Value $Value -Force
}

function Resolve-DriverImagePath {
    param([string]$ServiceName)

    if (-not $ServiceName) { return $null }

    $imagePath = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName" -Name 'ImagePath' -ErrorAction SilentlyContinue).ImagePath
    if (-not $imagePath) { return $null }

    $resolved = [Environment]::ExpandEnvironmentVariables([string]$imagePath).Trim()
    if ($resolved.StartsWith('"')) {
        $closingQuote = $resolved.IndexOf('"', 1)
        if ($closingQuote -gt 1) { $resolved = $resolved.Substring(1, $closingQuote - 1) }
    } else {
        $resolved = ($resolved -split '\s+', 2)[0]
    }

    if ($resolved.StartsWith('\??\')) { $resolved = $resolved.Substring(4) }
    if ($resolved.StartsWith('\\?\')) { $resolved = $resolved.Substring(4) }

    if ($resolved -match '^(?i)\\SystemRoot\\') {
        $resolved = Join-Path $env:SystemRoot $resolved.Substring(12)
    } elseif ($resolved -match '^(?i)System32\\') {
        $resolved = Join-Path $env:SystemRoot $resolved
    } elseif (-not [IO.Path]::IsPathRooted($resolved)) {
        $resolved = Join-Path $env:SystemRoot $resolved
    }

    return $resolved
}

function Convert-RvaToFileOffset {
    param(
        [byte[]]$Bytes,
        [uint32]$Rva,
        [int]$SectionTableOffset,
        [int]$SectionCount
    )

    for ($i = 0; $i -lt $SectionCount; $i++) {
        $sectionOffset = $SectionTableOffset + ($i * 40)
        if (($sectionOffset + 40) -gt $Bytes.Length) { break }

        $virtualSize = [BitConverter]::ToUInt32($Bytes, $sectionOffset + 8)
        $virtualAddress = [BitConverter]::ToUInt32($Bytes, $sectionOffset + 12)
        $rawSize = [BitConverter]::ToUInt32($Bytes, $sectionOffset + 16)
        $rawPointer = [BitConverter]::ToUInt32($Bytes, $sectionOffset + 20)
        $span = [Math]::Max([uint64]$virtualSize, [uint64]$rawSize)

        if ([uint64]$Rva -ge [uint64]$virtualAddress -and [uint64]$Rva -lt ([uint64]$virtualAddress + $span)) {
            $fileOffset = [uint64]$rawPointer + ([uint64]$Rva - [uint64]$virtualAddress)
            if ($fileOffset -lt [uint64]$Bytes.Length) { return [int]$fileOffset }
        }
    }

    return $null
}

function Read-AsciiZeroTerminated {
    param(
        [byte[]]$Bytes,
        [int]$Offset
    )

    if ($Offset -lt 0 -or $Offset -ge $Bytes.Length) { return $null }

    $end = $Offset
    while ($end -lt $Bytes.Length -and $Bytes[$end] -ne 0 -and ($end - $Offset) -lt 512) { $end++ }
    if ($end -le $Offset) { return $null }

    return [Text.Encoding]::ASCII.GetString($Bytes, $Offset, $end - $Offset)
}

function Get-PeImportNames {
    param([byte[]]$Bytes)

    try {
        if ($Bytes.Length -lt 256 -or $Bytes[0] -ne 0x4D -or $Bytes[1] -ne 0x5A) { return @() }

        $peOffset = [BitConverter]::ToInt32($Bytes, 0x3C)
        if ($peOffset -lt 0 -or ($peOffset + 24) -gt $Bytes.Length) { return @() }
        if ([BitConverter]::ToUInt32($Bytes, $peOffset) -ne 0x00004550) { return @() }

        $sectionCount = [BitConverter]::ToUInt16($Bytes, $peOffset + 6)
        $optionalHeaderSize = [BitConverter]::ToUInt16($Bytes, $peOffset + 20)
        $optionalHeaderOffset = $peOffset + 24
        if (($optionalHeaderOffset + $optionalHeaderSize) -gt $Bytes.Length) { return @() }

        $magic = [BitConverter]::ToUInt16($Bytes, $optionalHeaderOffset)
        if ($magic -eq 0x10B) {
            $dataDirectoryOffset = $optionalHeaderOffset + 96
        } elseif ($magic -eq 0x20B) {
            $dataDirectoryOffset = $optionalHeaderOffset + 112
        } else {
            return @()
        }

        if (($dataDirectoryOffset + 16) -gt $Bytes.Length) { return @() }
        $importRva = [BitConverter]::ToUInt32($Bytes, $dataDirectoryOffset + 8)
        $importSize = [BitConverter]::ToUInt32($Bytes, $dataDirectoryOffset + 12)
        if ($importRva -eq 0) { return @() }

        $sectionTableOffset = $optionalHeaderOffset + $optionalHeaderSize
        $importOffset = Convert-RvaToFileOffset -Bytes $Bytes -Rva $importRva -SectionTableOffset $sectionTableOffset -SectionCount $sectionCount
        if ($null -eq $importOffset) { return @() }

        $imports = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        $descriptorOffset = $importOffset
        $descriptorLimit = if ($importSize -gt 0) { [Math]::Min($Bytes.Length, $importOffset + [int]$importSize) } else { $Bytes.Length }

        while (($descriptorOffset + 20) -le $descriptorLimit) {
            $originalFirstThunk = [BitConverter]::ToUInt32($Bytes, $descriptorOffset)
            $timeDateStamp = [BitConverter]::ToUInt32($Bytes, $descriptorOffset + 4)
            $forwarderChain = [BitConverter]::ToUInt32($Bytes, $descriptorOffset + 8)
            $nameRva = [BitConverter]::ToUInt32($Bytes, $descriptorOffset + 12)
            $firstThunk = [BitConverter]::ToUInt32($Bytes, $descriptorOffset + 16)

            if (($originalFirstThunk -bor $timeDateStamp -bor $forwarderChain -bor $nameRva -bor $firstThunk) -eq 0) { break }

            $nameOffset = Convert-RvaToFileOffset -Bytes $Bytes -Rva $nameRva -SectionTableOffset $sectionTableOffset -SectionCount $sectionCount
            if ($null -ne $nameOffset) {
                $name = Read-AsciiZeroTerminated -Bytes $Bytes -Offset $nameOffset
                if ($name) { [void]$imports.Add($name.ToLowerInvariant()) }
            }

            $descriptorOffset += 20
        }

        return @($imports)
    } catch {
        return @()
    }
}

function Get-ServiceNameFromAdapterClassPath {
    param([string]$AdapterPath)

    if (-not $AdapterPath -or -not (Test-Path $AdapterPath)) { return $null }

    $serviceName = (Get-ItemProperty (Join-Path $AdapterPath 'Ndi') -Name 'Service' -ErrorAction SilentlyContinue).Service
    if (-not $serviceName) {
        $serviceName = (Get-ItemProperty $AdapterPath -Name 'Service' -ErrorAction SilentlyContinue).Service
    }
    if (-not $serviceName) { return $null }

    return ([string]$serviceName).Trim().TrimEnd([char]'.')
}

function Get-DriverTypeFromAdapterClassPath {
    param(
        [string]$AdapterPath,
        [string]$AdapterName
    )

    $serviceName = Get-ServiceNameFromAdapterClassPath -AdapterPath $AdapterPath
    if (-not $serviceName) { return $null }

    $resolved = Resolve-DriverImagePath -ServiceName $serviceName
    if ($resolved -and (Test-Path -LiteralPath $resolved)) {
        try {
            $bytes = [IO.File]::ReadAllBytes($resolved)
            $imports = @(Get-PeImportNames -Bytes $bytes)
            if ($imports -contains 'netadaptercx.sys') { return 'NetAdapterCx' }
            if ($imports -contains 'ndis.sys') { return 'NDIS' }

            $ascii = [Text.Encoding]::ASCII.GetString($bytes)
            if ($ascii -match '(?i)netadaptercx(?:\.sys)?') { return 'NetAdapterCx' }
            if ($ascii -match '(?i)ndis\.sys') { return 'NDIS' }

            $unicode = [Text.Encoding]::Unicode.GetString($bytes)
            if ($unicode -match '(?i)netadaptercx(?:\.sys)?') { return 'NetAdapterCx' }
            if ($unicode -match '(?i)ndis\.sys') { return 'NDIS' }
        } catch { }
    }

    $classProperties = Get-ItemProperty $AdapterPath -ErrorAction SilentlyContinue
    $infPath = $null
    if ($classProperties -and ($classProperties.PSObject.Properties.Name -contains 'InfPath')) {
        $infPath = [string]$classProperties.InfPath
    }
    if ($infPath) {
        $infFile = Join-Path "$env:SystemRoot\INF" $infPath
        if (Test-Path -LiteralPath $infFile) {
            try {
                $infText = Get-Content -LiteralPath $infFile -Raw -ErrorAction Stop
                if ($infText -match '(?i)netadaptercx(?:\.sys)?') { return 'NetAdapterCx' }
            } catch { }
        }
    }

    if ($AdapterName) {
        $idleRestriction = Get-NetAdapterAdvancedProperty -Name $AdapterName -AllProperties -ErrorAction SilentlyContinue |
            Where-Object { $_.RegistryKeyword -eq '*IdleRestriction' } |
            Select-Object -First 1
        if ($idleRestriction) { return 'NetAdapterCx' }
    }

    if ($resolved -and (Test-Path -LiteralPath $resolved)) { return 'NDIS' }
    return $null
}

function Get-DriverType {
    param(
        [string]$PnpDeviceId,
        [string]$AdapterName
    )

    if (-not $PnpDeviceId) { return $null }

    $driver = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Enum\$PnpDeviceId" -Name 'Driver' -ErrorAction SilentlyContinue).Driver
    if (-not $driver) { return $null }

    return Get-DriverTypeFromAdapterClassPath -AdapterPath "HKLM:\SYSTEM\CurrentControlSet\Control\Class\$driver" -AdapterName $AdapterName
}

function Get-PrimaryPhysicalAdapter {
    $physicalAdapters = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue)
    if ($physicalAdapters.Count -eq 0) {
        $physicalAdapters = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.HardwareInterface })
    }
    if ($physicalAdapters.Count -eq 0) { return $null }

    $adapterByIndex = @{}
    foreach ($adapter in $physicalAdapters) { $adapterByIndex[[int]$adapter.ifIndex] = $adapter }

    $candidates = @()
    foreach ($prefix in '0.0.0.0/0', '::/0') {
        foreach ($route in @(Get-NetRoute -DestinationPrefix $prefix -ErrorAction SilentlyContinue)) {
            $index = [int]$route.ifIndex
            if (-not $adapterByIndex.ContainsKey($index)) { continue }

            $interfaceMetric = 0
            $ipInterface = Get-NetIPInterface -InterfaceIndex $index -AddressFamily $route.AddressFamily -ErrorAction SilentlyContinue |
                Sort-Object InterfaceMetric |
                Select-Object -First 1
            if ($ipInterface) { $interfaceMetric = [int]$ipInterface.InterfaceMetric }

            $candidates += [pscustomobject]@{
                Adapter         = $adapterByIndex[$index]
                Prefix          = $prefix
                RouteMetric     = [int]$route.RouteMetric
                InterfaceMetric = $interfaceMetric
                TotalMetric     = [int]$route.RouteMetric + $interfaceMetric
            }
        }
    }

    if ($candidates.Count -gt 0) {
        $selected = $candidates |
            Sort-Object @{ Expression = { if ($_.Adapter.Status -eq 'Up') { 0 } else { 1 } } }, @{ Expression = { $_.TotalMetric } }, @{ Expression = { $_.RouteMetric } }, @{ Expression = { $_.Adapter.ifIndex } } |
            Select-Object -First 1

        return [pscustomobject]@{
            Adapter         = $selected.Adapter
            Source          = 'DefaultRoute'
            Prefix          = $selected.Prefix
            RouteMetric     = $selected.RouteMetric
            InterfaceMetric = $selected.InterfaceMetric
            TotalMetric     = $selected.TotalMetric
        }
    }

    $selectedAdapter = $physicalAdapters |
        Sort-Object @{ Expression = { if ($_.Status -eq 'Up') { 0 } else { 1 } } }, @{ Expression = { $_.ifIndex } } |
        Select-Object -First 1

    if (-not $selectedAdapter) { return $null }

    return [pscustomobject]@{
        Adapter         = $selectedAdapter
        Source          = 'PhysicalFallback'
        Prefix          = $null
        RouteMetric     = $null
        InterfaceMetric = $null
        TotalMetric     = $null
    }
}

function Get-PrimaryDriverType {
    $selection = Get-PrimaryPhysicalAdapter
    if ($selection) {
        $adapter = $selection.Adapter
        $cimAdapter = Get-CimInstance -Namespace 'root\cimv2' -ClassName 'Win32_NetworkAdapter' -Filter "InterfaceIndex=$($adapter.ifIndex)" -ErrorAction SilentlyContinue |
            Select-Object -First 1
        $pnpDeviceId = if ($cimAdapter) { [string]$cimAdapter.PNPDeviceID } else { $null }
        $primaryType = Get-DriverType -PnpDeviceId $pnpDeviceId -AdapterName $adapter.Name
        if ($primaryType) {
            if ($selection.Source -eq 'DefaultRoute') {
                Log "Primary adapter: $($adapter.Name) Source=$($selection.Source) Prefix=$($selection.Prefix) RouteMetric=$($selection.RouteMetric) InterfaceMetric=$($selection.InterfaceMetric) TotalMetric=$($selection.TotalMetric) -> $primaryType"
            } else {
                Log "Primary adapter: $($adapter.Name) Source=$($selection.Source) -> $primaryType"
            }
            return $primaryType
        }

        Log "WARNING: Driver type was not resolved for selected adapter '$($adapter.Name)'; scanning remaining physical adapters"
    } else {
        Log 'WARNING: No physical adapter could be selected from default routes'
    }

    $physicalAdapters = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue |
        Sort-Object @{ Expression = { if ($_.Status -eq 'Up') { 0 } else { 1 } } }, @{ Expression = { $_.ifIndex } })

    foreach ($adapter in $physicalAdapters) {
        $cimAdapter = Get-CimInstance -Namespace 'root\cimv2' -ClassName 'Win32_NetworkAdapter' -Filter "InterfaceIndex=$($adapter.ifIndex)" -ErrorAction SilentlyContinue |
            Select-Object -First 1
        $pnpDeviceId = if ($cimAdapter) { [string]$cimAdapter.PNPDeviceID } else { $null }
        $type = Get-DriverType -PnpDeviceId $pnpDeviceId -AdapterName $adapter.Name
        if ($type) {
            Log "  Fallback adapter: $($adapter.Name) -> $type"
            return $type
        }
    }

    return $null
}

Log 'Starting MMCSS NIC detection'

$primaryType = Get-PrimaryDriverType

if (-not $primaryType) {
    Log 'ERROR: Could not determine driver type - MMCSS config skipped'
    exit 1
}

if ($primaryType -eq 'NetAdapterCx') {
    Log 'NetAdapterCx detected - disabling MMCSS'
    Set-Reg $MMCSS 'Start' DWord 4
    Set-Reg $MP 'SystemResponsiveness' DWord 100
} else {
    Log 'NDIS detected - applying custom MMCSS profile'
    Set-Reg $MMCSS 'Start' DWord 2
    Set-Reg $MP 'SystemResponsiveness' DWord 10
    Set-Reg $MP 'NoLazyMode' DWord 0
    Set-Reg $MP 'NetworkThrottlingIndex' DWord 10
    Set-Reg $MP 'LazyModeTimeout' DWord 0xFFFFFFFF
    Set-Reg $MP 'SchedulerPeriod' DWord 1000000
    Set-Reg $MP 'IdleDetectionCycles' DWord 1
    Set-Reg $MP 'SchedulerTimerResolution' DWord 10000

    foreach ($task in 'Audio', 'Pro Audio', 'Playback') {
        Set-Reg "$MP\Tasks\$task" 'Priority' DWord 1
        Set-Reg "$MP\Tasks\$task" 'Scheduling Category' String 'Medium'
        Set-Reg "$MP\Tasks\$task" 'Priority When Yielded' DWord 16
    }
}

Log 'Done'
