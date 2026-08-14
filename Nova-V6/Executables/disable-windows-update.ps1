$ErrorActionPreference = 'Continue'

$LogDir  = 'C:\NovaOS\Logs'
$LogFile = Join-Path $LogDir 'disable-windows-update.log'
$BakSuffix = '.nova.bak'
$BackupRoot = 'HKLM:\SOFTWARE\NovaOS\WuBlock'

if (-not (Test-Path $LogDir)) {
    New-Item -Path $LogDir -ItemType Directory -Force | Out-Null
}

function Write-Log {
    param([string]$Message)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    try { Add-Content -Path $LogFile -Value $line -Encoding UTF8 } catch {}
}

# --- Native helpers (registry SDDL / privileges / SCM) ---
if (-not ([System.Management.Automation.PSTypeName]'Nova.TokenPriv').Type) {
    Add-Type -Namespace Nova -Name TokenPriv -MemberDefinition @'
[DllImport("advapi32.dll", ExactSpelling=true, SetLastError=true)]
public static extern bool AdjustTokenPrivileges(IntPtr htok, bool disAll, ref TokPriv1Luid newState, int len, IntPtr prev, IntPtr relen);
[DllImport("advapi32.dll", ExactSpelling=true, SetLastError=true)]
public static extern bool OpenProcessToken(IntPtr h, int acc, ref IntPtr phtok);
[DllImport("advapi32.dll", SetLastError=true)]
public static extern bool LookupPrivilegeValue(string host, string name, ref long pluid);
[StructLayout(LayoutKind.Sequential, Pack=1)]
public struct TokPriv1Luid { public int Count; public long Luid; public int Attr; }
public const int SE_PRIVILEGE_ENABLED = 0x00000002;
public const int TOKEN_QUERY = 0x00000008;
public const int TOKEN_ADJUST_PRIVS = 0x00000020;
public static bool Enable(long processHandle, string privilege) {
    TokPriv1Luid tp; IntPtr htok = IntPtr.Zero;
    OpenProcessToken(new IntPtr(processHandle), TOKEN_ADJUST_PRIVS | TOKEN_QUERY, ref htok);
    tp.Count = 1; tp.Luid = 0; tp.Attr = SE_PRIVILEGE_ENABLED;
    LookupPrivilegeValue(null, privilege, ref tp.Luid);
    return AdjustTokenPrivileges(htok, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero);
}
'@
}

if (-not ([System.Management.Automation.PSTypeName]'Nova.Reg').Type) {
    Add-Type -Namespace Nova -Name Reg -MemberDefinition @'
[DllImport("advapi32.dll", CharSet=CharSet.Auto, SetLastError=true)]
public static extern int RegOpenKeyEx(UIntPtr hKey, string subKey, int ulOptions, int samDesired, out IntPtr phkResult);
[DllImport("advapi32.dll", SetLastError=true)]
public static extern int RegCloseKey(IntPtr hKey);
[DllImport("advapi32.dll", SetLastError=true)]
public static extern int RegSetKeySecurity(IntPtr hKey, int SecurityInformation, IntPtr pSecurityDescriptor);
[DllImport("advapi32.dll", SetLastError=true)]
public static extern int RegSetValueEx(IntPtr hKey, string lpValueName, int Reserved, int dwType, byte[] lpData, int cbData);
[DllImport("advapi32.dll", SetLastError=true)]
public static extern int RegQueryValueEx(IntPtr hKey, string lpValueName, IntPtr lpReserved, out int lpType, byte[] lpData, ref int lpcbData);
[DllImport("advapi32.dll", CharSet=CharSet.Auto, SetLastError=true)]
public static extern bool ConvertStringSecurityDescriptorToSecurityDescriptor(string sddl, uint rev, out IntPtr sd, out uint sdSize);
[DllImport("advapi32.dll", CharSet=CharSet.Auto, SetLastError=true)]
public static extern bool ConvertSecurityDescriptorToStringSecurityDescriptor(byte[] sd, uint rev, int si, out IntPtr str, out uint len);
[DllImport("kernel32.dll", SetLastError=true)]
public static extern IntPtr LocalFree(IntPtr hMem);
[DllImport("advapi32.dll", SetLastError=true, CharSet=CharSet.Auto)]
public static extern IntPtr OpenSCManager(string m, string d, uint a);
[DllImport("advapi32.dll", SetLastError=true, CharSet=CharSet.Auto)]
public static extern IntPtr OpenService(IntPtr scm, string name, uint a);
[DllImport("advapi32.dll", SetLastError=true)]
public static extern bool CloseServiceHandle(IntPtr h);
[DllImport("advapi32.dll", SetLastError=true)]
public static extern bool SetServiceObjectSecurity(IntPtr hService, int si, IntPtr sd);

public static readonly UIntPtr HKLM = new UIntPtr(0x80000002u);
public const int OWNER_SECURITY_INFORMATION = 0x1;
public const int DACL_SECURITY_INFORMATION = 0x4;
public const int REG_OPTION_BACKUP_RESTORE = 0x4;
public const int KEY_ALL_ACCESS = 0xF003F;
public const int KEY_READ = 0x20019;

public static IntPtr OpenWithBypass(string keyPath, int access) {
    IntPtr hKey;
    int ret = RegOpenKeyEx(HKLM, keyPath, REG_OPTION_BACKUP_RESTORE, access, out hKey);
    return (ret == 0) ? hKey : IntPtr.Zero;
}

public static bool SetSddl(IntPtr hKey, string sddl, int siFlags) {
    IntPtr pSd; uint sdSize;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptor(sddl, 1, out pSd, out sdSize)) return false;
    try { return RegSetKeySecurity(hKey, siFlags, pSd) == 0; }
    finally { LocalFree(pSd); }
}

