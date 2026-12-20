#Requires -Version 5.1
<#
.SYNOPSIS
    Automates WiFi configuration of a factory-reset Chromecast H2G2-42.
.DESCRIPTION
    Scans for a Chromecast hotspot, fetches the device RSA public key, encrypts
    home WiFi credentials, pushes config via the Chromecast setup API, then
    reconnects the controlling machine to the home network and verifies success.
.NOTES
    Authorship:
        Original research scripts (connect_wifi.sh, commit_wifi.sh,
        encrypt_password.sh, create_pem.sh, create_key_rsa.sh, get_info.sh,
        verify_wifi.sh) written by @rbrisita (https://github.com/rbrisita).
        This all-in-one script inlines and extends that original work.
        Developed with AI assistance (Claude, by Anthropic).

    Tested on:
        Windows 11 / PowerShell 5.1 and 7.4.13 / Chromecast H2G2-42

    Compatible    : Windows PowerShell 5.1 and PowerShell 7+
    Hard requires : netsh (built-in Windows)
    Crypto        : .NET System.Security.Cryptography (built-in, no OpenSSL needed)
    Admin         : required for netsh profile management; script re-launches
                    elevated automatically if needed.
#>

param(
    # Set when the script re-launches itself elevated, so that the new window
    # stays open at the end instead of closing before the output can be read.
    [switch]$Relaunched
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# --- Chromecast API constants -------------------------------------------------
$CC_PORT       = '8008'
$CC_HOTSPOT_IP = '192.168.255.249'      # Static IP the Chromecast hotspot self-assigns
$CC_EUREKA     = '/setup/eureka_info'
$CC_CFG_NET    = '/setup/configured_networks'

# --- Globals set during execution --------------------------------------------
$script:Iface  = ''    # Wireless interface name  (e.g. "Wi-Fi")
$script:CcSsid = ''    # Chosen Chromecast hotspot SSID
$script:CcIp   = ''    # Chromecast IP or hostname on the active network
$script:HotspotProfile  = ''     # Temporary profile added for the hotspot
$script:SwitchedNetwork = $false # True once the PC has left its own network
$script:RestoreProfile  = $null  # Saved profile the PC was using before
$script:Restored        = $false
$script:Logging         = $false
$script:LogFile         = ''

# --- Folder of this script: .env is read from and logs\ are written here ----
$ScriptDir = $PSScriptRoot

# --- Temp workspace - scrubbed in finally block -------------------------------
$WorkDir = Join-Path $env:TEMP ([System.IO.Path]::GetRandomFileName())
$null    = New-Item -ItemType Directory -Path $WorkDir

# =============================================================================
# WlanScan P/Invoke
# netsh wlan show networks only reads the background scan cache; it cannot
# force a fresh scan. WlanScan() tells the driver to scan all bands immediately.
#
# WLAN_INTERFACE_INFO_LIST layout (wlanapi.h):
#   DWORD dwNumberOfItems  (+0, 4 bytes)
#   DWORD dwIndex          (+4, 4 bytes)
#   WLAN_INTERFACE_INFO[]  (+8, 532 bytes each):
#     GUID   InterfaceGuid               (16 bytes)
#     WCHAR  strInterfaceDescription[256] (512 bytes)
#     DWORD  isState                     (4 bytes)
# =============================================================================

$wlanCode = @'
using System;
using System.Runtime.InteropServices;

public static class WlanScanHelper {
    [DllImport("wlanapi.dll")]
    static extern uint WlanOpenHandle(uint ver, IntPtr res, out uint negVer, out IntPtr handle);

    [DllImport("wlanapi.dll")]
    static extern uint WlanCloseHandle(IntPtr handle, IntPtr res);

    [DllImport("wlanapi.dll")]
    static extern uint WlanScan(IntPtr handle, ref Guid ifGuid, IntPtr ssid, IntPtr ie, IntPtr res);

    [DllImport("wlanapi.dll")]
    static extern uint WlanEnumInterfaces(IntPtr handle, IntPtr res, out IntPtr ifList);

    [DllImport("wlanapi.dll")]
    static extern void WlanFreeMemory(IntPtr mem);

    public static bool TriggerScan() {
        uint neg; IntPtr h;
        if (WlanOpenHandle(2, IntPtr.Zero, out neg, out h) != 0) return false;
        try {
            IntPtr list;
            if (WlanEnumInterfaces(h, IntPtr.Zero, out list) != 0) return false;
            try {
                int count = Marshal.ReadInt32(list);
                for (int i = 0; i < count; i++) {
                    IntPtr item = new IntPtr(list.ToInt64() + 8 + i * 532);
                    byte[] b = new byte[16];
                    Marshal.Copy(item, b, 0, 16);
                    Guid g = new Guid(b);
                    WlanScan(h, ref g, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
                }
                return true;
            } finally { WlanFreeMemory(list); }
        } finally { WlanCloseHandle(h, IntPtr.Zero); }
    }
}
'@

Add-Type -TypeDefinition $wlanCode

# =============================================================================
# SECTION 1: Logging
# =============================================================================

function Write-Log  { param([string]$Msg) Write-Host "`n[*] $Msg" }
function Write-Ok   { param([string]$Msg) Write-Host "    + $Msg" -ForegroundColor Green }
function Write-Warn { param([string]$Msg) Write-Host "[!] $Msg"   -ForegroundColor Yellow }

# Throws so the finally block in Main still runs; Main prints the message.
function Write-Fail {
    param([string]$Msg)
    $ex = New-Object System.Exception $Msg
    $ex.Data['Expected'] = $true
    throw $ex
}

# Writes the whole console output to logs\chromecast_setup_<date>_<time>.log
# next to the script. Passwords are never printed, so they never reach the log.
function Start-Log {
    $dir = Join-Path $ScriptDir 'logs'
    try {
        $null = New-Item -ItemType Directory -Path $dir -Force
        $script:LogFile = Join-Path $dir ('chromecast_setup_{0:yyyyMMdd_HHmmss}.log' -f (Get-Date))
        $null = Start-Transcript -Path $script:LogFile
        $script:Logging = $true
        Write-Ok "Log file: $($script:LogFile)"
    } catch {
        Write-Warn "Could not start log file: $($_.Exception.Message)"
    }
}

function Stop-Log {
    if (-not $script:Logging) { return }
    $script:Logging = $false
    try { $null = Stop-Transcript } catch { }
    Write-Host "`n    Log saved to $($script:LogFile)"
}

# =============================================================================
# SECTION 2: Admin Elevation
# Connecting to new SSIDs and managing WLAN profiles requires administrator
# rights on Windows. If not elevated, re-launch self with RunAs and exit.
# =============================================================================

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    ([Security.Principal.WindowsPrincipal]$id).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )
}

function Invoke-ElevatedIfNeeded {
    if (Test-IsAdmin) { return }

    Write-Warn 'Administrator privileges required. Re-launching elevated...'
    # Use pwsh.exe for PowerShell 7+, powershell.exe for 5.1
    $exe = if ($PSVersionTable.PSVersion.Major -ge 6) { 'pwsh.exe' } else { 'powershell.exe' }
    Start-Process -FilePath $exe `
        -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Relaunched" `
        -Verb RunAs
    exit
}

# =============================================================================
# SECTION 3: Wireless Interface Detection
# Uses Get-NetAdapter because netsh output is translated on non-English Windows.
# =============================================================================

function Get-WifiInterface {
    Write-Log 'Detecting wireless interface...'

    # NdisPhysicalMedium 9 = Native 802.11. Prefer an adapter that is already up.
    $adapters = @(
        Get-NetAdapter -Physical -ErrorAction SilentlyContinue |
        Where-Object { [int]$_.NdisPhysicalMedium -eq 9 } |
        Sort-Object { [int]$_.InterfaceOperationalStatus -ne 1 }
    )

    if ($adapters.Count -eq 0) {
        Write-Fail 'No wireless interface found. Ensure a WiFi adapter is installed and enabled.'
    }

    $script:Iface = $adapters[0].Name
    Write-Ok "Interface: $($script:Iface)"
}

# =============================================================================
# SECTION 4: Scan for Chromecast SSIDs
# Triggers a fresh scan via netsh, then filters results for SSID names
# starting with "Chromecast". Presents a numbered menu if multiple are found.
# =============================================================================

function Select-ChromecastSsid {
    Write-Log 'Scanning for Chromecast hotspots (this may take a few seconds)...'

    # Trigger an immediate driver-level scan then allow results to populate.
    # netsh alone only reads the background cache; WlanScan() forces all bands now.
    $null = [WlanScanHelper]::TriggerScan()
    Start-Sleep -Seconds 5

    $output = netsh wlan show networks mode=bssid
    $ssids  = @(
        $output |
        Select-String '^\s*SSID \d+\s+:\s+(Chromecast.+)$' |
        ForEach-Object { $_.Matches[0].Groups[1].Value.Trim() } |
        Sort-Object -Unique
    )

    if ($ssids.Count -eq 0) {
        Write-Fail 'No Chromecast SSIDs found. Ensure the device is factory-reset and broadcasting.'
    }

    if ($ssids.Count -eq 1) {
        $script:CcSsid = $ssids[0]
        Write-Ok "Found: $($script:CcSsid)"
        return
    }

    Write-Host "`n    Multiple Chromecasts found:"
    for ($i = 0; $i -lt $ssids.Count; $i++) {
        Write-Host "      [$($i + 1)] $($ssids[$i])"
    }

    $sel = Read-Host "    Select [1-$($ssids.Count)]"
    if ($sel -notmatch '^\d+$' -or [int]$sel -lt 1 -or [int]$sel -gt $ssids.Count) {
        Write-Fail "Invalid selection: $sel"
    }

    $script:CcSsid = $ssids[[int]$sel - 1]
    Write-Ok "Selected: $($script:CcSsid)"
}

# =============================================================================
# SECTION 5: Settings, passwords and WiFi handling
#
# The PC's own saved WiFi profiles are never deleted, changed or created. Only
# a temporary open profile for the Chromecast hotspot is added, and it is
# removed again at the end. Afterwards the PC reconnects with the saved profile
# it was using before the script started.
#
# netsh output is translated on non-English Windows. Only the untranslated
# "SSID" line is parsed; everything else comes from Get-NetAdapter or from
# exported profile XML, which is the same in every language.
# =============================================================================

# Reads KEY=VALUE lines from a .env file. Lines starting with # are comments.
# Everything after the first "=" is the value (no inline comments, so "#" can
# be part of a password); surrounding quotes are removed.
function Import-DotEnv {
    param([string]$Path)
    $vars = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $vars }

    foreach ($line in Get-Content -LiteralPath $Path -Encoding UTF8) {
        if ($line -match '^\s*(#|$)') { continue }
        if ($line -match '^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=(.*)$') {
            $key = $Matches[1]
            $val = $Matches[2].Trim()
            if ($val.Length -ge 2 -and $val[0] -eq $val[$val.Length - 1] -and "$($val[0])" -match "^['""]$") {
                $val = $val.Substring(1, $val.Length - 2)
            }
            $vars[$key] = $val
        }
    }
    Write-Ok "Settings loaded from $Path"
    return $vars
}

