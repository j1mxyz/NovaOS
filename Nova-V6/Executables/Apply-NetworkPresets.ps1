param(
    [string]$PathsFile,
    [switch]$SkipNicRestart,
    [switch]$DisablePnpRetry
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'SilentlyContinue'

$NicClassKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}'

$LogDir  = 'C:\NovaOS\Logs'
$LogFile = "$LogDir\Apply-NetworkPresets.log"
if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }

function Log($msg) {
    Add-Content -Path $LogFile -Value "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $msg"
}

$Script:FailureCount = 0

$Script:AdvancedPropertyCache = @{}
$Script:ExpectedNicSettings  = @{}

$identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Apply-NetworkPresets must be run from an elevated PowerShell session.'
}

Log "Starting Apply-NetworkPresets. OS=$([Environment]::OSVersion.Version) PowerShell=$($PSVersionTable.PSVersion)"

function Log-Error($context, $err) {
    $Script:FailureCount++
    $detail = if ($null -ne $err) { $err.Exception.Message } else { 'Unknown error' }
    Add-Content -Path $LogFile -Value "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [ERROR] $context :: $detail"
}

function Invoke-Logged {
    param(
        [string]$Description,
        [scriptblock]$Action
    )
    $Script:LastInvokeSucceeded = $true
    try {
        & $Action
    } catch {
        Log-Error $Description $_
        $Script:LastInvokeSucceeded = $false
    }
}

function Invoke-NetshCommand {
    param([string]$Command)

    cmd.exe /c "$Command >nul 2>&1"
    $exitCode = $LASTEXITCODE

    if ($exitCode -ne 0) {
        Log-Error "netsh command failed with exit code $exitCode`: $Command" $null
    } else {
        Log "  $Command"
    }
}

function Set-Reg {
    param(
        [string]$Path,
        [string]$Name,
        $Value,
        [string]$Type = 'String'
    )
    try {
        if (-not (Test-Path $Path)) { New-Item -Path $Path -Force -ErrorAction Stop | Out-Null }

        $effectiveType = $Type
        try {
            $key = Get-Item -LiteralPath $Path -ErrorAction Stop
            if ($null -ne $key.GetValue($Name, $null)) {
                $existingKind = $key.GetValueKind($Name)
                $effectiveType = switch ($existingKind) {
                    ([Microsoft.Win32.RegistryValueKind]::DWord)        { 'DWord' }
                    ([Microsoft.Win32.RegistryValueKind]::QWord)        { 'QWord' }
                    ([Microsoft.Win32.RegistryValueKind]::MultiString)  { 'MultiString' }
                    ([Microsoft.Win32.RegistryValueKind]::ExpandString) { 'ExpandString' }
                    default                                             { 'String' }
                }
            }
        } catch { }

        Set-ItemProperty -Path $Path -Name $Name -Value $Value -Type $effectiveType -Force -ErrorAction Stop
    } catch {
        Log-Error "Set-Reg failed: Path='$Path' Name='$Name' Value='$Value' Type='$Type'" $_
    }
}

function Remove-Reg {
    param(
        [string]$Path,
        [string]$Name
    )
    try {
        if (-not (Test-Path $Path)) { return }

        $existing = Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue
        $propertyExists = ($null -ne $existing) -and ($existing.PSObject.Properties.Name -contains $Name)
        if (-not $propertyExists) {
            return
        }

        Remove-ItemProperty -Path $Path -Name $Name -ErrorAction Stop
    } catch {
        Log-Error "Remove-Reg failed: Path='$Path' Name='$Name'" $_
    }
}

function Get-AdvancedPropertyByKeyword {
    param(
        [string]$AdapterName,
        [string]$Keyword
    )

    if (-not $AdapterName) { return $null }

    if (-not $Script:AdvancedPropertyCache.ContainsKey($AdapterName)) {
        $Script:AdvancedPropertyCache[$AdapterName] = @(
            Get-NetAdapterAdvancedProperty -Name $AdapterName -AllProperties -ErrorAction SilentlyContinue
        )
    }

    return $Script:AdvancedPropertyCache[$AdapterName] |
        Where-Object { $_.RegistryKeyword -eq $Keyword } |
        Select-Object -First 1
}

function Resolve-AdvancedRegistryValue {
    param(
        $Property,
        [string]$Keyword,
        $RequestedValue
    )

    $requested = "$RequestedValue"
    $validRegistry = @($Property.ValidRegistryValues | ForEach-Object { "$_" })
    if ($validRegistry.Count -eq 0 -or $validRegistry -contains $requested) {
        return $requested
    }

    $displayPattern = $null
    if ($Keyword -eq '*JumboPacket' -and $requested -eq '1514') {
        $displayPattern = '1514|Disabled'
    } elseif ($Keyword -eq 'FecMode' -and $requested -eq '3') {
        $displayPattern = 'No\s*FEC|Disabled'
    }

    $validDisplay = @($Property.ValidDisplayValues | ForEach-Object { "$_" })
    if ($displayPattern -and $validDisplay.Count -eq $validRegistry.Count) {
        for ($i = 0; $i -lt $validDisplay.Count; $i++) {
            if ($validDisplay[$i] -match $displayPattern) {
                Log "  Value map: $Keyword requested='$requested' -> registry='$($validRegistry[$i])' display='$($validDisplay[$i])'"
                return $validRegistry[$i]
            }
        }
    }

    Log "WARNING: Unsupported value for '$Keyword' on '$($Property.Name)': requested='$requested'; valid=[$($validRegistry -join ', ')]"
    return $null
}

function Register-ExpectedNicSetting {
    param(
        [string]$Path,
        [string]$AdapterName,
        [string]$Keyword,
        [string]$Action,
        $Value,
        [string]$Type,
        [bool]$UseAdvancedApi
    )

    if (-not $Script:ExpectedNicSettings.ContainsKey($Path)) {
        $Script:ExpectedNicSettings[$Path] = @()
    }

    $Script:ExpectedNicSettings[$Path] += [pscustomobject]@{
        AdapterName    = $AdapterName
        Keyword        = $Keyword
        Action         = $Action
        Value          = $Value
        Type           = $Type
        UseAdvancedApi = $UseAdvancedApi
    }
}