public static bool ApplySddl(string keyPath, string sddl, int siFlags) {
    IntPtr hKey = OpenWithBypass(keyPath, KEY_ALL_ACCESS);
    if (hKey == IntPtr.Zero) {
        int ret = RegOpenKeyEx(HKLM, keyPath, 0, KEY_ALL_ACCESS, out hKey);
        if (ret != 0) return false;
    }
    try { return SetSddl(hKey, sddl, siFlags); }
    finally { RegCloseKey(hKey); }
}

public static bool SetRegistryDword(string keyPath, string valueName, int value) {
    IntPtr hKey = OpenWithBypass(keyPath, KEY_ALL_ACCESS);
    if (hKey == IntPtr.Zero) {
        int ret = RegOpenKeyEx(HKLM, keyPath, 0, KEY_ALL_ACCESS, out hKey);
        if (ret != 0) return false;
    }
    try {
        byte[] data = BitConverter.GetBytes(value);
        return RegSetValueEx(hKey, valueName, 0, 4, data, 4) == 0;
    } finally { RegCloseKey(hKey); }
}

public static bool SetRegistryBinary(string keyPath, string valueName, byte[] data) {
    IntPtr hKey = OpenWithBypass(keyPath, KEY_ALL_ACCESS);
    if (hKey == IntPtr.Zero) {
        int ret = RegOpenKeyEx(HKLM, keyPath, 0, KEY_ALL_ACCESS, out hKey);
        if (ret != 0) return false;
    }
    try { return RegSetValueEx(hKey, valueName, 0, 3, data, data.Length) == 0; }
    finally { RegCloseKey(hKey); }
}

public static byte[] SddlToBytes(string sddl) {
    IntPtr pSd; uint sdSize;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptor(sddl, 1, out pSd, out sdSize)) return null;
    try {
        byte[] bytes = new byte[(int)sdSize];
        System.Runtime.InteropServices.Marshal.Copy(pSd, bytes, 0, (int)sdSize);
        return bytes;
    } finally { LocalFree(pSd); }
}

public static string ReadServiceSddl(string keyPath) {
    IntPtr hKey = OpenWithBypass(keyPath, KEY_READ);
    if (hKey == IntPtr.Zero) {
        int ret = RegOpenKeyEx(HKLM, keyPath, 0, KEY_READ, out hKey);
        if (ret != 0) return "";
    }
    try {
        int cb = 0, dwType = 0;
        RegQueryValueEx(hKey, "Security", IntPtr.Zero, out dwType, null, ref cb);
        if (cb <= 0) return "";
        byte[] buf = new byte[cb];
        if (RegQueryValueEx(hKey, "Security", IntPtr.Zero, out dwType, buf, ref cb) != 0) return "";
        IntPtr pStr; uint len;
        if (!ConvertSecurityDescriptorToStringSecurityDescriptor(buf, 1, 0x4, out pStr, out len)) return "";
        try { return System.Runtime.InteropServices.Marshal.PtrToStringUni(pStr); }
        finally { LocalFree(pStr); }
    } finally { RegCloseKey(hKey); }
}

public static bool SetServiceDacl(string serviceName, string sddl) {
    IntPtr pSd; uint sdSize;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptor(sddl, 1, out pSd, out sdSize)) return false;
    try {
        uint[] mgr = { 0xF003Fu, 0x0001u };
        uint[] svc = { 0xF01FFu, 0x00040000u | 0x00020000u };
        foreach (uint ma in mgr) {
            IntPtr hScm = OpenSCManager(null, null, ma);
            if (hScm == IntPtr.Zero) continue;
            try {
                foreach (uint sa in svc) {
                    IntPtr hSvc = OpenService(hScm, serviceName, sa);
                    if (hSvc == IntPtr.Zero) continue;
                    try { if (SetServiceObjectSecurity(hSvc, 0x4, pSd)) return true; }
                    finally { CloseServiceHandle(hSvc); }
                }
            } finally { CloseServiceHandle(hScm); }
        }
        return false;
    } finally { LocalFree(pSd); }
}
'@
}

function Enable-NovaPrivilege {
    param([string]$Privilege)
    try {
        $handle = (Get-Process -Id $PID).Handle
        [Nova.TokenPriv]::Enable($handle, $Privilege) | Out-Null
    } catch {}
}

function Enable-NovaRegPrivileges {
    Enable-NovaPrivilege 'SeTakeOwnershipPrivilege'
    Enable-NovaPrivilege 'SeRestorePrivilege'
    Enable-NovaPrivilege 'SeBackupPrivilege'
}

