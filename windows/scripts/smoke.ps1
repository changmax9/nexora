# End-to-end Windows installer, isolated Mihomo, and WinINet proxy smoke test.
# Modifies HKCU WinINet proxy settings temporarily; requires a disposable GitHub Windows runner.
$ErrorActionPreference = 'Stop'

if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_OS -ne 'Windows') {
    throw 'Run the desktop smoke test on a disposable GitHub Windows runner.'
}

$internetSettingsPath = 'Software\Microsoft\Windows\CurrentVersion\Internet Settings'

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class SmokeWinInet {
    private const int INTERNET_OPTION_SETTINGS_CHANGED = 39;
    private const int INTERNET_OPTION_REFRESH = 37;

    [DllImport("wininet.dll", SetLastError = true)]
    private static extern bool InternetSetOption(IntPtr hInternet, int dwOption, IntPtr lpBuffer, int dwBufferLength);

    public static void NotifyChanged() {
        InternetSetOption(IntPtr.Zero, INTERNET_OPTION_SETTINGS_CHANGED, IntPtr.Zero, 0);
        InternetSetOption(IntPtr.Zero, INTERNET_OPTION_REFRESH, IntPtr.Zero, 0);
    }
}
'@

function Get-ProxyState {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($internetSettingsPath, $false)
    if ($null -eq $key) {
        throw "Could not open HKCU\$internetSettingsPath."
    }
    try {
        return [ordered]@{
            ProxyEnable   = $key.GetValue('ProxyEnable', $null)
            ProxyServer   = $key.GetValue('ProxyServer', $null)
            ProxyOverride = $key.GetValue('ProxyOverride', $null)
            AutoConfigURL = $key.GetValue('AutoConfigURL', $null)
        }
    } finally {
        $key.Dispose()
    }
}

function Get-ProxySnapshotJson {
    $state = Get-ProxyState
    $normalized = [ordered]@{
        ProxyEnable   = if ($null -eq $state.ProxyEnable) { 0 } else { [int]$state.ProxyEnable }
        ProxyServer   = $state.ProxyServer
        ProxyOverride = $state.ProxyOverride
        AutoConfigURL = $state.AutoConfigURL
    }
    return ($normalized | ConvertTo-Json -Compress)
}

function Restore-ProxyState {
    param([Parameter(Mandatory = $true)]$State)
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($internetSettingsPath, $true)
    if ($null -eq $key) { return }
    try {
        foreach ($name in @('ProxyEnable', 'ProxyServer', 'ProxyOverride', 'AutoConfigURL')) {
            $value = $State[$name]
            if ($null -eq $value) {
                $key.DeleteValue($name, $false)
            } elseif ($name -eq 'ProxyEnable') {
                $key.SetValue($name, [int]$value, [Microsoft.Win32.RegistryValueKind]::DWord)
            } else {
                $key.SetValue($name, [string]$value, [Microsoft.Win32.RegistryValueKind]::String)
            }
        }
    } finally {
        $key.Dispose()
    }
    [SmokeWinInet]::NotifyChanged()
}

$installers = @(Get-ChildItem -File 'src-tauri/target/release/bundle/nsis/*-setup.exe')
if ($installers.Count -ne 1) {
    throw "Expected one NSIS installer, found $($installers.Count)."
}
$installer = $installers[0]

$smokeId = [guid]::NewGuid().ToString('N').Substring(0, 8)
$smokeRoot = Join-Path $env:RUNNER_TEMP "NexoraSmoke-$smokeId"
$install = Join-Path $smokeRoot 'App'
$webviewData = Join-Path $smokeRoot 'WebView2'
$mihomoIsolated = Join-Path $smokeRoot 'IsolatedMihomo'

if ($install.Contains('"')) {
    throw "Install path must not contain quotes: $install"
}

$beforeState = Get-ProxyState
$beforeJson = Get-ProxySnapshotJson
$proc = $null
$mainSucceeded = $false