function Apply-NicSetting {
    param(
        [string]$Path,
        [hashtable]$Setting,
        [string]$Vendor,
        [string]$AdapterName
    )
    if ($Setting.Vendor -ne 'All' -and $Setting.Vendor -ne $Vendor) { return }

    $keyword = [string]$Setting.Keyword
    $type = if ($Setting.ContainsKey('Type')) { [string]$Setting.Type } else { 'String' }
    $advancedProperty = Get-AdvancedPropertyByKeyword -AdapterName $AdapterName -Keyword $keyword

    switch ($Setting.Action) {
        'Set' {
            if ($null -eq $Setting.Value) { return }

            if ($advancedProperty) {
                $resolvedValue = Resolve-AdvancedRegistryValue -Property $advancedProperty -Keyword $keyword -RequestedValue $Setting.Value
                if ($null -eq $resolvedValue) { return }

                try {
                    Set-NetAdapterAdvancedProperty -InputObject $advancedProperty `
                        -RegistryValue $resolvedValue -NoRestart -ErrorAction Stop
                    Log "  AdvancedProperty set: Adapter='$AdapterName' Keyword='$keyword' Value='$resolvedValue'"
                    Register-ExpectedNicSetting -Path $Path -AdapterName $AdapterName -Keyword $keyword `
                        -Action Set -Value $resolvedValue -Type String -UseAdvancedApi $true
                    return
                } catch {
                    Log-Error "Set-NetAdapterAdvancedProperty failed: Adapter='$AdapterName' Keyword='$keyword' Value='$resolvedValue'; falling back to registry" $_
                }
            }

            if ($type -eq 'DWord') {
                Set-Reg $Path $keyword $Setting.Value -Type DWord
            } else {
                Set-Reg $Path $keyword $Setting.Value
            }
            Register-ExpectedNicSetting -Path $Path -AdapterName $AdapterName -Keyword $keyword `
                -Action Set -Value $Setting.Value -Type $type -UseAdvancedApi $false
        }
        'Remove' {
            Remove-Reg $Path $keyword
            Register-ExpectedNicSetting -Path $Path -AdapterName $AdapterName -Keyword $keyword `
                -Action Remove -Value $null -Type $type -UseAdvancedApi $false
        }
    }
}

function Test-ExpectedNicSetting {
    param(
        [string]$Path,
        $Expected
    )

    try {
        $key = Get-Item -LiteralPath $Path -ErrorAction Stop
        $current = $key.GetValue($Expected.Keyword, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)

        if ($Expected.Action -eq 'Remove') {
            return ($null -eq $current)
        }

        if ($null -eq $current) { return $false }
        return ("$current" -eq "$($Expected.Value)")
    } catch {
        return $false
    }
}