$script:TI_SID = 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
$script:DENY_SDDL = "O:BAD:PAI(A;OICI;KA;;;BA)(D;OICI;KA;;;SY)(D;OICI;KA;;;$script:TI_SID)(D;OICI;KA;;;LS)(D;OICI;KA;;;NS)"
$script:ALLOW_SDDL = 'O:BAD:PAI(A;OICI;KA;;;BA)(A;OICI;KA;;;SY)'

function Get-NovaServiceSid {
    param([string]$ServiceName)
    $bytes = [Text.Encoding]::Unicode.GetBytes($ServiceName.ToUpper())
    $sha1  = [Security.Cryptography.SHA1]::Create()
    $hash  = $sha1.ComputeHash($bytes)
    $sha1.Dispose()
    $rids  = New-Object UInt32[] 5
    [Buffer]::BlockCopy($hash, 0, $rids, 0, 20)
    return 'S-1-5-80-{0}-{1}-{2}-{3}-{4}' -f $rids[0], $rids[1], $rids[2], $rids[3], $rids[4]
}

$script:SvcSids = @{
    wuauserv     = Get-NovaServiceSid 'wuauserv'
    BITS         = Get-NovaServiceSid 'BITS'
    WaaSMedicSvc = Get-NovaServiceSid 'WaaSMedicSvc'
    UsoSvc       = Get-NovaServiceSid 'UsoSvc'
    DoSvc        = Get-NovaServiceSid 'DoSvc'
    uhssvc       = Get-NovaServiceSid 'uhssvc'
}

function Ensure-NovaBackupKey {
    param([string]$SubKey)
    $path = Join-Path $BackupRoot $SubKey
    if (-not (Test-Path $path)) {
        try { New-Item -Path $path -Force | Out-Null } catch {}
    }
    return $path
}

function Set-RegDword {
    param([string]$Path, [string]$Name, [int]$Value)
    try {
        if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
        New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType DWord -Force | Out-Null
        Write-Log "REG OK  $Path\$Name=$Value"
    } catch {
        Write-Log "REG FAIL $Path\$Name - $($_.Exception.Message)"
    }
}

function Set-RegString {
    param([string]$Path, [string]$Name, [string]$Value)
    try {
        if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
        New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType String -Force | Out-Null
        Write-Log "REG OK  $Path\$Name=$Value"
    } catch {
        Write-Log "REG FAIL $Path\$Name - $($_.Exception.Message)"
    }
}