# Reads a line without echoing it and returns it as a plain string.
function Read-Secret {
    param([string]$Prompt)
    $sec  = Read-Host $Prompt -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try     { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

# SSID the wireless adapter is connected to right now, or '' if none.
function Get-CurrentSsid {
    $adapter = Get-NetAdapter -Name $script:Iface -ErrorAction SilentlyContinue
    if (-not $adapter -or [int]$adapter.InterfaceOperationalStatus -ne 1) { return '' }

    $out = (netsh wlan show interfaces 2>&1) | Out-String
    if ($out -match '(?m)^\s+SSID\s+:\s*(.+?)\s*$') { return $Matches[1] }
    return ''
}

function Wait-WifiConnected {
    param([string]$Ssid, [int]$TimeoutSec = 30)

    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if ((Get-CurrentSsid) -ceq $Ssid) { return $true }
        Start-Sleep -Seconds 2
    }
    return $false
}

# Finds the saved Windows profile for an SSID, read-only. Returns its profile
# name and stored password, or $null. The export holds passwords in clear text,
# so it is deleted right after reading.
function Get-SavedWifiProfile {
    param([string]$Ssid)

    $dir = Join-Path $WorkDir ([System.IO.Path]::GetRandomFileName())
    $null = New-Item -ItemType Directory -Path $dir
    $ns   = @{ w = 'http://www.microsoft.com/networking/WLAN/profile/v1' }

    try {
        $null = netsh wlan export profile folder="$dir" interface="$($script:Iface)" key=clear 2>&1

        foreach ($file in Get-ChildItem -LiteralPath $dir -Filter '*.xml') {
            $xml = New-Object System.Xml.XmlDocument
            try { $xml.Load($file.FullName) } catch { continue }

            $ssidNode = Select-Xml -Xml $xml -Namespace $ns -XPath '/w:WLANProfile/w:SSIDConfig/w:SSID/w:name' |
                        Select-Object -First 1
            if (-not $ssidNode -or $ssidNode.Node.InnerText -cne $Ssid) { continue }

            $nameNode = Select-Xml -Xml $xml -Namespace $ns -XPath '/w:WLANProfile/w:name' |
                        Select-Object -First 1
            $keyNode  = Select-Xml -Xml $xml -Namespace $ns -XPath '/w:WLANProfile/w:MSM/w:security/w:sharedKey/w:keyMaterial' |
                        Select-Object -First 1

            return [pscustomobject]@{
                Name = $nameNode.Node.InnerText
                Ssid = $Ssid
                Key  = if ($keyNode) { $keyNode.Node.InnerText } else { '' }
            }
        }
        return $null
    } finally {
        Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
    }
}

# Gets the home WiFi password from .env, the saved Windows profile or a prompt,
# and catches typos by comparing with the saved profile or asking twice.
function Get-HomePassword {
    param([string]$Ssid, $Saved, [string]$EnvPassword)

    $savedKey = if ($Saved) { $Saved.Key } else { '' }

    if (-not [string]::IsNullOrEmpty($EnvPassword)) {
        $pw = $EnvPassword
        Write-Ok 'Home WiFi password taken from .env.'
    } elseif ($savedKey) {
        $pw = Read-Secret '  Home WiFi Password (press Enter to use the one saved in Windows)'
        if ($pw -eq '') {
            Write-Ok "Using the password saved in Windows for '$Ssid'."
            return $savedKey
        }
    } else {
        $pw = Read-Secret '  Home WiFi Password'
        if ($pw -eq '') { Write-Fail 'Password cannot be empty.' }
        $again = Read-Secret '  Repeat Home WiFi Password'
        if ($pw -cne $again) { Write-Fail 'The two passwords do not match.' }
    }

    if ($savedKey -and $pw -cne $savedKey) {
        Write-Warn "This password differs from the one saved in Windows for '$Ssid'."
        $answer = Read-Host '  Continue anyway? [y/N]'
        if ($answer -notmatch '^\s*(y|yes|j|ja)\s*$') { Write-Fail 'Aborted. Please check the password.' }
    }

    if ($pw.Length -lt 8 -or $pw.Length -gt 64) {
        Write-Warn 'WPA2 passwords are 8 to 63 characters long. Please double-check it.'
    }
    return $pw
}

function Connect-ChromecastHotspot {
    param([string]$Ssid)
    Write-Log "Connecting to '$Ssid'..."

    $profileXml = @"
<?xml version="1.0"?>
<WLANProfile xmlns="http://www.microsoft.com/networking/WLAN/profile/v1">
  <name>$Ssid</name>
  <SSIDConfig><SSID><name>$Ssid</name></SSID></SSIDConfig>
  <connectionType>ESS</connectionType>
  <connectionMode>manual</connectionMode>
  <MSM><security><authEncryption>
    <authentication>open</authentication>
    <encryption>none</encryption>
    <useOneX>false</useOneX>
  </authEncryption></security></MSM>
</WLANProfile>
"@
    $profilePath = Join-Path $WorkDir 'hotspot_profile.xml'
    $profileXml | Out-File -FilePath $profilePath -Encoding utf8 -Force

    # Only the Chromecast's own hotspot profile is ever replaced.
    $null = netsh wlan delete profile name="$Ssid" interface="$($script:Iface)" 2>&1

    $addOut = netsh wlan add profile filename="$profilePath" `
                    interface="$($script:Iface)" user=all 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Fail "Failed to add temporary WiFi profile for '$Ssid': $addOut"
    }
    $script:HotspotProfile  = $Ssid
    $script:SwitchedNetwork = $true

    $connOut = netsh wlan connect name="$Ssid" interface="$($script:Iface)" 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Fail "Failed to initiate connection to '$Ssid': $connOut"
    }

    if (-not (Wait-WifiConnected -Ssid $Ssid -TimeoutSec 30)) {
        Write-Fail "Timed out waiting to connect to '$Ssid'."
    }

    Write-Ok "Connected to '$Ssid'."
}

# Removes the temporary hotspot profile and reconnects the PC with the saved
# profile it used before. Runs at most once, also after an error.
function Restore-Wifi {
    if ($script:Restored -or -not $script:SwitchedNetwork) { return }
    $script:Restored = $true

    if ($script:HotspotProfile) {
        $null = netsh wlan delete profile name="$($script:HotspotProfile)" interface="$($script:Iface)" 2>&1
        Write-Ok "Removed temporary profile '$($script:HotspotProfile)'."
        $script:HotspotProfile = ''
    }

    $p = $script:RestoreProfile
    if (-not $p) {
        Write-Warn 'The PC was not connected to a saved WiFi before. Reconnect manually if needed.'
        return
    }

    Write-Log "Reconnecting to '$($p.Ssid)' using its saved Windows profile..."
    $null = netsh wlan connect name="$($p.Name)" ssid="$($p.Ssid)" interface="$($script:Iface)" 2>&1
    if ($LASTEXITCODE -ne 0 -or -not (Wait-WifiConnected -Ssid $p.Ssid -TimeoutSec 30)) {
        Write-Warn "Could not reconnect to '$($p.Ssid)' automatically. Its saved profile is unchanged; reconnect manually."
        return
    }
    Write-Ok "Reconnected to '$($p.Ssid)'."
}

# =============================================================================
# SECTION 6: HTTP helpers (TLS 1.2 + cert bypass + User-Agent suppression)
#
# PS 5.1 needs ServicePointManager for TLS and cert config; PS 7+ has the
# cleaner -SkipCertificateCheck flag.
#
# The Chromecast setup API returns 404 to any POST request carrying a
# browser-style User-Agent header, which Invoke-RestMethod adds automatically.
# Invoke-CcPost explicitly suppresses it via -Headers @{ 'User-Agent' = '' }.
# GET requests to eureka_info are unaffected and need no suppression.
# Confirmed by testing against a local HttpListener mirror and a live device.
# =============================================================================

function Set-TlsConfig {
    if ($PSVersionTable.PSVersion.Major -lt 6) {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        [Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
    }
}

function Invoke-CcGet {
    param([string]$Uri)
    Set-TlsConfig
    $p = @{ Uri = $Uri; Method = 'GET'; ErrorAction = 'Stop' }
    if ($PSVersionTable.PSVersion.Major -ge 6) { $p['SkipCertificateCheck'] = $true }
    return Invoke-RestMethod @p
}

function Invoke-CcPost {
    param([string]$Uri, [string]$Body)

    # The Chromecast setup API returns 404 to any request carrying a browser-style
    # User-Agent header (which Invoke-RestMethod adds automatically). Passing an
    # empty string suppresses it, producing identical behaviour to HttpWebRequest.
    Set-TlsConfig
    $p = @{
        Uri         = $Uri
        Method      = 'POST'
        Body        = $Body
        ContentType = 'application/json'
        Headers     = @{ 'User-Agent' = '' }
        ErrorAction = 'Stop'
    }
    if ($PSVersionTable.PSVersion.Major -ge 6) { $p['SkipCertificateCheck'] = $true }
    return Invoke-RestMethod @p
}

# =============================================================================
# SECTION 7: Fetch Chromecast Device Info
# Inlines get_info.sh -- fetches /setup/eureka_info from the device.
# Extends it with mDNS, static IP, and arp -a fallbacks.
# =============================================================================

# Returns unicast IPs from arp -a. Broadcast/multicast entries are dropped by MAC
# because the "dynamic"/"static" column is translated on non-English Windows.
function Get-ArpIps {
    arp -a 2>&1 |
    Select-String '^\s*(\d+\.\d+\.\d+\.\d+)\s+(?!ff-ff-ff|01-00-5e)(?:[\da-f]{2}-){5}[\da-f]{2}\s' |
    ForEach-Object { $_.Matches[0].Groups[1].Value }
}

function Get-EurekaInfo {
    Write-Log 'Fetching Chromecast device info...'

    foreach ($endpoint in @(
        @{ Url = "http://chromecast.local:${CC_PORT}${CC_EUREKA}"; Label = 'chromecast.local';  Ip = 'chromecast.local' },
        @{ Url = "http://${CC_HOTSPOT_IP}:${CC_PORT}${CC_EUREKA}"; Label = $CC_HOTSPOT_IP;      Ip = $CC_HOTSPOT_IP    }
    )) {
        try {
            $info          = Invoke-CcGet -Uri $endpoint.Url
            $script:CcIp   = $endpoint.Ip
            Write-Ok "Reached via $($endpoint.Label)"
            return $info
        } catch { <# try next endpoint #> }
    }

    # Fall back: parse arp -a for unicast entries and probe each
    Write-Warn 'mDNS and static IP failed; scanning via arp -a...'

    $ips = @(Get-ArpIps)

    foreach ($ip in $ips) {
        try {
            $url           = "http://${ip}:${CC_PORT}${CC_EUREKA}"
            $info          = Invoke-CcGet -Uri $url
            $script:CcIp   = $ip
            Write-Ok "Reached via arp fallback: $ip"
            return $info
        } catch { <# try next IP #> }
    }

    Write-Fail 'Could not reach Chromecast on hotspot network. Is the device broadcasting?'
}

# =============================================================================
# SECTION 8: RSA Encryption (.NET - no OpenSSL required)
#
# Inlines the logic of create_key_rsa.sh / create_pem.sh / encrypt_password.sh.
#
# The public_key field from eureka_info is a base64-encoded DER blob in PKCS#1
# RSAPublicKey format (a bare SEQUENCE of two INTEGERs: modulus and exponent).
# We parse the ASN.1 DER manually to extract those values, import them into
# RSACryptoServiceProvider, and encrypt with PKCS#1 v1.5 padding - which
# matches the default behaviour of `openssl pkeyutl -encrypt`.
#
# Read-DerLength handles both short-form (1 byte) and long-form (multi-byte)
# DER length encodings, covering any RSA key size.
# =============================================================================

function Read-DerLength {
    param([byte[]]$Data, [int]$Pos)
    $first = $Data[$Pos]
    if ($first -lt 0x80) { return @($first, 1) }
    $numBytes = $first -band 0x7F
    $len      = 0
    for ($i = 1; $i -le $numBytes; $i++) {
        $len = ($len -shl 8) -bor $Data[$Pos + $i]
    }
    return @($len, (1 + $numBytes))
}

function ConvertFrom-Pkcs1PublicKey {
    param([string]$Base64Key)

    $der = [Convert]::FromBase64String($Base64Key)
    $pos = 0

    # Outer SEQUENCE (tag 0x30)
    if ($der[$pos] -ne 0x30) { Write-Fail 'Invalid PKCS#1 key: expected SEQUENCE tag (0x30).' }
    $pos++
    $r    = Read-DerLength $der $pos
    $pos += $r[1]

    # Modulus INTEGER (tag 0x02)
    if ($der[$pos] -ne 0x02) { Write-Fail 'Invalid PKCS#1 key: expected INTEGER tag for modulus.' }
    $pos++
    $r      = Read-DerLength $der $pos
    $modLen = $r[0]
    $pos   += $r[1]
    # Strip leading 0x00 sign byte that DER uses to keep positive integers unambiguous
    if ($der[$pos] -eq 0x00) { $pos++; $modLen-- }
    $modulus = $der[$pos..($pos + $modLen - 1)]
    $pos    += $modLen

    # Exponent INTEGER (tag 0x02)
    if ($der[$pos] -ne 0x02) { Write-Fail 'Invalid PKCS#1 key: expected INTEGER tag for exponent.' }
    $pos++
    $r      = Read-DerLength $der $pos
    $expLen = $r[0]
    $pos   += $r[1]
    $exponent = $der[$pos..($pos + $expLen - 1)]

    $params          = New-Object System.Security.Cryptography.RSAParameters
    $params.Modulus  = $modulus
    $params.Exponent = $exponent
    return $params
}

function Protect-WifiPassword {
    param([string]$PublicKeyB64, [string]$Password)

    $rsaParams = ConvertFrom-Pkcs1PublicKey -Base64Key $PublicKeyB64

    $rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider
    $rsa.ImportParameters($rsaParams)

    $pwBytes   = [System.Text.Encoding]::UTF8.GetBytes($Password)
    # $false = PKCS#1 v1.5 padding, matching `openssl pkeyutl -encrypt` default
    $encrypted = $rsa.Encrypt($pwBytes, $false)
    $rsa.Dispose()

    return [Convert]::ToBase64String($encrypted)
}

# =============================================================================
# SECTION 9: Configure Chromecast Over Hotspot API
# Inlines connect_wifi.sh and commit_wifi.sh.
# keep_hotspot_until_connected gives the controlling device time to reconnect
# before the Chromecast drops its own hotspot.
# =============================================================================

function Set-ChromecastWifi {
    param([string]$Ssid, [string]$EncPasswd)

    $base = "http://$($script:CcIp):${CC_PORT}"

    Write-Log 'Sending WiFi credentials to Chromecast...'
    $body = "{`"ssid`":`"$Ssid`",`"wpa_auth`":7,`"wpa_cipher`":4,`"enc_passwd`":`"$EncPasswd`"}"
    $null = Invoke-CcPost -Uri "$base/setup/connect_wifi" -Body $body
    Write-Ok 'Credentials sent.'

    Write-Log 'Committing WiFi configuration...'
    $null = Invoke-CcPost -Uri "$base/setup/save_wifi" -Body '{"keep_hotspot_until_connected": true}'
    Write-Ok 'Configuration committed.'
}

# =============================================================================
# SECTION 10: Verify Chromecast on Home Network
# Inlines verify_wifi.sh -- probes /setup/configured_networks on the device.
# Extends it with mDNS and arp -a fallbacks for IP discovery.
# =============================================================================

function Confirm-ChromecastOnline {
    Write-Log 'Waiting 15s for Chromecast to join home network...'
    Start-Sleep -Seconds 15

    # 1. mDNS - cheapest, no extra tools; Resolve-DnsName is built-in on Windows
    try {
        $null = Resolve-DnsName 'chromecast.local' -ErrorAction Stop
        $null = Invoke-CcGet -Uri "http://chromecast.local:${CC_PORT}${CC_CFG_NET}"
        Write-Ok 'Chromecast is online at chromecast.local'
        return
    } catch { <# fall through #> }

    # 2. arp -a fallback
    Write-Warn 'mDNS lookup failed; scanning via arp -a...'

    $ips = @(Get-ArpIps)

    foreach ($ip in $ips) {
        try {
            $null = Invoke-CcGet -Uri "http://${ip}:${CC_PORT}${CC_CFG_NET}"
            Write-Ok "Chromecast is online at $ip"
            return
        } catch { <# try next IP #> }
    }

    Write-Warn 'Chromecast not found on the home network yet. It may still be connecting.'
    Write-Warn 'If the TV still shows the setup screen after a minute, the WiFi password was'
    Write-Warn 'probably wrong. The hotspot stays on in that case, so just run the script again.'
}

# =============================================================================
# MAIN
# =============================================================================

function Main {
    try {
        # -- 1. Elevate if needed, start log file --------------------------
        Invoke-ElevatedIfNeeded
        Start-Log

        # -- 2. Detect wireless interface and current network --------------
        Get-WifiInterface

        $origSsid = Get-CurrentSsid
        if ($origSsid -like 'Chromecast*') {
            Write-Warn "The PC is connected to '$origSsid'; this will not be restored afterwards."
            $origSsid = ''
        } elseif ($origSsid) {
            Write-Ok "Currently connected to '$origSsid'; it will be restored at the end."
        }

        # -- 3. Home WiFi credentials (.env, saved profile or prompt) ------
        $settings = Import-DotEnv -Path (Join-Path $ScriptDir '.env')

        Write-Host ''
        if ($settings.ContainsKey('WIFI_SSID') -and $settings['WIFI_SSID']) {
            $HomeSsid = $settings['WIFI_SSID']
            Write-Ok "Home WiFi SSID taken from .env: $HomeSsid"
        } else {
            $HomeSsid = Read-Host '  Home WiFi SSID'
        }
        if ([string]::IsNullOrEmpty($HomeSsid)) { Write-Fail 'SSID cannot be empty.' }

        $saved = Get-SavedWifiProfile -Ssid $HomeSsid
        $envPw = if ($settings.ContainsKey('WIFI_PASSWORD')) { $settings['WIFI_PASSWORD'] } else { '' }
        $HomePwd = Get-HomePassword -Ssid $HomeSsid -Saved $saved -EnvPassword $envPw

        if ($origSsid) {
            $script:RestoreProfile = if ($origSsid -ceq $HomeSsid) { $saved }
                                     else { Get-SavedWifiProfile -Ssid $origSsid }
        }

        # -- 4. Scan for and select Chromecast hotspot ---------------------
        Select-ChromecastSsid

        # -- 5. Connect to Chromecast hotspot (temporary open profile) -----
        Connect-ChromecastHotspot -Ssid $script:CcSsid
        Start-Sleep -Seconds 3

        # -- 6. Fetch eureka_info and extract RSA public key ---------------
        $eureka    = Get-EurekaInfo
        $publicKey = $eureka.public_key
        if ([string]::IsNullOrEmpty($publicKey)) {
            Write-Fail 'Could not extract public_key from eureka_info.'
        }
        Write-Ok 'RSA public key extracted.'

        # -- 7. Encrypt home WiFi password with device public key ----------
        Write-Log 'Encrypting WiFi password...'
        $encPasswd = Protect-WifiPassword -PublicKeyB64 $publicKey -Password $HomePwd
        if ([string]::IsNullOrEmpty($encPasswd)) { Write-Fail 'Encryption produced empty result.' }
        Write-Ok 'Password encrypted.'

        # -- 8. Push config to Chromecast and commit -----------------------
        Set-ChromecastWifi -Ssid $HomeSsid -EncPasswd $encPasswd

        # -- 9. Remove hotspot profile, reconnect PC to its own network ----
        Restore-Wifi
        Start-Sleep -Seconds 5

        # -- 10. Verify Chromecast joined home network ----------------------
        Confirm-ChromecastOnline

        Write-Log "Done. Chromecast '$($script:CcSsid)' has been configured for '$HomeSsid'."

    } catch {
        Write-Host "`n[!] $($_.Exception.Message)" -ForegroundColor Red
        if (-not $_.Exception.Data.Contains('Expected')) {
            Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
        }
    } finally {
        # Always put the PC back on its own network and scrub temp files
        Restore-Wifi
        if (Test-Path $WorkDir) {
            Remove-Item -Recurse -Force $WorkDir -ErrorAction SilentlyContinue
        }
        Stop-Log
        if ($Relaunched) { $null = Read-Host "`nPress Enter to close this window" }
    }
}

Main