function Reapply-ExpectedNicSetting {
    param(
        [string]$Path,
        $Expected
    )

    if ($Expected.Action -eq 'Remove') {
        Remove-Reg $Path $Expected.Keyword
        return
    }

    if ($Expected.UseAdvancedApi -and $Expected.AdapterName) {
        try {
            $property = Get-AdvancedPropertyByKeyword -AdapterName $Expected.AdapterName -Keyword $Expected.Keyword
            if (-not $property) { throw "Advanced property '$($Expected.Keyword)' is no longer exposed by '$($Expected.AdapterName)'." }
            Set-NetAdapterAdvancedProperty -InputObject $property `
                -RegistryValue "$($Expected.Value)" -NoRestart -ErrorAction Stop
            return
        } catch {
            Log-Error "Retry Set-NetAdapterAdvancedProperty failed: Adapter='$($Expected.AdapterName)' Keyword='$($Expected.Keyword)'" $_
        }
    }

    Set-Reg $Path $Expected.Keyword $Expected.Value -Type $Expected.Type
}

function Get-PnpDeviceIdFromAdapterPath {
    param([string]$AdapterPath)

    $props = Get-ItemProperty $AdapterPath -ErrorAction SilentlyContinue
    if (-not $props -or -not $props.NetCfgInstanceId) { return $null }

    $adapter = Get-NetAdapter -ErrorAction SilentlyContinue |
        Where-Object { "$($_.InterfaceGuid)" -eq "$($props.NetCfgInstanceId)" } |
        Select-Object -First 1
    if (-not $adapter) { return $null }

    return (Get-CimInstance -Namespace 'root\cimv2' -ClassName 'Win32_NetworkAdapter' `
        -Filter "InterfaceIndex=$($adapter.ifIndex)" -ErrorAction SilentlyContinue).PNPDeviceID
}

function Invoke-PnpRestartForAdapterPath {
    param([string]$AdapterPath)

    if ([Environment]::OSVersion.Version.Build -lt 19041) { return $false }
    $pnpId = Get-PnpDeviceIdFromAdapterPath -AdapterPath $AdapterPath
    if (-not $pnpId) { return $false }

    Log "  PnP restart: $pnpId"
    $output = & "$env:SystemRoot\System32\pnputil.exe" /restart-device "$pnpId" 2>&1
    if ($LASTEXITCODE -ne 0) {
        Log-Error "pnputil /restart-device failed with exit code $LASTEXITCODE for '$pnpId'. Output: $($output -join ' ')" $null
        return $false
    }
    return $true
}

function Verify-And-RepairNicSettings {
    foreach ($path in $Script:ExpectedNicSettings.Keys) {
        if (-not (Test-Path $path)) { continue }

        $expectedItems = @($Script:ExpectedNicSettings[$path])
        $mismatches = @($expectedItems | Where-Object { -not (Test-ExpectedNicSetting -Path $path -Expected $_) })
        if ($mismatches.Count -eq 0) {
            Log "  Verify_Status=SUCCESS Path='$path' Settings=$($expectedItems.Count)"
            continue
        }

        Log "WARNING: Verify found $($mismatches.Count) mismatch(es) at '$path'; retrying."
        foreach ($item in $mismatches) {
            Log "  Retry Keyword='$($item.Keyword)' Expected='$($item.Value)' Action='$($item.Action)'"
            Reapply-ExpectedNicSetting -Path $path -Expected $item
        }

        $name = ($expectedItems | Where-Object { $_.AdapterName } | Select-Object -First 1).AdapterName
        if ($name) {
            Invoke-Logged "Restart-NetAdapter '$name' after verification mismatch" {
                Restart-NetAdapter -Name $name -Confirm:$false -ErrorAction Stop
            }
            Start-Sleep -Seconds 3
        }

        $remaining = @($expectedItems | Where-Object { -not (Test-ExpectedNicSetting -Path $path -Expected $_) })
        if ($remaining.Count -gt 0 -and -not $DisablePnpRetry) {
            $props = Get-ItemProperty $path -ErrorAction SilentlyContinue
            if ((Get-AdapterVendor $props) -eq 'Intel') {
                if (Invoke-PnpRestartForAdapterPath -AdapterPath $path) {
                    Start-Sleep -Seconds 4
                }
            }
        }

        $remaining = @($expectedItems | Where-Object { -not (Test-ExpectedNicSetting -Path $path -Expected $_) })
        if ($remaining.Count -eq 0) {
            Log "  Verify_Status=SUCCESS_AFTER_RETRY Path='$path'"
        } else {
            foreach ($item in $remaining) {
                Log-Error "NIC setting did not persist: Path='$path' Keyword='$($item.Keyword)' Expected='$($item.Value)'" $null
            }
        }
    }
}

function Get-AdapterVendor {
    param($Props)

    $matchingId = "$($Props.MatchingDeviceId)"
    if ($matchingId -match 'VEN_8086') { return 'Intel' }
    if ($matchingId -match 'VEN_10EC') { return 'Realtek' }
    if ($matchingId -match 'VEN_15B3') { return 'Mellanox' }
    if ($matchingId -match 'VEN_11AB') { return 'Marvell' }

    $label = "$($Props.ProviderName) $($Props.DriverDesc)"
    if ($label -match 'Intel')   { return 'Intel' }
    if ($label -match 'Realtek') { return 'Realtek' }
    if ($label -match 'Mellanox') { return 'Mellanox' }
    if ($label -match 'Marvell') { return 'Marvell' }
    return 'Unknown'
}

function Get-PhysicalAdapterClassSuffixes {

    $physicalPnpIds = New-Object 'System.Collections.Generic.HashSet[string]'

    try {
        $msft = @(Get-CimInstance -Namespace 'root\StandardCimv2' -ClassName 'MSFT_NetAdapter' -Filter 'Virtual=False' -ErrorAction Stop)
        foreach ($a in $msft) {
            if ($a.PNPDeviceID) { [void]$physicalPnpIds.Add($a.PNPDeviceID) }
        }
    } catch { }

    try {
        $win32 = @(Get-CimInstance -Namespace 'root\cimv2' -ClassName 'Win32_NetworkAdapter' -Filter 'PhysicalAdapter=True' -ErrorAction Stop)
        foreach ($a in $win32) {
            if ($a.PNPDeviceID) { [void]$physicalPnpIds.Add($a.PNPDeviceID) }
        }
    } catch { }

    try {
        $gna = @(Get-NetAdapter -Physical -ErrorAction Stop)
        foreach ($a in $gna) {
            $pnp = (Get-CimInstance -Namespace 'root\cimv2' -ClassName 'Win32_NetworkAdapter' -ErrorAction SilentlyContinue |
                Where-Object { $_.InterfaceIndex -eq $a.ifIndex }).PNPDeviceID
            if ($pnp) { [void]$physicalPnpIds.Add($pnp) }
        }
    } catch { }

    $suffixes = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($pnpId in $physicalPnpIds) {
        try {
            $driver = (Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Enum\$pnpId" -Name 'Driver' -ErrorAction Stop).Driver
            if ($driver) {
                $suffix = ($driver -split '\\')[-1]
                [void]$suffixes.Add($suffix)
            }
        } catch { }
    }

    return $suffixes
}

function Get-NicAdapterKeys {

    $physicalSuffixes = Get-PhysicalAdapterClassSuffixes

    $candidates = @(Get-ChildItem $NicClassKey -ErrorAction SilentlyContinue |
        Where-Object {
            if ($_.PSChildName -notmatch '^\d{4}$') { return $false }
            $p = $_.PSPath
            $props = Get-ItemProperty $p -ErrorAction SilentlyContinue
            if (-not $props) { return $false }
            return (
                [bool]$props.DriverDesc -or
                [bool]$props.NetCfgInstanceId -or
                ($props.PSObject.Properties.Name -contains '*SpeedDuplex')
            )
        })

    Log "  Adapter discovery: $($candidates.Count) class-key candidate(s), $($physicalSuffixes.Count) CIM-physical suffix(es)"

    if ($physicalSuffixes.Count -eq 0) {
        return $candidates
    }

    $result = @($candidates | Where-Object {
        $p = $_.PSPath
        if ($physicalSuffixes.Contains($_.PSChildName)) { return $true }

        $matchingId = (Get-ItemProperty $p -Name 'MatchingDeviceId' -ErrorAction SilentlyContinue).MatchingDeviceId
        if ($matchingId -match 'VEN_[0-9A-Fa-f]{4}') { return $true }

        return $false
    })

    if ($result.Count -lt $candidates.Count) {
        Log "  Adapter discovery: excluded $($candidates.Count - $result.Count) candidate(s) with no CIM match and no hardware VEN_ id (likely virtual)"
    }

    return $result
}

function Resolve-NetAdapterName {
    param([string]$AdapterPath)
    $props = Get-ItemProperty $AdapterPath -ErrorAction SilentlyContinue
    if (-not $props) { return $null }

    $adapters = @(Get-NetAdapter -ErrorAction SilentlyContinue)
    if ($props.NetCfgInstanceId) {
        $match = $adapters | Where-Object { $_.InterfaceGuid -eq $props.NetCfgInstanceId } | Select-Object -First 1
        if ($match) { return $match.Name }
    }

    $match = $adapters | Where-Object { $_.InterfaceDescription -eq $props.DriverDesc } | Select-Object -First 1
    if ($match) { return $match.Name }

    return $null
}

function Test-IsWirelessAdapterPath {
    param([string]$AdapterPath)

    $props = Get-ItemProperty $AdapterPath -ErrorAction SilentlyContinue
    if (-not $props) { return $false }

    if ("$($props.'*IfType')" -eq '71' -or "$($props.'*PhysicalMediaType')" -eq '9') {
        return $true
    }

    $name = Resolve-NetAdapterName $AdapterPath
    if ($name) {
        $adapter = Get-NetAdapter -Name $name -IncludeHidden -ErrorAction SilentlyContinue
        if ($adapter -and "$($adapter.PhysicalMediaType) $($adapter.NdisPhysicalMedium)" -match '802\.11|Wireless') {
            return $true
        }
    }

    $description = "$($props.DriverDesc) $($props.ComponentId) $($props.ProviderName)"
    return ($description -match '802\.11|Wi-?Fi|Wireless|WLAN')
}

function Get-DriverType {
    param([string]$PnpDeviceId)
    $driver = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Enum\$PnpDeviceId" `
        -Name 'Driver' -ErrorAction SilentlyContinue).Driver
    if (-not $driver) { return $null }

    $svcName = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Class\$driver\Ndi" `
        -Name 'Service' -ErrorAction SilentlyContinue).Service
    if (-not $svcName) { return $null }
    $svcName = $svcName.TrimEnd('.')

    $imgPath = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\$svcName" `
        -Name 'ImagePath' -ErrorAction SilentlyContinue).ImagePath
    if (-not $imgPath) { return $null }

    $resolved = $imgPath `
        -replace '^\\SystemRoot', $env:SystemRoot `
        -replace '^%SystemRoot%', $env:SystemRoot `
        -replace '^\\\?\?\\',    '' `
        -replace '^System32\\',  "$env:SystemRoot\System32\"

    if (-not (Test-Path $resolved)) { return $null }

    try {
        $bytes = [IO.File]::ReadAllBytes($resolved)
        $text  = [Text.Encoding]::ASCII.GetString($bytes)
        if ($text -match 'NetAdapter') { return 'NetAdapterCx' }
        elseif ($text -match 'NDIS\.SYS') { return 'NDIS' }
        else { return 'Unknown' }
    } catch { return $null }
}