function Grant-NovaRegAccess {
    param([string]$KeyPath)
    Enable-NovaRegPrivileges
    $hKey = [Nova.Reg]::OpenWithBypass($KeyPath, [Nova.Reg]::KEY_ALL_ACCESS)
    if ($hKey -ne [IntPtr]::Zero) {
        $si = [Nova.Reg]::OWNER_SECURITY_INFORMATION -bor [Nova.Reg]::DACL_SECURITY_INFORMATION
        $ok = [Nova.Reg]::SetSddl($hKey, $script:ALLOW_SDDL, $si)
        [Nova.Reg]::RegCloseKey($hKey) | Out-Null
        if ($ok) { return $true }
    }
    try {
        $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey(
            $KeyPath,
            [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree,
            [System.Security.AccessControl.RegistryRights]::TakeOwnership)
        if ($key) {
            $admins = [System.Security.Principal.NTAccount]'BUILTIN\Administrators'
            $acl = $key.GetAccessControl([System.Security.AccessControl.AccessControlSections]::None)
            $acl.SetOwner($admins); $key.SetAccessControl($acl); $key.Close()
            $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey(
                $KeyPath,
                [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree,
                [System.Security.AccessControl.RegistryRights]::ChangePermissions)
            $acl2 = $key.GetAccessControl()
            $rule = New-Object System.Security.AccessControl.RegistryAccessRule(
                $admins,
                [System.Security.AccessControl.RegistryRights]::FullControl,
                ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor
                 [System.Security.AccessControl.InheritanceFlags]::ObjectInherit),
                [System.Security.AccessControl.PropagationFlags]::None,
                [System.Security.AccessControl.AccessControlType]::Allow)
            $acl2.SetAccessRule($rule); $key.SetAccessControl($acl2); $key.Close()
            return $true
        }
    } catch {}
    $si2 = [Nova.Reg]::OWNER_SECURITY_INFORMATION -bor [Nova.Reg]::DACL_SECURITY_INFORMATION
    return [Nova.Reg]::ApplySddl($KeyPath, $script:ALLOW_SDDL, $si2)
}

function Add-NovaRegDeny {
    param([string]$KeyPath, [string]$ExtraServiceSid = '')
    $denySddl = $script:DENY_SDDL
    if ($ExtraServiceSid) { $denySddl += "(D;OICI;KA;;;$ExtraServiceSid)" }
    $si = [Nova.Reg]::OWNER_SECURITY_INFORMATION -bor [Nova.Reg]::DACL_SECURITY_INFORMATION

    Enable-NovaRegPrivileges
    $hKey = [Nova.Reg]::OpenWithBypass($KeyPath, [Nova.Reg]::KEY_ALL_ACCESS)
    if ($hKey -ne [IntPtr]::Zero) {
        $ok = [Nova.Reg]::SetSddl($hKey, $denySddl, $si)
        [Nova.Reg]::RegCloseKey($hKey) | Out-Null
        if ($ok) { return $true }
    }

    if (Grant-NovaRegAccess -KeyPath $KeyPath) {
        $hKey2 = [Nova.Reg]::OpenWithBypass($KeyPath, [Nova.Reg]::KEY_ALL_ACCESS)
        if ($hKey2 -ne [IntPtr]::Zero) {
            $ok2 = [Nova.Reg]::SetSddl($hKey2, $denySddl, $si)
            [Nova.Reg]::RegCloseKey($hKey2) | Out-Null
            if ($ok2) { return $true }
        }
    }

    return [Nova.Reg]::ApplySddl($KeyPath, $denySddl, $si)
}

function Get-NovaControlSetPaths {
    param([string]$ServiceName)
    $paths = [System.Collections.Generic.List[string]]::new()
    try {
        $csNames = (Get-Item 'HKLM:\SYSTEM' -ErrorAction SilentlyContinue).GetSubKeyNames() |
            Where-Object { $_ -match '^ControlSet\d+$' }
        foreach ($cs in $csNames) {
            $p = "SYSTEM\$cs\Services\$ServiceName"
            if (Test-Path "HKLM:\$p") { [void]$paths.Add($p) }
        }
    } catch {}
    $cc = "SYSTEM\CurrentControlSet\Services\$ServiceName"
    if ((Test-Path "HKLM:\$cc") -and (-not $paths.Contains($cc))) { [void]$paths.Add($cc) }
    return $paths.ToArray() | Select-Object -Unique
}

function Get-NovaServiceSddl {
    param([string]$ServiceName)
    try {
        $output = & sc.exe sdshow $ServiceName 2>&1
        $sddlLine = ($output | Where-Object {
            $_ -and $_.Trim() -ne '' -and
            $_ -notmatch '^\[SC\]' -and
            ($_ -match 'D:\(' -or $_ -match '^D:')
        }) | Select-Object -Last 1
        if ($sddlLine) { return $sddlLine.Trim() }
    } catch {}
    return [Nova.Reg]::ReadServiceSddl("SYSTEM\CurrentControlSet\Services\$ServiceName")
}

function Lock-NovaServiceDacl {
    param([string]$ServiceName, [string]$ExtraSid = '')
    $bak = Ensure-NovaBackupKey 'ServiceSDDL'
    $already = $false
    try { $already = $null -ne (Get-ItemProperty -Path $bak -Name $ServiceName -ErrorAction Stop).$ServiceName } catch {}
    if (-not $already) {
        $existing = Get-NovaServiceSddl -ServiceName $ServiceName
        if ($existing -match 'D:') {
            try { New-ItemProperty -Path $bak -Name $ServiceName -Value $existing -PropertyType String -Force | Out-Null } catch {}
        }
    }

    $saved = ''
    try { $saved = (Get-ItemProperty -Path $bak -Name $ServiceName -ErrorAction SilentlyContinue).$ServiceName } catch {}
    if (-not $saved) { $saved = Get-NovaServiceSddl -ServiceName $ServiceName }

    $dr = 'DCRPWPWDWO'
    $denyAces = "(D;;$dr;;;SY)(D;;$dr;;;$($script:TI_SID))(D;;$dr;;;LS)(D;;$dr;;;NS)"
    if ($ExtraSid) { $denyAces += "(D;;$dr;;;$ExtraSid)" }

    $newSddl = if ($saved -match '^(O:[^D]*)(D:(?:P|AI|PAI|NO_ACCESS_CONTROL)?)\(') {
        "$($Matches[1])$($Matches[2])$denyAces" + ($saved -replace '^O:[^D]*D:(?:P|AI|PAI|NO_ACCESS_CONTROL)?', '')
    } elseif ($saved -match '^(D:(?:P|AI|PAI|NO_ACCESS_CONTROL)?)\(') {
        "$($Matches[1])$denyAces" + ($saved -replace '^D:(?:P|AI|PAI|NO_ACCESS_CONTROL)?', '')
    } elseif ($saved -and $saved -match 'D:') {
        $saved -replace '(D:(?:P|AI|PAI|NO_ACCESS_CONTROL)?)', "`$1$denyAces"
    } else {
        "D:(A;;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;BA)$denyAces"
    }

    & sc.exe sdset $ServiceName $newSddl 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) {
        $bytes = [Nova.Reg]::SddlToBytes($newSddl)
        if ($bytes) {
            [Nova.Reg]::SetRegistryBinary("SYSTEM\CurrentControlSet\Services\$ServiceName", 'Security', $bytes) | Out-Null
        }
        Write-Log "SVC DACL locked (sc): $ServiceName"
        return $true
    }

    if ([Nova.Reg]::SetServiceDacl($ServiceName, $newSddl)) {
        Write-Log "SVC DACL locked (SCM API): $ServiceName"
        return $true
    }

    $bytes2 = [Nova.Reg]::SddlToBytes($newSddl)
    if ($bytes2 -and [Nova.Reg]::SetRegistryBinary("SYSTEM\CurrentControlSet\Services\$ServiceName", 'Security', $bytes2)) {
        Write-Log "SVC DACL locked (reg Security): $ServiceName"
        return $true
    }

    Write-Log "SVC DACL WARN failed: $ServiceName"
    return $false
}