try {
    New-Item -ItemType Directory -Force -Path $smokeRoot, $webviewData, $mihomoIsolated | Out-Null

    # NSIS installMode=both requires /CURRENTUSER for silent per-user install; /D= must be the final unquoted argument.
    $installExit = (Start-Process -Wait -PassThru $installer.FullName -ArgumentList "/S /CURRENTUSER /D=$install").ExitCode
    if ($installExit -ne 0) {
        throw "Installer exited with code $installExit."
    }

    $exes = @(Get-ChildItem -File "$install/*.exe" | Where-Object { $_.Name -notmatch 'uninstall' })
    if ($exes.Count -ne 1) {
        throw "Expected one installed application executable in $install, found $($exes.Count)."
    }
    $exe = $exes[0]

    # Verify NSIS packaged every pinned binary, Geo database, and license file intact.
    $installedRuntime = Join-Path $install 'runtime'
    python scripts/runtime.py --verify --dir $installedRuntime --skip-tauri-conf
    if ($LASTEXITCODE -ne 0) {
        throw "Installed runtime verification failed with $LASTEXITCODE."
    }

    # Verify packaged Mihomo + geoip.metadb + geosite.dat offline in an isolated directory.
    Copy-Item (Join-Path $installedRuntime 'geoip.metadb') $mihomoIsolated
    Copy-Item (Join-Path $installedRuntime 'geosite.dat') $mihomoIsolated
    $isolatedConfig = Join-Path $mihomoIsolated 'config.yaml'
    @(
        'mixed-port: 0'
        'mode: rule'
        'geox-url:'
        '  mmdb: http://127.0.0.1:1/disabled-mmdb'
        '  geosite: http://127.0.0.1:1/disabled-geosite'
        '  geoip: http://127.0.0.1:1/disabled-geoip'
        '  asn: http://127.0.0.1:1/disabled-asn'
        'rules:'
        '  - GEOSITE,private,DIRECT'
        '  - GEOIP,PRIVATE,DIRECT'
        '  - GEOIP,CN,DIRECT'
        '  - MATCH,DIRECT'
    ) | Set-Content -Path $isolatedConfig -Encoding UTF8

    & (Join-Path $installedRuntime 'mihomo.exe') -t -d $mihomoIsolated -f $isolatedConfig
    if ($LASTEXITCODE -ne 0) {
        throw "Isolated Mihomo Geo config check failed with $LASTEXITCODE."
    }

    $env:WEBVIEW2_USER_DATA_FOLDER = $webviewData
    $env:WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS = '--remote-debugging-port=19222 --remote-debugging-address=127.0.0.1'
    $env:NEXORA_SMOKE_PROXY_BEFORE = $beforeJson
    $proc = Start-Process -PassThru $exe.FullName

    node scripts/smoke.mjs
    if ($LASTEXITCODE -ne 0) {
        throw "Desktop smoke script failed with $LASTEXITCODE."
    }

    if (-not $proc.WaitForExit(15000)) {
        throw 'Installed app did not exit cleanly within 15s after quit.'
    }
    if ($proc.ExitCode -ne 0) {
        throw "Installed app exited with non-zero code $($proc.ExitCode)."
    }

    $afterJson = Get-ProxySnapshotJson
    if ($afterJson -cne $beforeJson) {
        throw "WinINet settings were not restored. Before: $beforeJson After: $afterJson"
    }

    $strayMihomo = @(Get-Process -Name mihomo -ErrorAction SilentlyContinue)
    if ($strayMihomo.Count -gt 0) {
        throw "Found $($strayMihomo.Count) lingering mihomo process(es) after quit."
    }

    $mainSucceeded = $true
    Write-Host 'Installer verification, offline Geo check, active WinINet test, clean quit, and WinINet restoration passed.'
} finally {
    if ($null -ne $proc -and -not $proc.HasExited) {
        try { $proc.Kill($true) } catch { try { $proc.Kill() } catch {} }
        $proc.WaitForExit(5000) | Out-Null
    }

    foreach ($p in @(Get-Process -Name mihomo -ErrorAction SilentlyContinue)) {
        try { $p.Kill() } catch {}
    }

    $finalJson = Get-ProxySnapshotJson
    if ($finalJson -cne $beforeJson) {
        Write-Warning "Restoring WinINet proxy settings after smoke failure (was: $finalJson)."
        Restore-ProxyState -State $beforeState
        if ($mainSucceeded) {
            throw 'WinINet proxy settings drifted during cleanup.'
        }
    }

    $uninstaller = Get-ChildItem -File "$install/*uninstall*.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $uninstaller) {
        Start-Process -Wait $uninstaller.FullName -ArgumentList '/S /CURRENTUSER' -ErrorAction SilentlyContinue | Out-Null
    }
    if (Test-Path $smokeRoot) {
        Remove-Item -Recurse -Force $smokeRoot -ErrorAction SilentlyContinue
    }
}