function Get-PrimaryDriverType {
    $primaryType = $null

    $defaultRoute = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Sort-Object RouteMetric | Select-Object -First 1

    if ($defaultRoute) {
        $iface = Get-NetAdapter -InterfaceIndex $defaultRoute.ifIndex -ErrorAction SilentlyContinue
        if ($iface) {
            $pnp = (Get-CimInstance Win32_NetworkAdapter |
                Where-Object { $_.InterfaceIndex -eq $iface.ifIndex }).PNPDeviceID
            if ($pnp) {
                $primaryType = Get-DriverType $pnp
                if ($primaryType) {
                    Log "Primary adapter: $($iface.Name) -> $primaryType"
                }
            }
        }
    }

    if (-not $primaryType) {
        Log 'Default route lookup failed, scanning all adapters for driver type'
        Get-CimInstance Win32_NetworkAdapter | Where-Object { $_.PNPDeviceID } | ForEach-Object {
            $type = Get-DriverType $_.PNPDeviceID
            if ($type -and $type -ne 'Unknown') {
                Log "  $($_.Name) -> $type"
                if (-not $primaryType) { $primaryType = $type }
            }
        }
    }

    return $primaryType
}

function Get-AdapterDriverTypeFromPath {
    param([string]$AdapterPath)

    $svcName = (Get-ItemProperty (Join-Path $AdapterPath 'Ndi') `
        -Name 'Service' -ErrorAction SilentlyContinue).Service
    if (-not $svcName) { return $null }
    $svcName = $svcName.TrimEnd('.')

    $imgPath = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\$svcName" `
        -Name 'ImagePath' -ErrorAction SilentlyContinue).ImagePath
    if (-not $imgPath) { return $null }

    $resolved = $imgPath `
        -replace '^\\SystemRoot', $env:SystemRoot `
        -replace '^%SystemRoot%', $env:SystemRoot `
        -replace '^\\\?\?\\',    '' `
        -replace '^System32\\',  "$env:SystemRoot\System32\"

    if (-not (Test-Path $resolved)) { return $null }

    try {
        $bytes = [IO.File]::ReadAllBytes($resolved)
        $text  = [Text.Encoding]::ASCII.GetString($bytes)
        if ($text -match 'NetAdapter') { return 'NetAdapterCx' }
        elseif ($text -match 'NDIS\.SYS') { return 'NDIS' }
        else { return 'Unknown' }
    } catch { return $null }
}