function Remove-NovaTriggers {
    param([string]$ServiceName)
    foreach ($rel in (Get-NovaControlSetPaths -ServiceName $ServiceName)) {
        $trigger = "HKLM:\$rel\TriggerInfo"
        if (-not (Test-Path $trigger)) { continue }
        try { Grant-NovaRegAccess -KeyPath "$rel\TriggerInfo" | Out-Null } catch {}
        try {
            Remove-Item -Path $trigger -Recurse -Force -ErrorAction Stop
            Write-Log "SVC TriggerInfo removed: $rel"
        } catch {
            & reg.exe delete "HKLM\$($rel -replace '\\','\')\TriggerInfo" /f 2>&1 | Out-Null
            if ($LASTEXITCODE -eq 0) { Write-Log "SVC TriggerInfo removed (reg): $rel" }
            else { Write-Log "SVC TriggerInfo WARN: $rel" }
        }
    }
    & sc.exe triggerinfo $ServiceName delete 2>&1 | Out-Null
}

function Neutralize-NovaRecovery {
    param([string]$ServiceName)
    $zeroFA = New-Object byte[] 36
    foreach ($rel in (Get-NovaControlSetPaths -ServiceName $ServiceName)) {
        $ps = "HKLM:\$rel"
        if (-not (Test-Path $ps)) { continue }
        try {
            Set-ItemProperty -Path $ps -Name 'FailureActions' -Value $zeroFA -Type Binary -Force -ErrorAction Stop
        } catch {
            [Nova.Reg]::SetRegistryBinary($rel, 'FailureActions', $zeroFA) | Out-Null
        }
        try { Remove-ItemProperty -Path $ps -Name 'FailureCommand' -Force -ErrorAction SilentlyContinue } catch {}
    }
    & sc.exe failure $ServiceName reset= 0 actions= '///' 2>&1 | Out-Null
    & sc.exe failureflag $ServiceName 0 2>&1 | Out-Null
    Write-Log "SVC recovery neutralized: $ServiceName"
}

function Set-NovaServiceDisabledEverywhere {
    param([string]$ServiceName)
    $extraSid = if ($script:SvcSids.ContainsKey($ServiceName)) { $script:SvcSids[$ServiceName] } else { '' }
    $dr = 'DCRPWPWDWO'
    $denyAces = "(D;;$dr;;;SY)(D;;$dr;;;$($script:TI_SID))(D;;$dr;;;LS)(D;;$dr;;;NS)"
    if ($extraSid) { $denyAces += "(D;;$dr;;;$extraSid)" }
    $secSddl = "D:(A;;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;BA)$denyAces"
    $secBytes = [Nova.Reg]::SddlToBytes($secSddl)

    foreach ($path in (Get-NovaControlSetPaths -ServiceName $ServiceName)) {
        $label = ($path -split '\\')[1]
        [Nova.Reg]::SetRegistryDword($path, 'Start', 4) | Out-Null
        [Nova.Reg]::SetRegistryDword($path, 'DelayedAutoStart', 0) | Out-Null
        try { Set-ItemProperty -Path "HKLM:\$path" -Name 'Start' -Value 4 -Type DWord -Force -ErrorAction SilentlyContinue } catch {}
        if ($secBytes) {
            try { Set-ItemProperty -Path "HKLM:\$path" -Name 'Security' -Value $secBytes -Type Binary -Force -ErrorAction SilentlyContinue } catch {}
            [Nova.Reg]::SetRegistryBinary($path, 'Security', $secBytes) | Out-Null
        }

        $trig = "HKLM:\$path\TriggerInfo"
        if (Test-Path $trig) {
            try { Grant-NovaRegAccess -KeyPath "$path\TriggerInfo" | Out-Null } catch {}
            try { Remove-Item -Path $trig -Recurse -Force -ErrorAction SilentlyContinue } catch {}
            & reg.exe delete "HKLM\$path\TriggerInfo" /f 2>&1 | Out-Null
        }

        if (Add-NovaRegDeny -KeyPath $path -ExtraServiceSid $extraSid) {
            Write-Log "SVC hardened [$label]: $ServiceName"
        } else {
            Write-Log "SVC DENY WARN [$label]: $ServiceName"
        }
    }
}

function Disable-NovaWuService {
    param([string]$Name)
    $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if (-not $svc) {
        Write-Log "SVC SKIP $Name (not present)"
        return
    }

    try {
        if ($svc.Status -ne 'Stopped') {
            Stop-Service -Name $Name -Force -ErrorAction Stop
            Write-Log "SVC STOPPED $Name"
        }
    } catch {
        Write-Log "SVC STOP WARN $Name - $($_.Exception.Message)"
        & sc.exe stop $Name 2>&1 | Out-Null
    }

    $extra = if ($script:SvcSids.ContainsKey($Name)) { $script:SvcSids[$Name] } else { '' }
    Lock-NovaServiceDacl -ServiceName $Name -ExtraSid $extra | Out-Null

    & sc.exe config $Name start= disabled 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) { Write-Log "SVC sc disabled $Name" }
    else { Write-Log "SVC sc WARN $Name (continuing via registry)" }

    Set-NovaServiceDisabledEverywhere -ServiceName $Name
    Remove-NovaTriggers -ServiceName $Name
    Neutralize-NovaRecovery -ServiceName $Name
}