function Restart-PhysicalNetAdapters {
    param([string[]]$AdapterPaths)

    $adapterNames = @(
        if ($AdapterPaths) {
            $AdapterPaths |
                ForEach-Object { Resolve-NetAdapterName $_ } |
                Where-Object { $_ } |
                Select-Object -Unique
        } else {
            Get-NetAdapter -Physical -ErrorAction SilentlyContinue | ForEach-Object { $_.Name }
        }
    )

    $adapterNames | ForEach-Object {
        $name = $_
        $disableOk = $true
        $enableOk  = $true

        Invoke-Logged "Disable-NetAdapter '$name'" {
            Disable-NetAdapter -Name $name -Confirm:$false -ErrorAction Stop
        }
        $disableOk = $Script:LastInvokeSucceeded

        Start-Sleep -Seconds 2

        Invoke-Logged "Enable-NetAdapter '$name'" {
            Enable-NetAdapter -Name $name -Confirm:$false -ErrorAction Stop
        }
        $enableOk = $Script:LastInvokeSucceeded

        if (-not $enableOk) {
            $adapter = Get-NetAdapter -Name $name -IncludeHidden -ErrorAction SilentlyContinue
            if ($adapter) {
                $pnpId = (Get-CimInstance -Namespace 'root\cimv2' -ClassName 'Win32_NetworkAdapter' `
                    -Filter "InterfaceIndex=$($adapter.ifIndex)" -ErrorAction SilentlyContinue).PNPDeviceID
                if ($pnpId) {
                    Log "  Enable fallback through PnP: $pnpId"
                    & "$env:SystemRoot\System32\pnputil.exe" /enable-device "$pnpId" 2>&1 | Out-Null
                    Enable-NetAdapter -Name $name -Confirm:$false -ErrorAction SilentlyContinue
                    $enableOk = ((Get-NetAdapter -Name $name -IncludeHidden -ErrorAction SilentlyContinue).Status -ne 'Disabled')
                }
            }
        }

        if ($disableOk -and $enableOk) {
            Log "  Restart_Status=SUCCESS Adapter='$name'"
        } else {
            Log "  Restart_Status=FAILED Adapter='$name' (see [ERROR] lines above for detail)"
        }
    }
}


$NicSettings = @(
    @{ Keyword = '*EncapsulatedPacketTaskOffloadNvgre'; Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*EncapsulatedPacketTaskOffloadVxlan'; Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*EncapsulatedPacketTaskOffload';      Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*IPChecksumOffloadIPv4';              Value = '3'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*TCPChecksumOffloadIPv4';             Value = '3'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*TCPChecksumOffloadIPv6';             Value = '3'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*UDPChecksumOffloadIPv4';             Value = '3'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*UDPChecksumOffloadIPv6';             Value = '3'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*IPsecOffloadV1IPv4';                 Value = '3'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*IPsecOffloadV2';                     Value = '3'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*IPsecOffloadV2IPv4';                 Value = '3'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*TCPConnectionOffloadIPv4';           Value = '1'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*TCPConnectionOffloadIPv6';           Value = '1'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*TCPUDPChecksumOffloadIPv4';          Value = '3'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*TCPUDPChecksumOffloadIPv6';          Value = '3'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*UsoIPv4';                            Value = '1'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*UsoIPv6';                            Value = '1'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'TeredoOffload';                       Value = '1'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*QoSOffload';                         Value = '1'; Action = 'Set'; Vendor = 'All' }

    @{ Keyword = '*LsoV1IPv4'; Value = '1'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*LsoV2IPv4'; Value = '1'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*LsoV2IPv6'; Value = '1'; Action = 'Set'; Vendor = 'All' }

    @{ Keyword = '*Rss';              Value = '1'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*NumRssQueues';     Value = '1'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*RssBaseProcNumber'; Value = '2'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*RSSProfile';       Value = '2'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'RssV2';             Value = '1'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'ValidateRssV2';     Value = '1'; Action = 'Set'; Vendor = 'All' }

    @{ Keyword = '*VMQ';         Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'VMQSupported'; Value = '0'; Action = 'Set'; Vendor = 'All' }

    @{ Keyword = '*FlowControl'; Value = '0'; Action = 'Set'; Vendor = 'Intel' }
    @{ Keyword = '*FlowControl'; Value = $null; Action = 'Remove'; Vendor = 'Realtek' }

    @{ Keyword = 'FecMode'; Value = '3'; Action = 'Set'; Vendor = 'Intel' }
    @{ Keyword = 'FecMode'; Value = $null; Action = 'Remove'; Vendor = 'Realtek' }

    @{ Keyword = '*RscIPv4';        Value = '1'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*RscIPv6';        Value = '1'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'ForceRscEnabled'; Value = '1'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*UdpRsc';         Value = '1'; Action = 'Set'; Vendor = 'All' }

    @{ Keyword = '*InterruptModeration'; Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'TxIntModeration';      Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'RxIntModeration';      Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'ITR';                  Value = '0'; Action = 'Set'; Vendor = 'Intel' }

    @{ Keyword = '*JumboPacket'; Value = '1514'; Action = 'Set'; Vendor = 'Intel' }
    @{ Keyword = '*JumboPacket'; Value = $null; Action = 'Remove'; Vendor = 'Realtek' }
    @{ Keyword = 'DisableLLDP';  Value = '1'; Action = 'Set'; Vendor = 'All' }

    @{ Keyword = '*HeaderDataSplit'; Value = '1'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'HDSplitAlways';    Value = '1'; Action = 'Set'; Vendor = 'All' }

    @{ Keyword = 'StoreBadPackets';            Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'RecvCompletionMethod';       Value = '4'; Action = 'Set'; Vendor = 'Mellanox' }
    @{ Keyword = 'DropHighlyFragmentedPacket'; Value = '1'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'SendCompletionMethod';       Value = '2'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'AsyncReceiveIndicate';       Value = '0'; Action = 'Set'; Vendor = 'Intel' }
    @{ Keyword = 'AsyncReceiveIndicate';       Value = '2'; Action = 'Set'; Vendor = 'Realtek' }


    @{ Keyword = 'EnableCoalesce';             Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*PacketCoalescing';          Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'CongestionMonitoringEnable'; Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'DMACoalescing';              Value = '0'; Action = 'Set'; Vendor = 'All' }

    @{ Keyword = '*PacketDirect';  Value = '1'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*NdisPoll';      Value = '1'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*NetworkDirect'; Value = '0'; Action = 'Set'; Vendor = 'All' }

    @{ Keyword = '*SRIOV'; Value = $null; Action = 'Remove'; Vendor = 'All' }

    @{ Keyword = '*WakeOnMagicPacket'; Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*WakeOnPattern';     Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'WakeFromS5';         Value = $null; Action = 'Remove'; Vendor = 'All' }
    @{ Keyword = 'WakeOn';             Value = $null; Action = 'Remove'; Vendor = 'All' }
    @{ Keyword = 'WakeOnLink';         Value = $null; Action = 'Remove'; Vendor = 'All' }
    @{ Keyword = 'WakeOnSlot';         Value = $null; Action = 'Remove'; Vendor = 'All' }
    @{ Keyword = 'WakeOnFastStartup';  Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'S5WakeOnLan';        Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'S0MgcPkt';           Value = '0'; Action = 'Set'; Vendor = 'Intel' }

    @{ Keyword = '*NicAutoPowerSaver';        Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'EnableModernStandby';       Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'EnablePowerManagement';     Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'EnablePME';                   Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'EnableSavePowerNow';          Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'AutoPowerSaveModeEnabled';  Value = $null; Action = 'Remove'; Vendor = 'All' }
    @{ Keyword = 'AutoDisableGigabit';          Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'ReduceSpeedOnPowerDown';      Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*EnableDynamicPowerGating'; Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'EnableD3ColdInS0';            Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'EnableDisconnectedStandby'; Value = '0'; Action = 'Set'; Vendor = 'All' }

    @{ Keyword = '*EEE';                 Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'EEELinkAdvertisement'; Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'AdvancedEEE';          Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'EEEPlus';              Value = $null; Action = 'Remove'; Vendor = 'All' }
    @{ Keyword = 'EnableGreenEthernet';  Value = '0'; Action = 'Set'; Vendor = 'All' }

    @{ Keyword = 'ASPM';            Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'CLKREQ';          Value = $null; Action = 'Remove'; Vendor = 'All' }
    @{ Keyword = 'EnableAspm';      Value = $null; Action = 'Remove'; Vendor = 'All' }
    @{ Keyword = 'DynamicLTR';      Value = $null; Action = 'Remove'; Vendor = 'All' }
    @{ Keyword = 'PowerDownPll';    Value = $null; Action = 'Remove'; Vendor = 'All' }
    @{ Keyword = 'PowerSavingMode'; Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'SipsEnabled';     Value = '0'; Action = 'Set'; Vendor = 'All' }

    @{ Keyword = '*SSIdleTimeout';          Value = '1'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*SSIdleTimeoutScreenOff'; Value = '1'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'SSIdleTimeoutMS';         Value = '1'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = '*SelectiveSuspend';       Value = '0'; Action = 'Set'; Vendor = 'All' }

    @{ Keyword = 'LatencyToleranceReporting'; Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'LTROBFF';                   Value = $null; Action = 'Remove'; Vendor = 'Intel' }
    @{ Keyword = 'ForceLtrValue';             Value = '0'; Action = 'Set'; Vendor = 'All' }

    @{ Keyword = '*PriorityVLANTag'; Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'PriorityVLANTag';  Value = '0'; Action = 'Set'; Vendor = 'Realtek' }

    @{ Keyword = 'LinkNegotiationProcess';     Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'WaitForValidPhyIDRead';      Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'WaitAutoNegComplete';        Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'SleepWhileWaiting';          Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'EnablePHYFlexibleSpeed';    Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'EnablePHYWakeUp';            Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'EnableD0PHYFlexibleSpeed';  Value = $null; Action = 'Remove'; Vendor = 'All' }
    @{ Keyword = 'EnableWakeOnManagmentOnTCO'; Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'WolShutdownLinkSpeed';       Value = '2'; Action = 'Set'; Vendor = 'All' }

    @{ Keyword = 'EnableETW';        Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'EnableTss';        Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'OBFFEnabled';      Value = '0'; Action = 'Set'; Vendor = 'All' }
    @{ Keyword = 'ULPMode';          Value = $null; Action = 'Remove'; Vendor = 'All' }
    @{ Keyword = 'ForceHostExitUlp'; Value = '1'; Action = 'Set'; Vendor = 'All' }

    @{ Keyword = 'I218DisablePLLShut';     Value = '1'; Action = 'Set'; Vendor = 'Intel' }
    @{ Keyword = 'I218DisablePLLShutGiga'; Value = '1'; Action = 'Set'; Vendor = 'Intel' }
    @{ Keyword = 'I219DisableK1Off';       Value = '1'; Action = 'Set'; Vendor = 'Intel' }
    @{ Keyword = 'DisableIntelRST';        Value = '1'; Action = 'Set'; Vendor = 'Intel' }
)

$RealtekDirectRegs = @(
    @{ Name = 'PnPCapabilities';       Value = 0x00C00000 }
    @{ Name = 'HwOptionV2';            Value = 4 }
    @{ Name = 'HwOptionV3';            Value = 0x00040000 }
    @{ Name = 'DisablePwrSavingOnRST'; Value = 1 }
    @{ Name = 'EnableExtraPowerSaving'; Value = 0 }
    @{ Name = 'EnableD3ColdInterface'; Value = 0 }
    @{ Name = 'EnableD3Cold';          Value = 0 }
)

$RealtekClkReqRegs = @(
    @{ Name = 'ASPM';              Value = 0 }
    @{ Name = 'CLKREQ';            Value = 0 }
    @{ Name = 'PcieClkReqUsePort'; Value = 0 }
    @{ Name = '*ClkReqEnable';     Value = 0 }
    @{ Name = '*ClkReqSupported';  Value = 0 }
    @{ Name = 'EnableClkReq';      Value = 0 }
    @{ Name = '*MSIXClkReq';       Value = 0 }
    @{ Name = 'EeePhyEnable';      Value = 0 }
    @{ Name = 'EnableGreenEthernet'; Value = 0 }
    @{ Name = 'GigaLite';          Value = 0 }
    @{ Name = 'PowerDownPll';      Value = 0 }
    @{ Name = 'PowerSavingMode';   Value = 0 }
)

$NdisValuesToRemove = @(
    'DpcWatchdogTimerThreshold'
    'MaxPacketsSendAtDispatch'
    'MaxPacketsSendAtPassive'
    'MaxPacketsSendCompleteAtDispatch'
    'MaxPacketsSendCompleteAtPassive'
    'MaxPacketsReceiveAtDispatch'
    'MaxPacketsReceiveAtPassive'
    'MaxPacketsReceiveCompleteAtDispatch'
    'MaxPacketsReceiveCompleteAtPassive'
    'PortAuthReceiveAuthorizationState'
    'PortAuthReceiveControlState'
    'PortAuthSendAuthorizationState'
    'PortAuthSendControlState'
    'PortAuthMultiTenant'
    'PortAuthRemediation'
    'PortAuthSysProfile'
    'ReceiveWorkerDisableAutoStart'
    'ReceiveWorkerThreadPriority'
    'DefaultLoggingLevel'
)

$TcpGlobalValuesToRemove = @(
    'TcpMaxDataRetransmissions'
    'Tcp1323Opts'
    'TcpTimedWaitDelay'
    'EnablePMTUDiscovery'
    'EnablePMTUBHDetect'
    'DisableLargeMTU'
    'EnableNonSackRttResiliency'
)

$GlobalNetworkValuesToRemove = @(
    'DisableDHCPMediaSense'
    'DisableDHCPv6Relay'
    'DisableMediaSenseEventLog'
    'DisableRscChecksum'
    'EnableNDPTethering'
    'IPAutoconfigurationEnabled'
    'DefaultUdpEncapsulationOffloadBehavior'
    'EnableLMHOSTS'
)

$AdapterPaths = @()
if ($PathsFile -and (Test-Path $PathsFile)) {
    $AdapterPaths = @(Get-Content $PathsFile |
        Where-Object { $_ -match '\{4[Dd]36[Ee]972' } |
        ForEach-Object { $_.Trim() -replace '^HKEY_LOCAL_MACHINE\\', 'HKLM:\' } |
        Select-Object -Unique)

    Log "Received $($AdapterPaths.Count) adapter path(s) from bat."
} else {
    Log 'WARNING: No PathsFile provided or file not found - falling back to NIC class discovery.'
    $AdapterPaths = @(Get-NicAdapterKeys | ForEach-Object { $_.PSPath })
    Log "Discovered $($AdapterPaths.Count) adapter path(s) via NIC class key."
}

$TunableAdapterPaths = @(
    $AdapterPaths | Where-Object {
        if (Test-IsWirelessAdapterPath $_) {
            $props = Get-ItemProperty $_ -ErrorAction SilentlyContinue
            Log "Wireless adapter excluded from Ethernet NIC presets: [$($props.DriverDesc)] -> $_"
            return $false
        }
        return $true
    }
)


Log 'Pass 1: Applying vendor-aware NIC settings...'

$visited = @{}
foreach ($ap in $TunableAdapterPaths) {
    if (-not (Test-Path $ap)) {
        Log "WARNING: Path not found, skipping: $ap"
        continue
    }

    $props  = Get-ItemProperty $ap -ErrorAction SilentlyContinue
    $vendor = Get-AdapterVendor $props
    $name   = Resolve-NetAdapterName $ap
    Log "Adapter: [$($props.DriverDesc)] vendor=$vendor name='$name' -> $ap"

    foreach ($setting in $NicSettings) {
        Apply-NicSetting -Path $ap -Setting $setting -Vendor $vendor -AdapterName $name
    }

    Apply-NicSetting -Path $ap -Vendor $vendor -AdapterName $name -Setting @{
        Keyword='*ReceiveBuffers'; Value='2048'; Action='Set'; Vendor='All'
    }
    Apply-NicSetting -Path $ap -Vendor $vendor -AdapterName $name -Setting @{
        Keyword='*TransmitBuffers'; Value='2048'; Action='Set'; Vendor='All'
    }

    $driverType = Get-AdapterDriverTypeFromPath $ap
    if ($driverType -eq 'NetAdapterCx') {
        Apply-NicSetting -Path $ap -Vendor $vendor -AdapterName $name -Setting @{
            Keyword='*IdleRestriction'; Value='1'; Action='Set'; Vendor='All'
        }
        Log "  NetAdapterCx: requested *IdleRestriction=1"
    } elseif ($driverType -eq 'NDIS') {
        Apply-NicSetting -Path $ap -Vendor $vendor -AdapterName $name -Setting @{
            Keyword='*DeviceSleepOnDisconnect'; Value='0'; Action='Set'; Vendor='All'
        }
        Apply-NicSetting -Path $ap -Vendor $vendor -AdapterName $name -Setting @{
            Keyword='*ModernStandbyWoLMagicPacket'; Value='0'; Action='Set'; Vendor='All'
        }
        Log "  NDIS: requested *DeviceSleepOnDisconnect=0, *ModernStandbyWoLMagicPacket=0"
    }

    if ($vendor -eq 'Realtek') {
        foreach ($reg in $RealtekDirectRegs) {
            Set-Reg $ap $reg.Name $reg.Value -Type DWord
        }
        foreach ($reg in $RealtekClkReqRegs) {
            Set-Reg $ap $reg.Name $reg.Value -Type DWord
        }
    }

    if ($vendor -eq 'Mellanox') {
        Log "  [Mellanox] Applying Mellanox-specific settings for $ap"
        Set-Reg $ap 'FwTracerEnabled'          '0'
        Set-Reg $ap 'VfCpuMonEnable'           '0'
        Set-Reg $ap 'VFAllowedRelaxedOrdering' '0'
        Set-Reg $ap '*QOS'                     '0'
        Set-Reg $ap 'AllowPacketDirect'        '1'
        Set-Reg $ap 'EnableGpuDirect'          '1'
        Set-Reg $ap 'EnableCmAntiSpoofing'     '0'
    }

    if ($vendor -eq 'Marvell') {
        Log "  [Marvell] Applying Marvell-specific settings for $ap"
        Set-Reg $ap 'ThermalMonitoring' '0'
        Set-Reg $ap 'WakeOnPing'        '0'
    }

    $visited[$ap] = $true
}

$commonKeys = Get-NicAdapterKeys
foreach ($key in $commonKeys) {
    if ($visited.ContainsKey($key.PSPath)) { continue }
    if (Test-IsWirelessAdapterPath $key.PSPath) {
        $props = Get-ItemProperty $key.PSPath -ErrorAction SilentlyContinue
        Log "Wireless adapter excluded from unlisted Ethernet NIC presets: [$($props.DriverDesc)] -> $($key.PSPath)"
        continue
    }
    $props  = Get-ItemProperty $key.PSPath -ErrorAction SilentlyContinue
    $vendor = Get-AdapterVendor $props
    $name   = Resolve-NetAdapterName $key.PSPath
    Log "Unlisted adapter: [$($props.DriverDesc)] vendor=$vendor name='$name' -> $($key.PSPath)"

    foreach ($setting in $NicSettings) {
        if ($setting.Vendor -eq 'All') {
            Apply-NicSetting -Path $key.PSPath -Setting $setting -Vendor $vendor -AdapterName $name
        }
    }

    $driverType = Get-AdapterDriverTypeFromPath $key.PSPath
    if ($driverType -eq 'NetAdapterCx') {
        Apply-NicSetting -Path $key.PSPath -Vendor $vendor -AdapterName $name -Setting @{
            Keyword='*IdleRestriction'; Value='1'; Action='Set'; Vendor='All'
        }
        Log "  NetAdapterCx: requested *IdleRestriction=1"
    } elseif ($driverType -eq 'NDIS') {
        Apply-NicSetting -Path $key.PSPath -Vendor $vendor -AdapterName $name -Setting @{
            Keyword='*DeviceSleepOnDisconnect'; Value='0'; Action='Set'; Vendor='All'
        }
        Apply-NicSetting -Path $key.PSPath -Vendor $vendor -AdapterName $name -Setting @{
            Keyword='*ModernStandbyWoLMagicPacket'; Value='0'; Action='Set'; Vendor='All'
        }
        Log "  NDIS: requested *DeviceSleepOnDisconnect=0, *ModernStandbyWoLMagicPacket=0"
    }
}


Log 'Pass 2: Applying adapter power management through the NetAdapter provider...'

foreach ($ap in $AdapterPaths) {
    if (-not (Test-Path $ap)) { continue }
    $name = Resolve-NetAdapterName $ap
    if (-not $name) {
        Log "  Could not resolve adapter name for power-management pass: $ap"
        continue
    }

    Invoke-Logged "Disable-NetAdapterPowerManagement '$name'" {
        Disable-NetAdapterPowerManagement -Name $name -NoRestart -ErrorAction Stop
    }
}


$primaryDriverType = Get-PrimaryDriverType

if ($primaryDriverType -eq 'NDIS') {
    Log 'Pass 3: Applying NDIS parameters...'

    $ndis = 'HKLM:\SYSTEM\CurrentControlSet\Services\NDIS\Parameters'
    Set-Reg $ndis 'ExecutionContextProfile' 'LowLatency'

    Set-Reg $ndis 'DisableNDISWatchDog'                1 -Type DWord
    Set-Reg $ndis 'DisableNaps'                         1 -Type DWord
    Set-Reg $ndis 'NoPauseOnSuspend'                    1 -Type DWord
    Set-Reg $ndis 'DebugLoggingMode'                    0 -Type DWord
    Set-Reg $ndis 'DisableWDIWatchdogForceBugcheck'     1 -Type DWord
    Set-Reg $ndis 'DisableReenumerationTimeoutBugcheck' 1 -Type DWord
    Set-Reg $ndis 'EnableNicAutoPowerSaverInSleepStudy' 0 -Type DWord

    foreach ($value in $NdisValuesToRemove) {
        Remove-Reg $ndis $value
    }
} elseif ($primaryDriverType -eq 'NetAdapterCx') {
    Log 'Pass 3: Skipping NDIS parameters - NetAdapterCx driver detected'
} else {
    Log 'Pass 3: Skipping NDIS parameters - could not determine driver type'
}


Log 'Pass 4: Applying TCP/IP, AFD, DNS, and ARP settings...'

$tcpParams  = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters'
$tcp6Params = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip6\Parameters'
$tcpIfaces  = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces'
$tcp6Ifaces = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip6\Parameters\Interfaces'
$afd        = 'HKLM:\SYSTEM\CurrentControlSet\Services\AFD\Parameters'
$dnsCache   = 'HKLM:\SYSTEM\CurrentControlSet\Services\Dnscache\Parameters'
$netbt      = 'HKLM:\SYSTEM\CurrentControlSet\Services\NetBT\Parameters'

foreach ($value in $TcpGlobalValuesToRemove) { Remove-Reg $tcpParams $value }
foreach ($value in $GlobalNetworkValuesToRemove) { Remove-Reg $tcpParams $value }
Remove-Reg $afd 'DynamicSendBufferDisable'
Remove-Reg $dnsCache 'DnsPriority'
Remove-Reg $tcp6Params 'DisabledComponents'
Set-Reg $tcpParams 'ArpCacheLife' 600 -Type DWord
Set-Reg $tcpParams 'DisableTaskOffload' 0 -Type DWord
Set-Reg $netbt 'NetbiosOptions' 2 -Type DWord

Get-NetAdapter -ErrorAction SilentlyContinue | ForEach-Object {
    $guid = $_.InterfaceGuid
    Log "  Interface: $($_.Name) $guid"

    foreach ($base in @($tcpIfaces, $tcp6Ifaces)) {
        $ifPath = "$base\$guid"
        Set-Reg $ifPath 'TcpAckFrequency' 1 -Type DWord
        Set-Reg $ifPath 'TcpDelAckTicks'  0 -Type DWord
        Set-Reg $ifPath 'TcpNoDelay'      1 -Type DWord
        Set-Reg $ifPath 'InterfaceMetric' 1 -Type DWord
    }
}


Log 'Pass 5: Applying netsh and PowerShell TCP settings...'

$netshCommands = @(
    'netsh interface tcp set global packetcoalescingfilter=disabled'
    'netsh interface tcp set global rsc=enabled'
    'netsh int tcp set global autotuninglevel=normal'
    'netsh int tcp set global ecncapability=enabled'
    'netsh int tcp set global timestamps=disabled'
    'netsh int tcp set global chimney=disabled'
    'netsh int tcp set global initialRto=1500'
    'netsh int tcp set security profiles=disabled'
    'netsh int udp set global uro=enabled'
)

foreach ($cmd in $netshCommands) {
    Invoke-NetshCommand -Command $cmd
}

$useBbr2 = [Environment]::OSVersion.Version.Build -ge 22000

if ($useBbr2) {
    Log 'Applying BBR2 congestion provider settings...'

    foreach ($cmd in @(
        'netsh int ipv4 set gl loopbacklargemtu=disabled'
        'netsh int ipv6 set gl loopbacklargemtu=disabled'
        'netsh int tcp set supplemental internet congestionprovider=bbr2'
        'netsh int tcp set supplemental internetcustom congestionprovider=bbr2'
        'netsh int tcp set supplemental datacenter congestionprovider=bbr2'
        'netsh int tcp set supplemental datacentercustom congestionprovider=bbr2'
        'netsh int tcp set supplemental compat congestionprovider=bbr2'
    )) {
        Invoke-NetshCommand -Command $cmd
    }

    Invoke-Logged 'Set-NetTCPSetting InternetCustom ScalingHeuristics' { Set-NetTCPSetting -SettingName InternetCustom -ScalingHeuristics Disabled -ErrorAction Stop }

} else {
    Log 'Applying CTCP congestion provider settings...'

    foreach ($template in @('Internet', 'Datacenter', 'Compat', 'DatacenterCustom', 'InternetCustom', 'Automatic')) {
        $cmd = "netsh int tcp set supplemental Template=$template CongestionProvider=CTCP"
        Invoke-NetshCommand -Command $cmd
    }

    Invoke-Logged 'Set-NetTCPSetting InternetCustom ScalingHeuristics' { Set-NetTCPSetting -SettingName InternetCustom -ScalingHeuristics Disabled -ErrorAction Stop }
}

Invoke-Logged 'Set-NetOffloadGlobalSetting ReceiveSegmentCoalescing' {
    Set-NetOffloadGlobalSetting -ReceiveSegmentCoalescing Enabled -ErrorAction Stop
}
Invoke-Logged 'Set-NetOffloadGlobalSetting PacketCoalescingFilter' {
    Set-NetOffloadGlobalSetting -PacketCoalescingFilter Disabled -ErrorAction Stop
}

if (-not $SkipNicRestart) {
    Log 'Restarting all physical adapters once after NIC and global offload changes...'
    Restart-PhysicalNetAdapters -AdapterPaths $TunableAdapterPaths
    Start-Sleep -Seconds 4
    Log 'Verifying adapter registry values and repairing settings that were rewritten during restart...'
    $Script:AdvancedPropertyCache = @{}
    Verify-And-RepairNicSettings
} else {
    Log 'WARNING: NIC restart and post-restart verification skipped by -SkipNicRestart.'
}


Log 'Pass 6: Disabling network bindings...'

foreach ($componentId in @('ms_lldp', 'ms_lltdio', 'vmware_bridge', 'ms_implat', 'ms_rspndr', 'ms_server', 'ms_msclient')) {
    $bindings = @(Get-NetAdapterBinding -Name '*' -ComponentID $componentId -ErrorAction SilentlyContinue)
    if ($bindings.Count -eq 0) {
        Log "  Binding not present, skipped: $componentId"
        continue
    }

    Invoke-Logged "Disable-NetAdapterBinding '$componentId'" {
        Disable-NetAdapterBinding -Name '*' -ComponentID $componentId -ErrorAction Stop
    }
    if ($Script:LastInvokeSucceeded) {
        Log "  Disabled binding: $componentId"
    }
}


Log "Apply-NetworkPresets complete. Failures logged: $Script:FailureCount"
if ($Script:FailureCount -gt 0) {
    Log "Review lines tagged [ERROR] above for exact Path/Name/Value and the underlying exception message."
}