function Harden-NovaTaskFile {
    param([string]$TaskPath)
    $fp = Join-Path "$env:SystemRoot\System32\Tasks" $TaskPath.TrimStart('\')
    if (-not (Test-Path $fp)) { return $false }

    try {
        Enable-NovaPrivilege 'SeTakeOwnershipPrivilege'
        & takeown.exe /F $fp 2>&1 | Out-Null
        & icacls.exe $fp /grant 'Administrators:(F)' 2>&1 | Out-Null

        try {
            $xml = Get-Content -Path $fp -Raw -ErrorAction Stop
            if ($xml -match '<Enabled>true</Enabled>') {
                $xml = $xml -replace '<Enabled>true</Enabled>', '<Enabled>false</Enabled>'
                Set-Content -Path $fp -Value $xml -Encoding UTF8 -Force -ErrorAction Stop
            }
        } catch {}

        & icacls.exe $fp /remove:d 'SYSTEM' 2>&1 | Out-Null
        & icacls.exe $fp /remove:d 'NT SERVICE\TrustedInstaller' 2>&1 | Out-Null
        & icacls.exe $fp /deny 'SYSTEM:(M)' 2>&1 | Out-Null
        & icacls.exe $fp /deny 'NT SERVICE\TrustedInstaller:(M)' 2>&1 | Out-Null
        return ($LASTEXITCODE -eq 0)
    } catch {
        return $false
    }
}

function Disable-NovaWuTask {
    param([string]$TaskPath)

    $last = $TaskPath.LastIndexOf('\')
    if ($last -lt 0) { return }
    $folder = $TaskPath.Substring(0, $last + 1)
    $name   = $TaskPath.Substring($last + 1)

    $task = Get-ScheduledTask -TaskPath $folder -TaskName $name -ErrorAction SilentlyContinue
    if (-not $task) {
        Write-Log "TASK SKIP $TaskPath"
        return
    }

    $selfHeal = ($TaskPath -like '\Microsoft\Windows\WaaSMedic\*') -or
                ($TaskPath -like '\Microsoft\Windows\UpdateOrchestrator\*') -or
                ($TaskPath -like '*\sih') -or ($TaskPath -like '*\sihboot')

    if ($selfHeal) {
        if (Harden-NovaTaskFile -TaskPath $TaskPath) {
            Write-Log "TASK file ACL deny: $TaskPath"
        } else {
            Write-Log "TASK file ACL WARN: $TaskPath"
        }

        $cachePaths = @(
            'SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache\Tree\Microsoft\Windows\WaaSMedic',
            'SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache\Tree\Microsoft\Windows\UpdateOrchestrator',
            ("SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache\Tree" + $TaskPath)
        ) | Select-Object -Unique

        foreach ($regPath in $cachePaths) {
            if (-not (Test-Path "HKLM:\$regPath")) { continue }
            $extra = if ($regPath -match 'WaaSMedic') { $script:SvcSids['WaaSMedicSvc'] } else { '' }
            if (Add-NovaRegDeny -KeyPath $regPath -ExtraServiceSid $extra) {
                Write-Log "TASK TaskCache deny: HKLM:\$regPath"
            } else {
                Write-Log "TASK TaskCache WARN: HKLM:\$regPath"
            }
        }
    }

    $disabled = $false
    try {
        Disable-ScheduledTask -TaskPath $folder -TaskName $name -ErrorAction Stop | Out-Null
        Write-Log "TASK disabled: $TaskPath"
        $disabled = $true
    } catch {}

    if (-not $disabled) {
        & schtasks.exe /Change /TN $TaskPath /Disable 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Write-Log "TASK schtasks disabled: $TaskPath"
            $disabled = $true
        }
    }

    if ($disabled -and -not $selfHeal) {
        if (Harden-NovaTaskFile -TaskPath $TaskPath) {
            Write-Log "TASK file ACL deny: $TaskPath"
        }
    }

    if (-not $disabled) {
        if (Harden-NovaTaskFile -TaskPath $TaskPath) {
            Write-Log "TASK disabled via file ACL: $TaskPath"
        } else {
            Write-Log "TASK FAIL: $TaskPath"
        }
    }
}

function Rename-NovaLockedFile {
    param([string]$FilePath)
    if (-not (Test-Path $FilePath)) { return }
    $bak = $FilePath + $BakSuffix
    try {
        Enable-NovaPrivilege 'SeTakeOwnershipPrivilege'
        Enable-NovaPrivilege 'SeRestorePrivilege'
        & takeown.exe /F $FilePath /A 2>&1 | Out-Null
        & icacls.exe $FilePath /grant 'Administrators:(F)' 2>&1 | Out-Null

        if (-not (Test-Path $bak)) {
            Rename-Item -Path $FilePath -NewName (Split-Path $bak -Leaf) -Force -ErrorAction Stop
            Write-Log "FILE renamed: $(Split-Path $FilePath -Leaf)"
        } else {
            Remove-Item -Path $FilePath -Force -ErrorAction Stop
            Write-Log "FILE removed (bak exists): $(Split-Path $FilePath -Leaf)"
        }

        if (Test-Path $bak) {
            & icacls.exe $bak /deny 'SYSTEM:(F)' 2>&1 | Out-Null
            & icacls.exe $bak /deny 'NT SERVICE\TrustedInstaller:(F)' 2>&1 | Out-Null
            Write-Log "FILE deny ACL: $(Split-Path $bak -Leaf)"
        }
    } catch {
        Write-Log "FILE WARN $(Split-Path $FilePath -Leaf) - $($_.Exception.Message)"
        try {
            if (Test-Path $FilePath) {
                & icacls.exe $FilePath /deny 'SYSTEM:(F)' 2>&1 | Out-Null
                & icacls.exe $FilePath /deny 'NT SERVICE\TrustedInstaller:(F)' 2>&1 | Out-Null
                Write-Log "FILE in-place deny: $(Split-Path $FilePath -Leaf)"
            }
        } catch {
            Write-Log "FILE deny FAIL: $(Split-Path $FilePath -Leaf)"
        }
    }
}

function Harden-NovaWaaSMedic {
    Write-Log '--- Hardening WaaSMedic binaries ---'
    $sys32 = "$env:SystemRoot\System32"
    foreach ($f in @(
        "$sys32\WaaSMedicSvc.dll",
        "$sys32\WaaSMedic.exe",
        "$sys32\WaaSMedicAgent.exe",
        "$sys32\WaaSMedicCapsule.dll",
        "$sys32\WaaSMedicPS.dll"
    )) { Rename-NovaLockedFile -FilePath $f }

    Write-Log '--- Nullifying WaaSMedic ImagePath ---'
    $nullPath = '%SystemRoot%\System32\svchost.exe -k NovaWuNull'
    foreach ($path in (Get-NovaControlSetPaths -ServiceName 'WaaSMedicSvc')) {
        try {
            Set-ItemProperty -Path "HKLM:\$path" -Name 'ImagePath' -Value $nullPath -Type ExpandString -Force -ErrorAction SilentlyContinue
        } catch {}
        Write-Log "WaaSMedic ImagePath null [$($path.Split('\')[1])]"
    }
}

function Harden-NovaUpfcAndXml {
    Write-Log '--- Hardening upfc / SIHClient ---'
    $sys32 = "$env:SystemRoot\System32"
    foreach ($f in @("$sys32\upfc.exe", "$sys32\SIHClient.exe")) {
        Rename-NovaLockedFile -FilePath $f
    }

    Write-Log '--- Patching WaaS XML definitions ---'
    $waasDir = "$env:SystemRoot\WaaS\Services"
    if (-not (Test-Path $waasDir)) {
        Write-Log 'WaaS\Services not present (skip)'
        return
    }

    Get-ChildItem -Path $waasDir -Filter '*.xml' -ErrorAction SilentlyContinue | ForEach-Object {
        $xmlFile = $_
        $xmlPath = $xmlFile.FullName
        $bakPath = $xmlPath + $BakSuffix
        try {
            Enable-NovaPrivilege 'SeTakeOwnershipPrivilege'
            & takeown.exe /F $xmlPath /A 2>&1 | Out-Null
            & icacls.exe $xmlPath /grant 'Administrators:(F)' 2>&1 | Out-Null

            $content = [IO.File]::ReadAllText($xmlPath)
            if (-not (Test-Path $bakPath)) {
                [IO.File]::Copy($xmlPath, $bakPath, $false)
            }
            $mod = $false
            if ($content -match 'start\s*=\s*"(demand|auto|delayedAuto)"') {
                $content = $content -replace 'start\s*=\s*"(demand|auto|delayedAuto)"', 'start="disabled"'
                $mod = $true
            }
            if ($content -match '<enabled>\s*true\s*</enabled>') {
                $content = $content -replace '<enabled>\s*true\s*</enabled>', '<enabled>false</enabled>'
                $mod = $true
            }
            if ($mod) {
                [IO.File]::WriteAllText($xmlPath, $content)
                Write-Log "XML patched: $($xmlFile.Name)"
            } else {
                Write-Log "XML already patched: $($xmlFile.Name)"
            }
        } catch {
            Write-Log "XML WARN $($xmlFile.Name) - $($_.Exception.Message)"
        }
    }

    try {
        Enable-NovaPrivilege 'SeTakeOwnershipPrivilege'
        & takeown.exe /F $waasDir /A 2>&1 | Out-Null
        & icacls.exe $waasDir /grant 'Administrators:(OI)(CI)(F)' /T 2>&1 | Out-Null
        & icacls.exe $waasDir /deny 'SYSTEM:(OI)(CI)(W,D)' 2>&1 | Out-Null
        & icacls.exe $waasDir /deny 'NT SERVICE\TrustedInstaller:(OI)(CI)(W,D)' 2>&1 | Out-Null
        Write-Log 'WaaS\Services write deny applied'
    } catch {
        Write-Log 'WaaS\Services deny WARN'
    }
}

# ===================== MAIN =====================
Write-Log '===== Starting disable-windows-update (hardened) ====='
Enable-NovaRegPrivileges
Enable-NovaPrivilege 'SeDebugPrivilege'

# Policies
$wu = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
$au = Join-Path $wu 'AU'
$do = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization'
$store = 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsStore'
$legacy = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update'
$driver = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\DriverSearching'
$driverPol = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DriverSearching'
$deviceMeta = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Device Metadata'

Write-Log '--- Applying update block policies ---'
Set-RegDword $au 'NoAutoUpdate' 1
Set-RegDword $au 'AUOptions' 1
Set-RegDword $au 'UseWUServer' 1
Set-RegDword $au 'NoAUAsDefaultShutdownOption' 1
Set-RegDword $au 'AutomaticMaintenanceEnabled' 0
Set-RegDword $au 'ScheduledInstallDay' 0
Set-RegDword $au 'ScheduledInstallTime' 0

Set-RegDword $wu 'DoNotConnectToWindowsUpdateInternetLocations' 1
Set-RegDword $wu 'DisableDualScan' 1
Set-RegDword $wu 'SetDisableUXWUAccess' 1
Set-RegDword $wu 'DisableWindowsUpdateAccess' 1
Set-RegDword $wu 'ExcludeWUDriversInQualityUpdate' 1
Set-RegDword $wu 'SetUpdateNotificationLevel' 1
Set-RegDword $wu 'UpdateNotificationLevel' 2
Set-RegDword $wu 'SetAllowOptionalContent' 1
Set-RegDword $wu 'AllowOptionalContent' 3
Set-RegDword $wu 'SetDisablePauseUpdates' 1
Set-RegString $wu 'WUServer' 'http://127.0.0.1'
Set-RegString $wu 'WUStatusServer' 'http://127.0.0.1'

Set-RegDword $do 'DODownloadMode' 0
Set-RegDword $store 'AutoDownload' 2
Set-RegDword $store 'DisableOSUpgrade' 1
Set-RegDword $legacy 'AUOptions' 1
Set-RegDword $legacy 'IncludeRecommendedUpdates' 0
Set-RegDword $driver 'SearchOrderConfig' 0
Set-RegDword $driver 'DontSearchWindowsUpdate' 1
Set-RegDword $driverPol 'DontSearchWindowsUpdate' 1
Set-RegDword $driverPol 'DriverUpdateWizardWuSearchEnabled' 0
Set-RegDword $driverPol 'DontPromptForWindowsUpdate' 1
Set-RegDword $deviceMeta 'PreventDeviceMetadataFromNetwork' 1

try {
    $ver = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').DisplayVersion
    if ($ver) {
        Set-RegDword $wu 'TargetReleaseVersion' 1
        Set-RegString $wu 'TargetReleaseVersionInfo' $ver
    }
} catch {
    Write-Log "TargetReleaseVersion WARN - $($_.Exception.Message)"
}

$services = @('wuauserv', 'UsoSvc', 'WaaSMedicSvc', 'DoSvc', 'BITS', 'uhssvc')
Write-Log '--- Stopping / locking update services ---'
foreach ($s in $services) { Disable-NovaWuService -Name $s }

if (Get-Service -Name 'WaaSMedicSvc' -ErrorAction SilentlyContinue) {
    Harden-NovaWaaSMedic
}
Harden-NovaUpfcAndXml

$tasks = @(
    '\Microsoft\Windows\WindowsUpdate\Scheduled Start',
    '\Microsoft\Windows\WindowsUpdate\UpdatesDeployment',
    '\Microsoft\Windows\WindowsUpdate\sih',
    '\Microsoft\Windows\WindowsUpdate\sihboot',
    '\Microsoft\Windows\UpdateOrchestrator\Schedule Scan',
    '\Microsoft\Windows\UpdateOrchestrator\Schedule Scan Static Task',
    '\Microsoft\Windows\UpdateOrchestrator\USO_UxBroker',
    '\Microsoft\Windows\UpdateOrchestrator\UpdateModelTask',
    '\Microsoft\Windows\UpdateOrchestrator\MusUx_UpdateInterval',
    '\Microsoft\Windows\UpdateOrchestrator\Reboot',
    '\Microsoft\Windows\UpdateOrchestrator\Reboot_AC',
    '\Microsoft\Windows\UpdateOrchestrator\Reboot_BAT',
    '\Microsoft\Windows\UpdateOrchestrator\Schedule Work',
    '\Microsoft\Windows\UpdateOrchestrator\Schedule Wake To Work',
    '\Microsoft\Windows\UpdateOrchestrator\UUS Failover Task',
    '\Microsoft\Windows\InstallService\ScanForUpdates',
    '\Microsoft\Windows\InstallService\ScanForUpdatesAsUser',
    '\Microsoft\Windows\WaaSMedic\PerformRemediation'
)

Write-Log '--- Disabling / locking update tasks ---'
foreach ($t in $tasks) { Disable-NovaWuTask -TaskPath $t }

Write-Log '===== Completed disable-windows-update  ====='
exit 0
