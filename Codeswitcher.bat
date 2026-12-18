@echo off
setlocal
set "SWITCHER_PATH=%~f0"
set "SWITCHER_ARG=%~1"
start "" conhost.exe --headless powershell.exe -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -Command "$t=[IO.File]::ReadAllText($env:SWITCHER_PATH,[Text.Encoding]::UTF8);$m='#PS'+'START';Invoke-Expression $t.Substring($t.IndexOf($m))"
exit /b
#PSSTART
$ErrorActionPreference = "Stop"

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Security
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Web

# --- Paths ---
$CodexDir       = Join-Path $env:USERPROFILE ".codex"
$AuthFile       = Join-Path $CodexDir "auth.json"
$ConfigFile     = Join-Path $CodexDir "config.toml"
$SessionsDir    = Join-Path $CodexDir "sessions"
$StoreDir       = Join-Path $env:USERPROFILE ".codex-switcher"
$StateFile      = Join-Path $StoreDir "state.json"
$UsageCacheFile = Join-Path $StoreDir "usage-cache.json"
$PidFile        = Join-Path $StoreDir "switcher.pid"
$StartupLnk     = Join-Path ([Environment]::GetFolderPath("Startup")) "CodexSwitcher.lnk"
$ConhostExe     = Join-Path $env:SystemRoot "System32\conhost.exe"
$IsBgLaunch     = ($env:SWITCHER_ARG -eq "--background")

if (-not (Test-Path $StoreDir)) { New-Item -ItemType Directory -Path $StoreDir -Force | Out-Null }

# --- Single-Instance Guard ---
if (Test-Path $PidFile) {
    try {
        $oldPid = [int](Get-Content $PidFile -Raw).Trim()
        if ($oldPid -ne $PID) {
            $oldProc = Get-Process -Id $oldPid -ErrorAction SilentlyContinue
            if ($oldProc -and $oldProc.ProcessName -match 'powershell|pwsh') {
                if ($IsBgLaunch) { exit 0 }
                Stop-Process -Id $oldPid -Force -ErrorAction SilentlyContinue
                Start-Sleep -Milliseconds 250
            }
        }
    } catch { }
}
[System.IO.File]::WriteAllText($PidFile, [string]$PID, (New-Object System.Text.UTF8Encoding $false))

# --- Win32 Window Tracker ---
$win32Code = @"
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

public static class CodexWinTracker {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X; public int Y; }
    public class WinInfo {
        public bool Found; public IntPtr Hwnd; public int Pid; public string ProcName;
        public RECT Rect; public bool Minimized; public bool IsForeground; public bool Uncovered; public IntPtr PrevHwnd;
    }
    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")] private static extern bool IsWindow(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(POINT pt);
    [DllImport("user32.dll")] private static extern IntPtr GetAncestor(IntPtr hwnd, uint gaFlags);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
    [DllImport("user32.dll")] private static extern IntPtr GetWindow(IntPtr hWnd, uint uCmd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

    private static IntPtr _cachedHwnd = IntPtr.Zero;
    private static int _cachedPid = 0;
    private static string _cachedProcName = "";
    private static DateTime _lastScan = DateTime.MinValue;
    private static readonly HashSet<string> _ignored = new HashSet<string>(StringComparer.OrdinalIgnoreCase) {
        "chrome","msedge","firefox","brave","opera","vivaldi","explorer","notepad","code","windowsterminal","powershell","pwsh","cmd","conhost"
    };

    private static string GetTitle(IntPtr hWnd) {
        StringBuilder sb = new StringBuilder(256);
        GetWindowText(hWnd, sb, sb.Capacity);
        return sb.ToString().Trim();
    }

    private static bool IsValidTarget(IntPtr hWnd) {
        if (hWnd == IntPtr.Zero || !IsWindow(hWnd) || !IsWindowVisible(hWnd)) return false;
        if (IsIconic(hWnd)) return true;
        RECT r;
        return GetWindowRect(hWnd, out r) && (r.Right - r.Left) >= 240 && (r.Bottom - r.Top) >= 180;
    }

    private static IntPtr Scan(uint selfPid) {
        IntPtr best = IntPtr.Zero; int bestScore = 0; long bestArea = 0; int bestPid = 0; string bestProc = "";
        EnumWindows(delegate(IntPtr hWnd, IntPtr lParam) {
            if (!IsWindowVisible(hWnd)) return true;
            uint pid; GetWindowThreadProcessId(hWnd, out pid);
            if (pid == 0 || pid == selfPid) return true;
            string pName = "";
            try { pName = Process.GetProcessById((int)pid).ProcessName; } catch { return true; }
            if (string.IsNullOrEmpty(pName) || _ignored.Contains(pName)) return true;
            string pl = pName.ToLowerInvariant();
            string tl = GetTitle(hWnd).ToLowerInvariant();
            int score = 0;
            if (pl.Contains("codex")) score = 3;
            else if (tl == "codex" || tl.StartsWith("codex ") || tl.StartsWith("codex-") || tl.EndsWith(" - codex") || tl.EndsWith(" | codex")) score = 2;
            else if (pl == "chatgpt") score = 1;
            if (score == 0) return true;
            long area = 0;
            if (!IsIconic(hWnd)) {
                RECT r; if (!GetWindowRect(hWnd, out r)) return true;
                long w = r.Right - r.Left; long h = r.Bottom - r.Top;
                if (w < 240 || h < 180) return true;
                area = w * h;
            }
            if (score > bestScore || (score == bestScore && area > bestArea)) {
                bestScore = score; bestArea = area; best = hWnd; bestPid = (int)pid; bestProc = pName;
            }
            return true;
        }, IntPtr.Zero);
        _cachedPid = bestPid; _cachedProcName = bestProc;
        return best;
    }

    private static bool HitIsTarget(int x, int y, IntPtr target, IntPtr overlay, IntPtr popup) {
        POINT pt = new POINT(); pt.X = x; pt.Y = y;
        IntPtr hit = WindowFromPoint(pt);
        if (hit == IntPtr.Zero) return false;
        IntPtr root = GetAncestor(hit, 2);
        return (root == target || (overlay != IntPtr.Zero && root == overlay) || (popup != IntPtr.Zero && root == popup));
    }

    public static WinInfo Poll(uint selfPid, IntPtr overlayHwnd, IntPtr popupHwnd) {
        WinInfo info = new WinInfo();
        if (!IsValidTarget(_cachedHwnd)) {
            _cachedHwnd = IntPtr.Zero;
            if ((DateTime.UtcNow - _lastScan).TotalMilliseconds >= 450) {
                _lastScan = DateTime.UtcNow;
                _cachedHwnd = Scan(selfPid);
            }
        }
        if (_cachedHwnd == IntPtr.Zero) { info.Found = false; return info; }
        info.Found = true; info.Hwnd = _cachedHwnd; info.Pid = _cachedPid; info.ProcName = _cachedProcName;
        info.Minimized = IsIconic(_cachedHwnd);
        if (info.Minimized) return info;
        RECT r;
        if (!GetWindowRect(_cachedHwnd, out r) || (r.Right - r.Left) < 200) { info.Found = false; _cachedHwnd = IntPtr.Zero; return info; }
        info.Rect = r;
        IntPtr fg = GetForegroundWindow();
        info.IsForeground = (fg == _cachedHwnd || (overlayHwnd != IntPtr.Zero && fg == overlayHwnd) || (popupHwnd != IntPtr.Zero && fg == popupHwnd));
        if (info.IsForeground) info.Uncovered = true;
        else info.Uncovered = HitIsTarget(r.Left + 50, r.Bottom - 24, _cachedHwnd, overlayHwnd, popupHwnd) ||
                              HitIsTarget(r.Left + 140, r.Bottom - 24, _cachedHwnd, overlayHwnd, popupHwnd) ||
                              HitIsTarget(r.Left + 60, r.Top + 60, _cachedHwnd, overlayHwnd, popupHwnd);
        info.PrevHwnd = GetWindow(_cachedHwnd, 3);
        return info;
    }

    public static string GetTrackedProcName() { return _cachedProcName; }
    public static void ResetCache() { _cachedHwnd = IntPtr.Zero; _cachedPid = 0; _lastScan = DateTime.MinValue; }
}
"@
Add-Type -TypeDefinition $win32Code -Language CSharp

# --- Helpers ---
function Get-Brush([string]$Hex) { return (New-Object System.Windows.Media.BrushConverter).ConvertFromString($Hex) }
function Get-Utf8NoBom { return New-Object System.Text.UTF8Encoding $false }
function Flush-UI { [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Render) }

function Get-AppState {
    $state = @{ active = ""; offsetX = 12.0; offsetY = 2.0; autoStartInit = $false; lastExe = "" }
    if (Test-Path $StateFile) {
        try {
            $obj = Get-Content $StateFile -Raw | ConvertFrom-Json
            foreach ($k in @("active","lastExe")) { if ($obj.PSObject.Properties[$k] -and $null -ne $obj.$k) { $state[$k] = [string]$obj.$k } }
            foreach ($k in @("offsetX","offsetY")) { if ($obj.PSObject.Properties[$k] -and $null -ne $obj.$k) { $state[$k] = [double]$obj.$k } }
            if ($obj.PSObject.Properties["autoStartInit"] -and $null -ne $obj.autoStartInit) { $state.autoStartInit = [bool]$obj.autoStartInit }
        } catch { }
    }
    return $state
}

function Save-AppState($State) {
    $script:OffsetX = [double]$State.offsetX; $script:OffsetY = [double]$State.offsetY
    [System.IO.File]::WriteAllText($StateFile, ($State | ConvertTo-Json -Compress), (Get-Utf8NoBom))
}

function Get-SavedActiveName { return (Get-AppState).active }
function Set-SavedActiveName([string]$Name) { $s = Get-AppState; $s.active = $Name; Save-AppState $s }
function Is-AutoStartEnabled { return (Test-Path $StartupLnk) }

function New-HeadlessShortcut([string]$LnkPath, [string]$ExtraArg, [string]$Desc) {
    if (-not $env:SWITCHER_PATH -or -not (Test-Path $env:SWITCHER_PATH)) { throw "Script path not found." }
    $shell = New-Object -ComObject WScript.Shell
    $sc    = $shell.CreateShortcut($LnkPath)
    $sc.TargetPath = $ConhostExe
    $argPart = if ($ExtraArg) { " $ExtraArg" } else { "" }
    $sc.Arguments  = "--headless cmd.exe /c `"`"$($env:SWITCHER_PATH)`"$argPart`""
    $sc.WorkingDirectory = Split-Path -Parent $env:SWITCHER_PATH
    $sc.WindowStyle = 7
    $sc.Description = $Desc
    $sc.Save()
}

function Set-AutoStart([bool]$Enable) {
    if ($Enable) { New-HeadlessShortcut $StartupLnk "--background" "Codex Switcher Background Watcher" }
    elseif (Test-Path $StartupLnk) { Remove-Item $StartupLnk -Force -ErrorAction SilentlyContinue }
}

function Create-DesktopShortcut {
    $lnk = Join-Path ([Environment]::GetFolderPath("Desktop")) "Codex Switcher.lnk"
    New-HeadlessShortcut $lnk "" "Codex Desktop Account Switcher"
    return $lnk
}

function Ensure-FileAuthConfig {
    if (-not (Test-Path $CodexDir)) { New-Item -ItemType Directory -Path $CodexDir -Force | Out-Null }
    $utf8 = Get-Utf8NoBom
    if (-not (Test-Path $ConfigFile)) { [System.IO.File]::WriteAllText($ConfigFile, "cli_auth_credentials_store = `"file`"`r`n", $utf8); return }
    $c = [System.IO.File]::ReadAllText($ConfigFile)
    if ($c -match '(?m)^\s*cli_auth_credentials_store\s*=') {
        $u = [regex]::Replace($c, '(?m)^\s*cli_auth_credentials_store\s*=\s*.*$', 'cli_auth_credentials_store = "file"')
        if ($u -ne $c) { [System.IO.File]::WriteAllText($ConfigFile, $u, $utf8) }
    } else {
        [System.IO.File]::WriteAllText($ConfigFile, "cli_auth_credentials_store = `"file`"`r`n" + $c, $utf8)
    }
}

function Get-BytesHash([byte[]]$Bytes) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash($Bytes)) -replace '-', '') } finally { $sha.Dispose() }
}

function Parse-AuthMeta([byte[]]$Bytes) {
    $meta = @{ Email = ""; Plan = ""; AccountId = ""; AccessToken = ""; RefreshToken = ""; Hash = (Get-BytesHash $Bytes); Valid = $false }
    try {
        $text = [System.Text.Encoding]::UTF8.GetString($Bytes).TrimStart([char]0xFEFF)
        if (-not $text -or -not $text.Trim().StartsWith("{")) { return $meta }
        $obj = $text | ConvertFrom-Json
        $meta.Valid = $true

        $jwt = $null
        if ($obj.PSObject.Properties["tokens"] -and $obj.tokens) {
            if ($obj.tokens.PSObject.Properties["access_token"] -and $obj.tokens.access_token) { $meta.AccessToken = [string]$obj.tokens.access_token }
            if ($obj.tokens.PSObject.Properties["refresh_token"] -and $obj.tokens.refresh_token) { $meta.RefreshToken = [string]$obj.tokens.refresh_token }
            if ($obj.tokens.PSObject.Properties["account_id"] -and $obj.tokens.account_id) { $meta.AccountId = [string]$obj.tokens.account_id }
            if ($obj.tokens.PSObject.Properties["id_token"] -and $obj.tokens.id_token) { $jwt = $obj.tokens.id_token }
            elseif ($meta.AccessToken) { $jwt = $meta.AccessToken }
        } else {
            if ($obj.PSObject.Properties["access_token"] -and $obj.access_token) { $meta.AccessToken = [string]$obj.access_token }
            if ($obj.PSObject.Properties["refresh_token"] -and $obj.refresh_token) { $meta.RefreshToken = [string]$obj.refresh_token }
            if ($obj.PSObject.Properties["id_token"] -and $obj.id_token) { $jwt = $obj.id_token }
        }

        if ($jwt -and ($jwt -is [string]) -and $jwt.Contains(".")) {
            $parts = $jwt.Split(".")
            if ($parts.Length -ge 2) {
                $b64 = $parts[1].Replace('-', '+').Replace('_', '/')
                switch ($b64.Length % 4) { 2 { $b64 += "==" } 3 { $b64 += "=" } }
                $payload = ([System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64))) | ConvertFrom-Json
                if ($payload.PSObject.Properties["email"] -and $payload.email) { $meta.Email = [string]$payload.email }
                elseif ($payload.PSObject.Properties["https://api.openai.com/profile"] -and $payload.'https://api.openai.com/profile'.email) {
                    $meta.Email = [string]$payload.'https://api.openai.com/profile'.email
                }
                if ($payload.PSObject.Properties["https://api.openai.com/auth"] -and $payload.'https://api.openai.com/auth') {
                    $ac = $payload.'https://api.openai.com/auth'
                    if ($ac.PSObject.Properties["chatgpt_plan_type"] -and $ac.chatgpt_plan_type) {
                        $p = [string]$ac.chatgpt_plan_type; $meta.Plan = $p.Substring(0,1).ToUpper() + $p.Substring(1)
                    }
                    if (-not $meta.AccountId -and $ac.PSObject.Properties["chatgpt_account_id"] -and $ac.chatgpt_account_id) {
                        $meta.AccountId = [string]$ac.chatgpt_account_id
                    }
                }
                if (-not $meta.AccountId -and $payload.PSObject.Properties["sub"]) { $meta.AccountId = [string]$payload.sub }
            }
        } elseif ($obj.PSObject.Properties["OPENAI_API_KEY"] -and $obj.OPENAI_API_KEY) {
            $meta.Email = "API Key Account"; $meta.Plan = "API"
        }
    } catch { }
    return $meta
}

function Get-CurrentAuthMeta {
    if (-not (Test-Path $AuthFile)) { return $null }
    try {
        $b = [System.IO.File]::ReadAllBytes($AuthFile)
        if ($b.Length -lt 10) { return $null }
        $m = Parse-AuthMeta $b
        if ($m.Valid) { return $m }
    } catch { }
    return $null
}

function Protect-BytesToProfile([byte[]]$RawBytes, [string]$ProfileName) {
    $enc = [System.Security.Cryptography.ProtectedData]::Protect($RawBytes, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
    [System.IO.File]::WriteAllBytes((Join-Path $StoreDir "$ProfileName.dpapi"), $enc)
}

function Protect-CurrentAuth([string]$ProfileName) {
    if (-not (Test-Path $AuthFile)) { throw "No active Codex login found at $AuthFile." }
    Protect-BytesToProfile ([System.IO.File]::ReadAllBytes($AuthFile)) $ProfileName
}

function Read-ProfileBytes([string]$ProfileName) {
    $src = Join-Path $StoreDir "$ProfileName.dpapi"
    if (-not (Test-Path $src)) { throw "Saved account '$ProfileName' not found." }
    return [System.Security.Cryptography.ProtectedData]::Unprotect(
        [System.IO.File]::ReadAllBytes($src), $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser
    )
}

function Update-ProfileTokens([string]$ProfileName, $NewTok) {
    try {
        $raw = Read-ProfileBytes $ProfileName
        $obj = ([System.Text.Encoding]::UTF8.GetString($raw).TrimStart([char]0xFEFF)) | ConvertFrom-Json
        if ($obj.PSObject.Properties["tokens"] -and $obj.tokens) {
            if ($NewTok.access_token)  { $obj.tokens.access_token  = [string]$NewTok.access_token }
            if ($NewTok.refresh_token) { $obj.tokens.refresh_token = [string]$NewTok.refresh_token }
            if ($NewTok.id_token)      { $obj.tokens.id_token      = [string]$NewTok.id_token }
            if ($obj.PSObject.Properties["last_refresh"]) { $obj.last_refresh = (Get-Date).ToUniversalTime().ToString("o") }
            $bytes = (Get-Utf8NoBom).GetBytes(($obj | ConvertTo-Json -Depth 10 -Compress))
            Protect-BytesToProfile $bytes $ProfileName
        }
    } catch { }
}

function Get-AllProfiles {
    $list = @()
    foreach ($f in (Get-ChildItem -Path $StoreDir -Filter "*.dpapi" -ErrorAction SilentlyContinue | Sort-Object Name)) {
        $name = [System.IO.Path]::GetFileNameWithoutExtension($f.Name)
        $meta = @{ Email=""; Plan=""; AccountId=""; AccessToken=""; RefreshToken=""; Hash=""; Valid=$false }
        try { $meta = Parse-AuthMeta (Read-ProfileBytes $name) } catch { }
        $list += [PSCustomObject]@{
            Name=$name; Email=$meta.Email; Plan=$meta.Plan; AccountId=$meta.AccountId
            AccessToken=$meta.AccessToken; RefreshToken=$meta.RefreshToken; Hash=$meta.Hash
        }
    }
    return $list
}

function Resolve-ActiveProfileName($Profiles, $LiveMeta) {
    if ($LiveMeta) {
        foreach ($p in $Profiles) {
            if ($LiveMeta.Email -and $p.Email -and ($LiveMeta.Email -eq $p.Email)) {
                if (-not $LiveMeta.AccountId -or -not $p.AccountId -or ($LiveMeta.AccountId -eq $p.AccountId)) { return $p.Name }
            }
            if ($LiveMeta.Hash -and ($LiveMeta.Hash -eq $p.Hash)) { return $p.Name }
        }
    }
    $saved = Get-SavedActiveName
    if ($saved -and ($Profiles | Where-Object { $_.Name -eq $saved }) -and $LiveMeta) { return $saved }
    return $null
}

# --- Usage Cache & Formatting ---
function Load-UsageCache {
    $ht = @{}
    if (Test-Path $UsageCacheFile) {
        try {
            $obj = Get-Content $UsageCacheFile -Raw | ConvertFrom-Json
            foreach ($prop in $obj.PSObject.Properties) { $ht[$prop.Name] = $prop.Value }
        } catch { }
    }
    return $ht
}

function Save-UsageCache($Cache) {
    try { [System.IO.File]::WriteAllText($UsageCacheFile, ($Cache | ConvertTo-Json -Depth 8 -Compress), (Get-Utf8NoBom)) } catch { }
}

function Format-ResetTime($ResetAt) {
    if (-not $ResetAt -or [int64]$ResetAt -le 0) { return "" }
    $epoch = New-Object DateTime(1970,1,1,0,0,0,[DateTimeKind]::Utc)
    $diff  = $epoch.AddSeconds([int64]$ResetAt).ToLocalTime() - (Get-Date)
    if ($diff.TotalSeconds -le 30) { return "now" }
    if ($diff.TotalHours -lt 1) { return "$([int][Math]::Ceiling($diff.TotalMinutes))m" }
    if ($diff.TotalHours -lt 24) { return "$([int][Math]::Floor($diff.TotalHours))h $($diff.Minutes)m" }
    return "$([int][Math]::Floor($diff.TotalDays))d $($diff.Hours)h"
}

function Get-QuotaColor([int]$LeftPct) {
    if ($LeftPct -le 0)  { return "#EF4444" }
    if ($LeftPct -lt 20) { return "#F87171" }
    if ($LeftPct -lt 45) { return "#F59E0B" }
    return "#10A37F"
}

function Get-EffectiveWindowLeft($WinObj) {
    if (-not $WinObj -or $null -eq $WinObj.used) { return $null }
    if ($WinObj.resetAt -and [int64]$WinObj.resetAt -gt 0) {
        $epoch = New-Object DateTime(1970,1,1,0,0,0,[DateTimeKind]::Utc)
        if ($epoch.AddSeconds([int64]$WinObj.resetAt) -le [DateTime]::UtcNow) { return 100 }
    }
    $u = [int][Math]::Max(0, [Math]::Min(100, [Math]::Round([double]$WinObj.used)))
    return (100 - $u)
}

# --- Background Async Usage Fetcher ---
$script:UsageBgScript = {
    param($Targets, $SessionsDir)
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    $results = @{}

    function Invoke-WhamGet([string]$AccessToken, [string]$AccountId) {
        $req = [System.Net.HttpWebRequest]::Create("https://chatgpt.com/backend-api/wham/usage")
        $req.Method = "GET"; $req.Timeout = 8000; $req.ReadWriteTimeout = 8000
        $req.Accept = "application/json"; $req.UserAgent = "codex_cli_rs/0.114.0"
        $req.Headers.Add("Authorization", "Bearer $AccessToken")
        if ($AccountId) { $req.Headers.Add("ChatGPT-Account-Id", $AccountId) }
        try {
            $resp = $req.GetResponse()
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream())
            $body = $sr.ReadToEnd(); $sr.Close(); $resp.Close()
            return @{ Ok = $true; Status = 200; Body = $body }
        } catch [System.Net.WebException] {
            $code = 0
            if ($_.Exception.Response) { try { $code = [int]$_.Exception.Response.StatusCode } catch { } }
            return @{ Ok = $false; Status = $code; Err = $_.Exception.Message }
        } catch {
            return @{ Ok = $false; Status = 0; Err = $_.Exception.Message }
        }
    }

    function Invoke-OAuthRefresh([string]$RefreshToken) {
        try {
            $req = [System.Net.HttpWebRequest]::Create("https://auth.openai.com/oauth/token")
            $req.Method = "POST"; $req.Timeout = 8000; $req.ContentType = "application/x-www-form-urlencoded"
            $post = "grant_type=refresh_token&client_id=app_EMoamEEZ73f0CkXaXp7hrann&refresh_token=$([Uri]::EscapeDataString($RefreshToken))"
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($post); $req.ContentLength = $bytes.Length
            $st = $req.GetRequestStream(); $st.Write($bytes, 0, $bytes.Length); $st.Close()
            $resp = $req.GetResponse()
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream())
            $body = $sr.ReadToEnd(); $sr.Close(); $resp.Close()
            return ($body | ConvertFrom-Json)
        } catch { return $null }
    }

    function Read-LocalFallback([string]$SessDir) {
        if (-not (Test-Path $SessDir)) { return $null }
        try {
            $files = Get-ChildItem -Path $SessDir -Filter "rollout-*.jsonl" -Recurse -ErrorAction SilentlyContinue |
                     Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 4
            foreach ($f in $files) {
                $lines = Get-Content -Path $f.FullName -Tail 80 -ErrorAction SilentlyContinue
                for ($i = $lines.Count - 1; $i -ge 0; $i--) {
                    if ($lines[$i] -like '*"rate_limits"*' -and $lines[$i] -notlike '*"rate_limits":null*') {
                        $ev = $lines[$i] | ConvertFrom-Json
                        $rl = if ($ev.payload -and $ev.payload.rate_limits) { $ev.payload.rate_limits } else { $null }
                        if ($rl -and ($rl.primary -or $rl.secondary)) {
                            $nowUnix = [int64](([DateTime]::UtcNow - (New-Object DateTime(1970,1,1,0,0,0,[DateTimeKind]::Utc))).TotalSeconds)
                            $w5 = $null; $w7 = $null
                            foreach ($w in @($rl.primary, $rl.secondary)) {
                                if (-not $w -or $null -eq $w.used_percent) { continue }
                                $mins = if ($w.window_minutes) { [int]$w.window_minutes } else { 0 }
                                $rst  = if ($w.resets_at) { [int64]$w.resets_at } elseif ($w.resets_in_seconds) { $nowUnix + [int64]$w.resets_in_seconds } else { 0 }
                                $obj  = @{ used = [double]$w.used_percent; resetAt = $rst }
                                if ($mins -gt 0 -and $mins -le 1440) { $w5 = $obj }
                                elseif ($mins -gt 1440) { $w7 = $obj }
                                elseif (-not $w5) { $w5 = $obj } else { $w7 = $obj }
                            }
                            if ($w5 -or $w7) { return @{ w5h = $w5; wWeek = $w7 } }
                        }
                    }
                }
            }
        } catch { }
        return $null
    }

    $nowEpoch = [int64](([DateTime]::UtcNow - (New-Object DateTime(1970,1,1,0,0,0,[DateTimeKind]::Utc))).TotalSeconds)

    foreach ($t in $Targets) {
        $entry = @{ ok = $false; w5h = $null; wWeek = $null; blocked = $false; plan = ""; err = ""; fetchedAt = $nowEpoch; refreshed = $null }
        if (-not $t.AccessToken) { $entry.err = "No OAuth token"; $results[$t.Name] = $entry; continue }

        $resp = Invoke-WhamGet $t.AccessToken $t.AccountId
        if (-not $resp.Ok -and $resp.Status -eq 401 -and (-not $t.IsActive) -and $t.RefreshToken) {
            $newTok = Invoke-OAuthRefresh $t.RefreshToken
            if ($newTok -and $newTok.access_token) {
                $entry.refreshed = $newTok
                $resp = Invoke-WhamGet ([string]$newTok.access_token) $t.AccountId
            }
        }

        if ($resp.Ok -and $resp.Body) {
            try {
                $data = $resp.Body | ConvertFrom-Json
                if ($data.PSObject.Properties["plan_type"] -and $data.plan_type) {
                    $pt = [string]$data.plan_type; $entry.plan = $pt.Substring(0,1).ToUpper() + $pt.Substring(1)
                }
                if ($data.PSObject.Properties["rate_limit"] -and $data.rate_limit) {
                    $rl = $data.rate_limit
                    if (($rl.PSObject.Properties["allowed"] -and $rl.allowed -eq $false) -or ($rl.PSObject.Properties["limit_reached"] -and $rl.limit_reached -eq $true)) {
                        $entry.blocked = $true
                    }
                    $wins = @()
                    if ($rl.PSObject.Properties["primary_window"] -and $rl.primary_window) { $wins += $rl.primary_window }
                    if ($rl.PSObject.Properties["secondary_window"] -and $rl.secondary_window) { $wins += $rl.secondary_window }
                    foreach ($w in $wins) {
                        if ($null -eq $w.used_percent) { continue }
                        $sec = if ($w.PSObject.Properties["limit_window_seconds"] -and $w.limit_window_seconds) { [int]$w.limit_window_seconds } else { 0 }
                        $rst = 0
                        if ($w.PSObject.Properties["reset_at"] -and $w.reset_at) { $rst = [int64]$w.reset_at }
                        elseif ($w.PSObject.Properties["reset_after_seconds"] -and $w.reset_after_seconds) { $rst = $nowEpoch + [int64]$w.reset_after_seconds }
                        $wObj = @{ used = [double]$w.used_percent; resetAt = $rst }
                        if ($sec -gt 0 -and $sec -le 86400) { $entry.w5h = $wObj }
                        elseif ($sec -gt 86400) { $entry.wWeek = $wObj }
                        elseif (-not $entry.w5h) { $entry.w5h = $wObj }
                        else { $entry.wWeek = $wObj }
                    }
                    if ($entry.w5h -or $entry.wWeek) { $entry.ok = $true }
                }
            } catch { $entry.err = "Parse error" }
        } else {
            if ($resp.Status -eq 401) { $entry.err = "Token expired" }
            elseif ($resp.Status -eq 429) { $entry.err = "Rate limited" }
            elseif ($resp.Status -gt 0) { $entry.err = "HTTP $($resp.Status)" }
            else { $entry.err = "Offline" }
        }

        if (-not $entry.ok -and $t.IsActive) {
            $fb = Read-LocalFallback $SessionsDir
            if ($fb) { $entry.w5h = $fb.w5h; $entry.wWeek = $fb.wWeek; $entry.ok = $true; $entry.err = "" }
        }
        $results[$t.Name] = $entry
    }
    return $results
}

# --- Process Control ---
function Get-CodexProcesses {
    $tracked = [CodexWinTracker]::GetTrackedProcName()
    return @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.Id -ne $PID -and (($tracked -and $_.ProcessName -eq $tracked) -or $_.ProcessName -match 'codex' -or $_.ProcessName -eq 'ChatGPT')
    })
}

function Stop-CodexDesktop {
    $targets = Get-CodexProcesses
    if ($targets.Count -eq 0) { return }
    foreach ($p in $targets) {
        try {
            if ($p.Path -and (Test-Path $p.Path) -and ($p.Path -notlike "*\WindowsApps\*")) {
                $s = Get-AppState; if ($s.lastExe -ne $p.Path) { $s.lastExe = $p.Path; Save-AppState $s }; break
            }
        } catch { }
    }
    foreach ($p in $targets) { try { if ($p.MainWindowHandle -ne 0) { $p.CloseMainWindow() | Out-Null } } catch { } }
    Start-Sleep -Milliseconds 900
    $rem = Get-CodexProcesses
    if ($rem.Count -gt 0) {
        $rem | Stop-Process -Force -ErrorAction SilentlyContinue
        for ($i = 0; $i -lt 18; $i++) { Start-Sleep -Milliseconds 250; if ((Get-CodexProcesses).Count -eq 0) { break } }
    }
    [CodexWinTracker]::ResetCache()
}

function Start-CodexDesktop {
    try {
        $pkg = Get-AppxPackage -Name "*OpenAI.Codex*" -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($pkg) { Start-Process "explorer.exe" "shell:AppsFolder\$($pkg.PackageFamilyName)!App"; return }
    } catch { }
    try {
        $app = Get-StartApps -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq "Codex" -or $_.AppID -like "*OpenAI.Codex*" } | Select-Object -First 1
        if ($app) { Start-Process "explorer.exe" "shell:AppsFolder\$($app.AppID)"; return }
    } catch { }
    $lastExe = (Get-AppState).lastExe
    if ($lastExe -and (Test-Path $lastExe)) { try { Start-Process $lastExe; return } catch { } }
    try {
        $app2 = Get-StartApps -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq "ChatGPT" -or $_.AppID -like "*OpenAI.ChatGPT*" } | Select-Object -First 1
        if ($app2) { Start-Process "explorer.exe" "shell:AppsFolder\$($app2.AppID)"; return }
    } catch { }
    Start-Process "codex://"
}

function Switch-ToAccount([string]$TargetName) {
    $profiles = Get-AllProfiles; $liveMeta = Get-CurrentAuthMeta; $active = Resolve-ActiveProfileName $profiles $liveMeta
    Stop-CodexDesktop
    Ensure-FileAuthConfig
    if ($active -and (Test-Path $AuthFile) -and (Test-Path (Join-Path $StoreDir "$active.dpapi"))) {
        try { Protect-CurrentAuth $active } catch { }
    }
    $plain = Read-ProfileBytes $TargetName
    $tmp = "$AuthFile.tmp"; $bak = "$AuthFile.bak"; $ok = $false
    for ($i = 0; $i -lt 6; $i++) {
        try {
            [System.IO.File]::WriteAllBytes($tmp, $plain)
            if (Test-Path $AuthFile) { [System.IO.File]::Replace($tmp, $AuthFile, $bak) } else { Move-Item $tmp $AuthFile -Force }
            $ok = $true; break
        } catch { Start-Sleep -Milliseconds 350 }
    }
    if (-not $ok) { throw "Could not update auth.json (file locked). Close Codex manually and try again." }
    Set-SavedActiveName $TargetName
    Start-CodexDesktop
}

function Suggest-Label($Meta) {
    if ($Meta -and $Meta.Email -and $Meta.Email.Contains("@")) {
        $c = ($Meta.Email.Split("@")[0] -replace '[^a-zA-Z0-9_\- ]', '').Trim()
        if ($c) { return $c }
    }
    return "Account $((Get-ChildItem -Path $StoreDir -Filter '*.dpapi' -ErrorAction SilentlyContinue).Count + 1)"
}

# --- Dark Name Dialog ---
function Show-NameDialog([string]$Title, [string]$Prompt, [string]$DefaultValue) {
    [xml]$dlgXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="$Title" Width="390" Height="205" WindowStartupLocation="CenterScreen" ResizeMode="NoResize" Topmost="True"
        Background="#161922" Foreground="#F3F4F6" FontFamily="Segoe UI">
    <Grid Margin="20">
        <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
        <TextBlock Name="PromptText" Grid.Row="0" FontSize="13" Foreground="#D1D5DB" TextWrapping="Wrap" Margin="0,0,0,12"/>
        <TextBox Name="NameBox" Grid.Row="1" Height="36" FontSize="14" Padding="10,6" Background="#0F1117" Foreground="#FFFFFF" BorderBrush="#374151" BorderThickness="1" CaretBrush="#10A37F" VerticalContentAlignment="Center"/>
        <StackPanel Grid.Row="3" Orientation="Horizontal" HorizontalAlignment="Right">
            <Button Name="CancelBtn" Content="Cancel" Width="84" Height="34" Margin="0,0,8,0" Background="#262B36" Foreground="#D1D5DB" BorderThickness="0" Cursor="Hand"/>
            <Button Name="OkBtn" Content="Save" Width="96" Height="34" IsDefault="True" Background="#10A37F" Foreground="#FFFFFF" FontWeight="SemiBold" BorderThickness="0" Cursor="Hand"/>
        </StackPanel>
    </Grid>
</Window>
"@
    $dlg = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $dlgXaml))
    $box = $dlg.FindName("NameBox"); $dlg.FindName("PromptText").Text = $Prompt; $box.Text = $DefaultValue; $box.SelectAll(); $box.Focus() | Out-Null
    $script:dlgRes = $null
    $dlg.FindName("OkBtn").Add_Click({
        $c = ($box.Text -replace '[^a-zA-Z0-9_\- ]', '').Trim()
        if (-not $c) { [System.Windows.MessageBox]::Show("Enter a valid name.", "Invalid Name", "OK", "Warning") | Out-Null; return }
        $script:dlgRes = $c; $dlg.DialogResult = $true; $dlg.Close()
    })
    $dlg.FindName("CancelBtn").Add_Click({ $dlg.DialogResult = $false; $dlg.Close() })
    $dlg.Add_KeyDown({ if ($_.Key -eq "Escape") { $dlg.Close() } })
    if ($dlg.ShowDialog() -eq $true) { return $script:dlgRes }
    return $null
}

# --- 1. Docked Pill Overlay (Bottom-left of Codex) ---
[xml]$overlayXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent" ShowInTaskbar="False"
        ShowActivated="False" ResizeMode="NoResize" SizeToContent="WidthAndHeight" Topmost="False" FontFamily="Segoe UI">
    <Border Name="DockPill" CornerRadius="13" Background="#181A20" BorderBrush="#2E3440" BorderThickness="1"
            Padding="9,4,10,4" Margin="4" Cursor="Hand" ToolTip="Click to manage &amp; switch accounts | Drag to move | Right-click for quick menu">
        <Border.Effect><DropShadowEffect BlurRadius="10" ShadowDepth="2" Opacity="0.55" Color="#000000"/></Border.Effect>
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
            <Ellipse Name="DockDot" Width="7" Height="7" Fill="#10A37F" Margin="0,0,6,0" VerticalAlignment="Center"/>
            <Path Data="M2,5 L12,5 M9,2 L12,5 L9,8 M12,11 L2,11 M5,8 L2,11 L5,14" Stroke="#E5E7EB" StrokeThickness="1.5"
                  StrokeStartLineCap="Round" StrokeEndLineCap="Round" StrokeLineJoin="Round" Width="13" Height="14" Stretch="Uniform" VerticalAlignment="Center" Margin="0,0,6,0"/>
            <TextBlock Name="DockLabel" Text="Switch" FontSize="11.5" FontWeight="SemiBold" Foreground="#F3F4F6" VerticalAlignment="Center" MaxWidth="115" TextTrimming="CharacterEllipsis"/>
            <TextBlock Name="DockQuota" Text="" FontSize="11" Foreground="#9CA3AF" VerticalAlignment="Center" Margin="6,0,0,0"/>
        </StackPanel>
    </Border>
</Window>
"@

$overlayWin = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $overlayXaml))
$dockPill   = $overlayWin.FindName("DockPill")
$dockDot    = $overlayWin.FindName("DockDot")
$dockLabel  = $overlayWin.FindName("DockLabel")
$dockQuota  = $overlayWin.FindName("DockQuota")

# --- 2. All-in-One Docked Control Popup ---
[xml]$popupXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent" ShowInTaskbar="False"
        ResizeMode="NoResize" Topmost="True" Width="368" SizeToContent="Height" FontFamily="Segoe UI">
    <Window.Resources>
        <Style TargetType="Button" x:Key="MiniBtn">
            <Setter Property="Cursor" Value="Hand"/><Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Padding" Value="8,4"/><Setter Property="FontSize" Value="11"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border Background="{TemplateBinding Background}" CornerRadius="6" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True"><Setter Property="Opacity" Value="0.85"/></Trigger>
                            <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.45"/></Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>
    <Border CornerRadius="12" Background="#14171F" BorderBrush="#2F3542" BorderThickness="1" Margin="6" Padding="10">
        <Border.Effect><DropShadowEffect BlurRadius="18" ShadowDepth="4" Opacity="0.7" Color="#000000"/></Border.Effect>
        <StackPanel>
            <!-- Header -->
            <Grid Margin="4,2,2,8">
                <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                    <TextBlock Text="Codex Switcher" FontSize="13.5" FontWeight="Bold" Foreground="#FFFFFF" VerticalAlignment="Center"/>
                    <TextBlock Name="PopupCount" Text="" FontSize="11" Foreground="#9CA3AF" VerticalAlignment="Center" Margin="8,1,0,0"/>
                </StackPanel>
                <Button Name="PopupRefreshBtn" Content="Refresh" Style="{StaticResource MiniBtn}" HorizontalAlignment="Right"
                        Background="#232836" Foreground="#D1D5DB"/>
            </Grid>

            <!-- Smart Banner (Unsaved Login / Watching for Sign-In) -->
            <Border Name="PopupBannerBox" CornerRadius="8" Padding="10,8" Margin="2,0,2,8"
                    Background="#132A24" BorderBrush="#10A37F" BorderThickness="1" Visibility="Collapsed">
                <Grid>
                    <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                    <StackPanel Grid.Column="0" Margin="0,0,8,0" VerticalAlignment="Center">
                        <TextBlock Name="PopupBannerTitle" FontSize="12" FontWeight="SemiBold" Foreground="#FFFFFF" TextWrapping="Wrap"/>
                        <TextBlock Name="PopupBannerDesc" FontSize="11" Foreground="#A7F3D0" TextWrapping="Wrap" Margin="0,2,0,0"/>
                    </StackPanel>
                    <Button Name="PopupBannerBtn" Grid.Column="1" Style="{StaticResource MiniBtn}" VerticalAlignment="Center"
                            Background="#10A37F" Foreground="#FFFFFF" FontWeight="SemiBold" Padding="10,6"/>
                </Grid>
            </Border>

            <!-- Accounts List -->
            <ScrollViewer MaxHeight="330" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <StackPanel Name="PopupListPanel"/>
            </ScrollViewer>

            <!-- Primary Action -->
            <Button Name="PopupAddBtn" Content="+ Add Account" Style="{StaticResource MiniBtn}" Height="34" Margin="2,8,2,8"
                    Background="#10A37F" Foreground="#FFFFFF" FontSize="12.5" FontWeight="SemiBold"/>

            <!-- Compact Tools Row -->
            <Border Height="1" Background="#232836" Margin="2,0,2,8"/>
            <Grid Margin="2,0,2,4">
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <Button Name="PopupAutoBtn" Grid.Column="0" Content="Auto: ON" Style="{StaticResource MiniBtn}" HorizontalAlignment="Stretch"
                        Margin="0,0,5,0" Background="#132A24" Foreground="#6EE7B7" ToolTip="Auto-start silently with Windows"/>
                <Button Name="PopupShortcutBtn" Grid.Column="1" Content="Shortcut" Style="{StaticResource MiniBtn}"
                        Margin="0,0,5,0" Background="#1E2330" Foreground="#D1D5DB" ToolTip="Create headless Desktop shortcut"/>
                <Button Name="PopupResetBtn" Grid.Column="2" Content="Reset Pos" Style="{StaticResource MiniBtn}"
                        Margin="0,0,5,0" Background="#1E2330" Foreground="#D1D5DB" ToolTip="Snap bottom bar back to default position"/>
                <Button Name="PopupExitBtn" Grid.Column="3" Content="Exit" Style="{StaticResource MiniBtn}"
                        Background="#2A1F24" Foreground="#F87171" ToolTip="Quit Codex Switcher completely"/>
            </Grid>

            <!-- Status Line -->
            <TextBlock Name="PopupStatus" Text="Drag the bottom pill to reposition." FontSize="10.5" Foreground="#6B7280"
                       Margin="4,2,4,0" TextTrimming="CharacterEllipsis"/>
        </StackPanel>
    </Border>
</Window>
"@

$popupWin         = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $popupXaml))
$popupCount       = $popupWin.FindName("PopupCount")
$popupRefreshBtn  = $popupWin.FindName("PopupRefreshBtn")
$popupBannerBox   = $popupWin.FindName("PopupBannerBox")
$popupBannerTitle = $popupWin.FindName("PopupBannerTitle")
$popupBannerDesc  = $popupWin.FindName("PopupBannerDesc")
$popupBannerBtn   = $popupWin.FindName("PopupBannerBtn")
$popupListPanel   = $popupWin.FindName("PopupListPanel")
$popupAddBtn      = $popupWin.FindName("PopupAddBtn")
$popupAutoBtn     = $popupWin.FindName("PopupAutoBtn")
$popupShortcutBtn = $popupWin.FindName("PopupShortcutBtn")
$popupResetBtn    = $popupWin.FindName("PopupResetBtn")
$popupExitBtn     = $popupWin.FindName("PopupExitBtn")
$popupStatus      = $popupWin.FindName("PopupStatus")
$miniBtnStyle     = $popupWin.FindResource("MiniBtn")

# --- Runtime State ---
$initState                 = Get-AppState
$script:OffsetX            = [double]$initState.offsetX
$script:OffsetY            = [double]$initState.offsetY
$script:UsageCache         = Load-UsageCache
$script:UsagePS            = $null
$script:UsageHandle        = $null
$script:LastUsageFetch     = [DateTime]::MinValue
$script:WatchingForLogin   = $false
$script:BannerMode         = "none"
$script:LiveAuthMeta       = $null
$script:DialogOpen         = $false
$script:IsDragging         = $false
$script:DidDrag            = $false
$script:DragStartPt        = $null
$script:WinStartLeft       = 0.0
$script:WinStartTop        = 0.0
$script:LastCodexDipLeft   = 0.0
$script:LastCodexDipBottom = 0.0
$script:OverlayShownOnce   = $false
$script:LastPopupHide      = [DateTime]::MinValue
$script:DpiScaleX          = 1.0
$script:DpiScaleY          = 1.0
$script:OverlayHwnd        = [IntPtr]::Zero
$script:PopupHwnd          = [IntPtr]::Zero
$script:CachedProfiles     = @()
$script:CachedActive       = $null

# --- Tray Icon ---
function New-GreenTrayIcon {
    $bmp = New-Object System.Drawing.Bitmap 32, 32
    $g   = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear([System.Drawing.Color]::Transparent)
    $b = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(16, 163, 127))
    $g.FillEllipse($b, 1, 1, 30, 30)
    $f = New-Object System.Drawing.Font ("Segoe UI", 17, [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
    $sf = New-Object System.Drawing.StringFormat; $sf.Alignment = [System.Drawing.StringAlignment]::Center; $sf.LineAlignment = [System.Drawing.StringAlignment]::Center
    $g.DrawString("C", $f, [System.Drawing.Brushes]::White, (New-Object System.Drawing.RectangleF 0, 1, 32, 31), $sf)
    $g.Dispose(); $b.Dispose(); $f.Dispose()
    return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

$trayIcon = New-Object System.Windows.Forms.NotifyIcon
$trayIcon.Icon = New-GreenTrayIcon; $trayIcon.Text = "Codex Switcher (Docked to Codex)"; $trayIcon.Visible = $true
$trayMenu = New-Object System.Windows.Forms.ContextMenuStrip
$trayIcon.ContextMenuStrip = $trayMenu

function Shutdown-App {
    foreach ($t in @($watchTimer, $trackTimer, $usagePollTimer, $autoUsageTimer)) { try { $t.Stop() } catch { } }
    try { if ($script:UsagePS) { $script:UsagePS.Dispose() } } catch { }
    try { $popupWin.Close() } catch { }
    try { $overlayWin.Close() } catch { }
    try { $trayIcon.Visible = $false; $trayIcon.Dispose() } catch { }
    try { Remove-Item $PidFile -Force -ErrorAction SilentlyContinue } catch { }
    [System.Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown()
}

$trayIcon.Add_DoubleClick({
    if ($overlayWin.IsVisible) { Open-QuickPopup }
    else { try { Start-CodexDesktop } catch { } }
})

# --- Status & Helper UI ---
function Set-Status([string]$Msg, [string]$ColorHex = "#9CA3AF") {
    $popupStatus.Text = $Msg; $popupStatus.Foreground = Get-Brush $ColorHex; Flush-UI
}

function Update-AutoStartButton {
    if (Is-AutoStartEnabled) { $popupAutoBtn.Content = "Auto: ON";  $popupAutoBtn.Background = Get-Brush "#132A24"; $popupAutoBtn.Foreground = Get-Brush "#6EE7B7" }
    else                     { $popupAutoBtn.Content = "Auto: OFF"; $popupAutoBtn.Background = Get-Brush "#1E2330"; $popupAutoBtn.Foreground = Get-Brush "#9CA3AF" }
}

function New-LimitBar([string]$Label, $WinObj) {
    $left = Get-EffectiveWindowLeft $WinObj
    $rst  = Format-ResetTime $WinObj.resetAt

    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Margin = New-Object System.Windows.Thickness(0, 4, 0, 0)

    $row = New-Object System.Windows.Controls.Grid
    $c0 = New-Object System.Windows.Controls.ColumnDefinition; $c0.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
    $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = [System.Windows.GridLength]::Auto
    $row.ColumnDefinitions.Add($c0); $row.ColumnDefinitions.Add($c1)

    $lTxt = New-Object System.Windows.Controls.TextBlock
    $lTxt.Text = if ($null -ne $left) { "$Label  $left% left" } else { "$Label  --" }
    $lTxt.FontSize = 10.5; $lTxt.FontWeight = [System.Windows.FontWeights]::SemiBold
    $lTxt.Foreground = if ($null -ne $left) { Get-Brush (Get-QuotaColor $left) } else { Get-Brush "#6B7280" }
    [System.Windows.Controls.Grid]::SetColumn($lTxt, 0); $row.Children.Add($lTxt) | Out-Null

    if ($rst) {
        $rTxt = New-Object System.Windows.Controls.TextBlock
        $rTxt.Text = "resets $rst"; $rTxt.FontSize = 10; $rTxt.Foreground = Get-Brush "#9CA3AF"
        [System.Windows.Controls.Grid]::SetColumn($rTxt, 1); $row.Children.Add($rTxt) | Out-Null
    }
    $sp.Children.Add($row) | Out-Null

    $track = New-Object System.Windows.Controls.Border
    $track.Height = 4; $track.CornerRadius = New-Object System.Windows.CornerRadius(2)
    $track.Background = Get-Brush "#262B36"; $track.Margin = New-Object System.Windows.Thickness(0, 3, 0, 0)

    if ($null -ne $left) {
        $bg = New-Object System.Windows.Controls.Grid
        $g0 = New-Object System.Windows.Controls.ColumnDefinition; $g0.Width = New-Object System.Windows.GridLength([Math]::Max(0.01, $left), [System.Windows.GridUnitType]::Star)
        $g1 = New-Object System.Windows.Controls.ColumnDefinition; $g1.Width = New-Object System.Windows.GridLength([Math]::Max(0.01, (100 - $left)), [System.Windows.GridUnitType]::Star)
        $bg.ColumnDefinitions.Add($g0); $bg.ColumnDefinitions.Add($g1)
        if ($left -gt 0) {
            $fill = New-Object System.Windows.Controls.Border
            $fill.Background = Get-Brush (Get-QuotaColor $left); $fill.CornerRadius = New-Object System.Windows.CornerRadius(2)
            [System.Windows.Controls.Grid]::SetColumn($fill, 0); $bg.Children.Add($fill) | Out-Null
        }
        $track.Child = $bg
    }
    $sp.Children.Add($track) | Out-Null
    return $sp
}

function Build-UsageStrip($Usage) {
    $wrap = New-Object System.Windows.Controls.StackPanel
    $wrap.Margin = New-Object System.Windows.Thickness(0, 4, 0, 0)

    if ($Usage -and $Usage.ok -and ($Usage.w5h -or $Usage.wWeek)) {
        $grid = New-Object System.Windows.Controls.Grid
        if ($Usage.w5h -and $Usage.wWeek) {
            $c0 = New-Object System.Windows.Controls.ColumnDefinition; $c0.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
            $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = New-Object System.Windows.GridLength(10)
            $c2 = New-Object System.Windows.Controls.ColumnDefinition; $c2.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
            $grid.ColumnDefinitions.Add($c0); $grid.ColumnDefinitions.Add($c1); $grid.ColumnDefinitions.Add($c2)
            $b5 = New-LimitBar "5h" $Usage.w5h; [System.Windows.Controls.Grid]::SetColumn($b5, 0); $grid.Children.Add($b5) | Out-Null
            $bw = New-LimitBar "Week" $Usage.wWeek; [System.Windows.Controls.Grid]::SetColumn($bw, 2); $grid.Children.Add($bw) | Out-Null
        } elseif ($Usage.w5h) { $grid.Children.Add((New-LimitBar "5h" $Usage.w5h)) | Out-Null }
        else { $grid.Children.Add((New-LimitBar "Week" $Usage.wWeek)) | Out-Null }
        $wrap.Children.Add($grid) | Out-Null
    } else {
        $msg = if ($script:UsageHandle) { "Checking 5h & weekly limits..." }
               elseif ($Usage -and $Usage.err) { "Limits: $($Usage.err)" }
               else { "Limits: click Refresh to check" }
        $t = New-Object System.Windows.Controls.TextBlock
        $t.Text = $msg; $t.FontSize = 10.5; $t.Foreground = Get-Brush "#6B7280"
        $wrap.Children.Add($t) | Out-Null
    }
    return $wrap
}

# --- Async Usage Refresh ---
function Start-UsageRefreshAsync([bool]$Manual = $false) {
    if ($script:UsageHandle) { return }
    $profiles = Get-AllProfiles
    if ($profiles.Count -eq 0) { return }
    $liveMeta = Get-CurrentAuthMeta
    $active   = Resolve-ActiveProfileName $profiles $liveMeta

    $targets = @()
    foreach ($p in $profiles) {
        $isAct = ($p.Name -eq $active)
        $tok = if ($isAct -and $liveMeta -and $liveMeta.AccessToken) { $liveMeta.AccessToken } else { $p.AccessToken }
        $ref = if ($isAct -and $liveMeta -and $liveMeta.RefreshToken) { $liveMeta.RefreshToken } else { $p.RefreshToken }
        $aid = if ($isAct -and $liveMeta -and $liveMeta.AccountId) { $liveMeta.AccountId } else { $p.AccountId }
        $targets += [PSCustomObject]@{ Name = $p.Name; AccessToken = $tok; RefreshToken = $ref; AccountId = $aid; IsActive = $isAct }
    }

    $popupRefreshBtn.IsEnabled = $false; $popupRefreshBtn.Content = "Checking..."
    if ($Manual) { Set-Status "Fetching live 5h & weekly limits..." "#60A5FA" }

    $ps = [PowerShell]::Create()
    [void]$ps.AddScript($script:UsageBgScript).AddArgument($targets).AddArgument($SessionsDir)
    $script:UsagePS     = $ps
    $script:UsageHandle = $ps.BeginInvoke()
    $usagePollTimer.Start()
}

$usagePollTimer = New-Object System.Windows.Threading.DispatcherTimer
$usagePollTimer.Interval = [TimeSpan]::FromMilliseconds(250)
$usagePollTimer.Add_Tick({
    if (-not $script:UsageHandle) { $usagePollTimer.Stop(); return }
    if (-not $script:UsageHandle.IsCompleted) { return }

    $usagePollTimer.Stop()
    try {
        $out = $script:UsagePS.EndInvoke($script:UsageHandle)
        if ($out -and $out.Count -gt 0 -and $out[0]) {
            $res = $out[0]
            foreach ($name in $res.Keys) {
                $r = $res[$name]
                if ($r.refreshed) { Update-ProfileTokens $name $r.refreshed }
                $clean = [PSCustomObject]@{
                    ok = $r.ok; w5h = $r.w5h; wWeek = $r.wWeek; blocked = $r.blocked
                    plan = $r.plan; err = $r.err; fetchedAt = $r.fetchedAt
                }
                if ($clean.ok -or (-not $script:UsageCache.ContainsKey($name)) -or (-not $script:UsageCache[$name].ok)) {
                    $script:UsageCache[$name] = $clean
                }
            }
            Save-UsageCache $script:UsageCache
        }
        $script:LastUsageFetch = [DateTime]::UtcNow
        Set-Status "Limits updated at $(Get-Date -Format 'HH:mm:ss')." "#34D399"
    } catch {
        Set-Status "Limit check error: $($_.Exception.Message)" "#F87171"
    } finally {
        try { $script:UsagePS.Dispose() } catch { }
        $script:UsagePS = $null; $script:UsageHandle = $null
        $popupRefreshBtn.IsEnabled = $true; $popupRefreshBtn.Content = "Refresh"
        Refresh-All
        if ($popupWin.IsVisible) { Populate-Popup; Position-Popup }
    }
})

$autoUsageTimer = New-Object System.Windows.Threading.DispatcherTimer
$autoUsageTimer.Interval = [TimeSpan]::FromMinutes(3)
$autoUsageTimer.Add_Tick({ Start-UsageRefreshAsync $false })

# --- Account Actions ---
function Prompt-SaveCurrentLogin($Meta) {
    $wasVis = $popupWin.IsVisible
    $script:DialogOpen = $true
    try {
        $def  = Suggest-Label $Meta
        $desc = if ($Meta -and $Meta.Email) { "Save $($Meta.Email) as:" } else { "Give this Codex account a short name:" }
        $dup  = Get-AllProfiles | Where-Object { $Meta -and $Meta.Email -and $_.Email -eq $Meta.Email } | Select-Object -First 1
        if ($dup) { $desc += "`r`n(Note: this email is already saved as '$($dup.Name)'.)" }

        $label = Show-NameDialog "Save Codex Account" $desc $def
        if (-not $label) { return $false }
        if (Test-Path (Join-Path $StoreDir "$label.dpapi")) {
            if ([System.Windows.MessageBox]::Show("Overwrite existing account '$label'?", "Overwrite", "YesNo", "Question") -ne "Yes") { return $false }
        }
        Ensure-FileAuthConfig; Protect-CurrentAuth $label; Set-SavedActiveName $label
        Set-Status "Saved '$label' (DPAPI encrypted)." "#34D399"
        Refresh-All; Start-UsageRefreshAsync $false
        return $true
    } finally {
        $script:DialogOpen = $false
        if ($wasVis -and $popupWin.IsVisible) { Populate-Popup; Position-Popup; $popupWin.Activate() | Out-Null }
    }
}

function Invoke-AccountSwitch([string]$TargetName) {
    $popupWin.Hide(); $dockLabel.Text = "Switching..."; $dockQuota.Text = ""; $dockDot.Fill = Get-Brush "#60A5FA"; Flush-UI
    try {
        Switch-ToAccount $TargetName
        Refresh-All
        Set-Status "Switched to '$TargetName'." "#34D399"
        Start-UsageRefreshAsync $false
    } catch {
        Refresh-All; Set-Status "Switch failed: $($_.Exception.Message)" "#F87171"
        [System.Windows.MessageBox]::Show($_.Exception.Message, "Switch Failed", "OK", "Error") | Out-Null
    }
}

function Start-AddAccountFlow {
    $popupWin.Hide()
    $profiles = Get-AllProfiles; $liveMeta = Get-CurrentAuthMeta; $active = Resolve-ActiveProfileName $profiles $liveMeta
    if ($liveMeta -and -not $active) {
        $who = if ($liveMeta.Email) { $liveMeta.Email } else { "your current Codex login" }
        $ask = [System.Windows.MessageBox]::Show("Save $who before signing in to a new account?", "Save Current Account?", "YesNoCancel", "Question")
        if ($ask -eq "Cancel") { return }
        if ($ask -eq "Yes") {
            if (-not (Prompt-SaveCurrentLogin $liveMeta)) { return }
            $profiles = Get-AllProfiles; $active = Resolve-ActiveProfileName $profiles $liveMeta
        }
    }
    try {
        Stop-CodexDesktop; Ensure-FileAuthConfig
        if ($active -and (Test-Path $AuthFile) -and (Test-Path (Join-Path $StoreDir "$active.dpapi"))) { try { Protect-CurrentAuth $active } catch { } }
        if (Test-Path $AuthFile) { Remove-Item $AuthFile -Force }
        Set-SavedActiveName ""
        $script:WatchingForLogin = $true; $watchTimer.Start()
        Start-CodexDesktop; Refresh-All
        Set-Status "Waiting for Codex sign-in..." "#60A5FA"
    } catch {
        Set-Status "Error: $($_.Exception.Message)" "#F87171"
        [System.Windows.MessageBox]::Show($_.Exception.Message, "Error", "OK", "Error") | Out-Null
    }
}

function Rebuild-TrayMenu($Profiles, $ActiveName) {
    $trayMenu.Items.Clear()
    $openCodex = New-Object System.Windows.Forms.ToolStripMenuItem("Open Codex Desktop")
    $openCodex.Font = New-Object System.Drawing.Font($openCodex.Font, [System.Drawing.FontStyle]::Bold)
    $openCodex.Add_Click({ try { Start-CodexDesktop } catch { } })
    $trayMenu.Items.Add($openCodex) | Out-Null
    $trayMenu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null

    if ($Profiles.Count -eq 0) {
        $e = New-Object System.Windows.Forms.ToolStripMenuItem("No saved accounts yet"); $e.Enabled = $false; $trayMenu.Items.Add($e) | Out-Null
    } else {
        foreach ($p in $Profiles) {
            $u = $script:UsageCache[$p.Name]; $qTag = ""
            if ($u -and $u.ok) {
                $parts = @()
                if ($u.w5h)   { $parts += "5h:$(Get-EffectiveWindowLeft $u.w5h)%" }
                if ($u.wWeek) { $parts += "W:$(Get-EffectiveWindowLeft $u.wWeek)%" }
                if ($parts.Count -gt 0) { $qTag = "  [" + ($parts -join " | ") + "]" }
            }
            $item = New-Object System.Windows.Forms.ToolStripMenuItem("$($p.Name)$qTag"); $item.Tag = $p.Name
            if ($p.Name -eq $ActiveName) { $item.Checked = $true; $item.Enabled = $false }
            else { $item.Add_Click({ param($s, $e) Invoke-AccountSwitch ([string]$s.Tag) }) }
            $trayMenu.Items.Add($item) | Out-Null
        }
    }

    $trayMenu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
    $addI = New-Object System.Windows.Forms.ToolStripMenuItem("+ Add Account"); $addI.Add_Click({ Start-AddAccountFlow }); $trayMenu.Items.Add($addI) | Out-Null
    $rf   = New-Object System.Windows.Forms.ToolStripMenuItem("Refresh Limits"); $rf.Add_Click({ Start-UsageRefreshAsync $true }); $trayMenu.Items.Add($rf) | Out-Null
    $rp   = New-Object System.Windows.Forms.ToolStripMenuItem("Reset Bar Position"); $rp.Add_Click({ $s = Get-AppState; $s.offsetX = 12.0; $s.offsetY = 2.0; Save-AppState $s }); $trayMenu.Items.Add($rp) | Out-Null
    $ex   = New-Object System.Windows.Forms.ToolStripMenuItem("Exit"); $ex.Add_Click({ Shutdown-App }); $trayMenu.Items.Add($ex) | Out-Null
}

function Refresh-All {
    $profiles = Get-AllProfiles; $liveMeta = Get-CurrentAuthMeta; $active = Resolve-ActiveProfileName $profiles $liveMeta
    $script:LiveAuthMeta = $liveMeta; $script:CachedProfiles = $profiles; $script:CachedActive = $active

    if ($script:WatchingForLogin) {
        $dockLabel.Text = "Sign in..."; $dockQuota.Text = ""; $dockDot.Fill = Get-Brush "#60A5FA"
    } elseif ($active) {
        $dockLabel.Text = $active
        $au = $script:UsageCache[$active]
        if ($au -and $au.ok) {
            $qParts = @(); $minPct = 100
            if ($au.w5h)   { $l5 = Get-EffectiveWindowLeft $au.w5h;   $qParts += "5h $l5%"; if ($l5 -lt $minPct) { $minPct = $l5 } }
            if ($au.wWeek) { $lw = Get-EffectiveWindowLeft $au.wWeek; $qParts += "W $lw%";  if ($lw -lt $minPct) { $minPct = $lw } }
            $dockQuota.Text = if ($qParts.Count -gt 0) { "• " + ($qParts -join " · ") } else { "" }
            $dockDot.Fill   = Get-Brush (Get-QuotaColor $(if ($au.blocked) { 0 } else { $minPct }))
            $dockQuota.Foreground = Get-Brush $(if ($minPct -lt 20 -or $au.blocked) { "#F87171" } else { "#9CA3AF" })
        } else {
            $dockQuota.Text = ""; $dockDot.Fill = Get-Brush "#10A37F"
        }
    } elseif ($liveMeta) {
        $dockLabel.Text = "Save login"; $dockQuota.Text = ""; $dockDot.Fill = Get-Brush "#F59E0B"
    } else {
        $dockLabel.Text = "Switch"; $dockQuota.Text = ""; $dockDot.Fill = Get-Brush "#9CA3AF"
    }

    Update-AutoStartButton
    Rebuild-TrayMenu $profiles $active
}

# --- All-in-One Popup Builder ---
function Populate-Popup {
    $profiles = $script:CachedProfiles; $active = $script:CachedActive; $liveMeta = $script:LiveAuthMeta
    $popupCount.Text = "($($profiles.Count))"
    Update-AutoStartButton

    # Smart Banner inside popup
    if ($script:WatchingForLogin) {
        $script:BannerMode = "watching"
        $popupBannerBox.Visibility = "Visible"; $popupBannerBox.Background = Get-Brush "#17253B"; $popupBannerBox.BorderBrush = Get-Brush "#3B82F6"
        $popupBannerTitle.Text = "Waiting for Codex sign-in..."; $popupBannerDesc.Foreground = Get-Brush "#BFDBFE"
        $popupBannerDesc.Text  = "Sign in inside Codex. It will auto-save."
        $popupBannerBtn.Content = "Cancel"; $popupBannerBtn.Background = Get-Brush "#374151"
    } elseif ($liveMeta -and -not $active) {
        $script:BannerMode = "unsaved"
        $popupBannerBox.Visibility = "Visible"; $popupBannerBox.Background = Get-Brush "#132A24"; $popupBannerBox.BorderBrush = Get-Brush "#10A37F"
        $popupBannerTitle.Text = "Unsaved login detected"; $popupBannerDesc.Foreground = Get-Brush "#A7F3D0"
        $who = if ($liveMeta.Email) { $liveMeta.Email } else { "Active session" }
        if ($liveMeta.Plan) { $who += " | $($liveMeta.Plan)" }
        $popupBannerDesc.Text = $who; $popupBannerBtn.Content = "Save Now"; $popupBannerBtn.Background = Get-Brush "#10A37F"
    } else {
        $script:BannerMode = "none"; $popupBannerBox.Visibility = "Collapsed"
    }

    $popupListPanel.Children.Clear()
    if ($profiles.Count -eq 0) {
        $em = New-Object System.Windows.Controls.TextBlock
        $em.Text = "No saved accounts yet. Click 'Save Now' above or '+ Add Account' below."
        $em.Foreground = Get-Brush "#9CA3AF"; $em.FontSize = 11.5; $em.TextWrapping = "Wrap"; $em.Margin = New-Object System.Windows.Thickness(6, 10, 6, 10)
        $popupListPanel.Children.Add($em) | Out-Null
        return
    }

    foreach ($p in $profiles) {
        $isAct = ($p.Name -eq $active)
        $u     = $script:UsageCache[$p.Name]
        $planText = if ($u -and $u.plan) { $u.plan } else { $p.Plan }

        $card = New-Object System.Windows.Controls.Border
        $card.CornerRadius = New-Object System.Windows.CornerRadius(9); $card.BorderThickness = New-Object System.Windows.Thickness(1)
        $card.Padding = New-Object System.Windows.Thickness(10, 8, 10, 8); $card.Margin = New-Object System.Windows.Thickness(2, 2, 2, 6)
        $card.Background  = Get-Brush $(if ($isAct) { "#152321" } else { "#1B1F2A" })
        $card.BorderBrush = Get-Brush $(if ($isAct) { "#10A37F" } else { "#262B36" })

        $outer = New-Object System.Windows.Controls.StackPanel

        # Top row: Name/email + Switch/Rename/Delete buttons
        $g = New-Object System.Windows.Controls.Grid
        $c0 = New-Object System.Windows.Controls.ColumnDefinition; $c0.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
        $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = [System.Windows.GridLength]::Auto
        $g.ColumnDefinitions.Add($c0); $g.ColumnDefinitions.Add($c1)

        $infoStack = New-Object System.Windows.Controls.StackPanel
        $infoStack.Margin = New-Object System.Windows.Thickness(0, 0, 8, 0); $infoStack.VerticalAlignment = "Center"

        $tRow = New-Object System.Windows.Controls.StackPanel; $tRow.Orientation = "Horizontal"
        $nTxt = New-Object System.Windows.Controls.TextBlock
        $nTxt.Text = $p.Name; $nTxt.FontSize = 12.5; $nTxt.FontWeight = [System.Windows.FontWeights]::SemiBold
        $nTxt.Foreground = Get-Brush "#FFFFFF"; $nTxt.MaxWidth = 115; $nTxt.TextTrimming = [System.Windows.TextTrimming]::CharacterEllipsis
        $tRow.Children.Add($nTxt) | Out-Null

        if ($planText) {
            $pb = New-Object System.Windows.Controls.Border; $pb.Background = Get-Brush "#262B36"; $pb.CornerRadius = New-Object System.Windows.CornerRadius(4)
            $pb.Padding = New-Object System.Windows.Thickness(5, 1, 5, 1); $pb.Margin = New-Object System.Windows.Thickness(6, 0, 0, 0); $pb.VerticalAlignment = "Center"
            $pt = New-Object System.Windows.Controls.TextBlock; $pt.Text = $planText; $pt.FontSize = 9.5; $pt.Foreground = Get-Brush "#D1D5DB"
            $pb.Child = $pt; $tRow.Children.Add($pb) | Out-Null
        }
        $infoStack.Children.Add($tRow) | Out-Null

        if ($p.Email) {
            $eTxt = New-Object System.Windows.Controls.TextBlock
            $eTxt.Text = $p.Email; $eTxt.FontSize = 10.5; $eTxt.Foreground = Get-Brush "#9CA3AF"; $eTxt.Margin = New-Object System.Windows.Thickness(0, 2, 0, 0)
            $eTxt.TextTrimming = [System.Windows.TextTrimming]::CharacterEllipsis
            $infoStack.Children.Add($eTxt) | Out-Null
        }
        [System.Windows.Controls.Grid]::SetColumn($infoStack, 0); $g.Children.Add($infoStack) | Out-Null

        $btns = New-Object System.Windows.Controls.StackPanel; $btns.Orientation = "Horizontal"; $btns.VerticalAlignment = "Center"

        $swBtn = New-Object System.Windows.Controls.Button; $swBtn.Style = $miniBtnStyle; $swBtn.Tag = $p.Name; $swBtn.Margin = New-Object System.Windows.Thickness(0, 0, 4, 0)
        if ($isAct) {
            $swBtn.Content = "Active"; $swBtn.Background = Get-Brush "#1E3A34"; $swBtn.Foreground = Get-Brush "#6EE7B7"; $swBtn.IsEnabled = $false
        } else {
            $swBtn.Content = "Switch"; $swBtn.Background = Get-Brush "#10A37F"; $swBtn.Foreground = Get-Brush "#FFFFFF"; $swBtn.FontWeight = [System.Windows.FontWeights]::SemiBold
            $swBtn.Add_Click({ param($s, $e) Invoke-AccountSwitch ([string]$s.Tag) })
        }
        $btns.Children.Add($swBtn) | Out-Null

        $renBtn = New-Object System.Windows.Controls.Button; $renBtn.Style = $miniBtnStyle; $renBtn.Tag = $p.Name; $renBtn.Content = "Rename"
        $renBtn.Background = Get-Brush "#262B36"; $renBtn.Foreground = Get-Brush "#D1D5DB"; $renBtn.Margin = New-Object System.Windows.Thickness(0, 0, 4, 0)
        $renBtn.Add_Click({
            param($s, $e)
            $old = [string]$s.Tag
            $script:DialogOpen = $true
            try {
                $new = Show-NameDialog "Rename Account" "New name for '$old':" $old
                if (-not $new -or $new -eq $old) { return }
                if (Test-Path (Join-Path $StoreDir "$new.dpapi")) {
                    [System.Windows.MessageBox]::Show("An account named '$new' already exists.", "Name Taken", "OK", "Warning") | Out-Null; return
                }
                Rename-Item (Join-Path $StoreDir "$old.dpapi") "$new.dpapi"
                if ($script:UsageCache.ContainsKey($old)) { $script:UsageCache[$new] = $script:UsageCache[$old]; $script:UsageCache.Remove($old); Save-UsageCache $script:UsageCache }
                if ((Get-SavedActiveName) -eq $old) { Set-SavedActiveName $new }
                Set-Status "Renamed '$old' to '$new'." "#34D399"; Refresh-All
            } finally {
                $script:DialogOpen = $false
                if ($popupWin.IsVisible) { Populate-Popup; Position-Popup; $popupWin.Activate() | Out-Null }
            }
        })
        $btns.Children.Add($renBtn) | Out-Null

        $delBtn = New-Object System.Windows.Controls.Button; $delBtn.Style = $miniBtnStyle; $delBtn.Tag = $p.Name; $delBtn.Content = "x"; $delBtn.ToolTip = "Delete saved account"
        $delBtn.Background = Get-Brush "#2A1F24"; $delBtn.Foreground = Get-Brush "#F87171"; $delBtn.Padding = New-Object System.Windows.Thickness(7, 4, 7, 4)
        $delBtn.Add_Click({
            param($s, $e)
            $target = [string]$s.Tag
            $script:DialogOpen = $true
            try {
                if ([System.Windows.MessageBox]::Show("Remove saved account '$target'?", "Delete Account", "YesNo", "Warning") -eq "Yes") {
                    Remove-Item (Join-Path $StoreDir "$target.dpapi") -Force -ErrorAction SilentlyContinue
                    if ($script:UsageCache.ContainsKey($target)) { $script:UsageCache.Remove($target); Save-UsageCache $script:UsageCache }
                    if ((Get-SavedActiveName) -eq $target) { Set-SavedActiveName "" }
                    Set-Status "Deleted '$target'." "#9CA3AF"; Refresh-All
                }
            } finally {
                $script:DialogOpen = $false
                if ($popupWin.IsVisible) { Populate-Popup; Position-Popup; $popupWin.Activate() | Out-Null }
            }
        })
        $btns.Children.Add($delBtn) | Out-Null

        [System.Windows.Controls.Grid]::SetColumn($btns, 1); $g.Children.Add($btns) | Out-Null
        $outer.Children.Add($g) | Out-Null

        # Limits strip
        $outer.Children.Add((Build-UsageStrip $u)) | Out-Null
        $card.Child = $outer
        $popupListPanel.Children.Add($card) | Out-Null
    }
}

function Position-Popup {
    $popupWin.UpdateLayout()
    $wa = [System.Windows.Forms.Screen]::FromPoint([System.Windows.Forms.Control]::MousePosition).WorkingArea
    $wL = $wa.Left * $script:DpiScaleX; $wT = $wa.Top * $script:DpiScaleY; $wR = $wa.Right * $script:DpiScaleX; $wB = $wa.Bottom * $script:DpiScaleY
    $pL = $overlayWin.Left - 2
    $pT = $overlayWin.Top - $popupWin.ActualHeight - 2
    if ($pT -lt ($wT + 4)) { $pT = $overlayWin.Top + $overlayWin.ActualHeight + 2 }
    if (($pL + $popupWin.ActualWidth) -gt ($wR - 4)) { $pL = $wR - $popupWin.ActualWidth - 4 }
    if ($pL -lt ($wL + 4)) { $pL = $wL + 4 }
    if (($pT + $popupWin.ActualHeight) -gt ($wB - 4)) { $pT = $wB - $popupWin.ActualHeight - 4 }
    $popupWin.Left = $pL; $popupWin.Top = $pT
}

function Open-QuickPopup {
    if (([DateTime]::UtcNow - $script:LastPopupHide).TotalMilliseconds -lt 250) { return }
    if ($popupWin.IsVisible) { $popupWin.Hide(); return }

    Refresh-All
    Populate-Popup
    if (([DateTime]::UtcNow - $script:LastUsageFetch).TotalSeconds -ge 60) { Start-UsageRefreshAsync $false }

    $popupWin.Opacity = 0; $popupWin.Show()
    $script:PopupHwnd = (New-Object System.Windows.Interop.WindowInteropHelper $popupWin).Handle
    Position-Popup
    $popupWin.Opacity = 1; $popupWin.Activate() | Out-Null
}

$popupWin.Add_Deactivated({
    if ($script:DialogOpen) { return }
    $script:LastPopupHide = [DateTime]::UtcNow
    $popupWin.Hide()
})

$popupBannerBtn.Add_Click({
    if ($script:BannerMode -eq "watching") {
        $script:WatchingForLogin = $false; $watchTimer.Stop()
        Set-Status "Cancelled waiting for sign-in." "#9CA3AF"; Refresh-All; Populate-Popup; Position-Popup
    } elseif ($script:BannerMode -eq "unsaved") {
        Prompt-SaveCurrentLogin $script:LiveAuthMeta | Out-Null
    }
})
$popupRefreshBtn.Add_Click({ Start-UsageRefreshAsync $true })
$popupAddBtn.Add_Click({ Start-AddAccountFlow })
$popupAutoBtn.Add_Click({
    $nv = -not (Is-AutoStartEnabled); Set-AutoStart $nv; Update-AutoStartButton
    Set-Status $(if ($nv) { "Auto-Start enabled (silent)." } else { "Auto-Start disabled." }) "#34D399"
})
$popupShortcutBtn.Add_Click({
    try { Create-DesktopShortcut | Out-Null; Set-Status "Desktop shortcut created." "#34D399" }
    catch { Set-Status "Shortcut error: $($_.Exception.Message)" "#F87171" }
})
$popupResetBtn.Add_Click({
    $s = Get-AppState; $s.offsetX = 12.0; $s.offsetY = 2.0; Save-AppState $s
    Set-Status "Bar position reset." "#34D399"
})
$popupExitBtn.Add_Click({ Shutdown-App })

# --- Docked Pill Interactions ---
$dockPill.Add_MouseEnter({ $dockPill.Background = Get-Brush "#222631"; $dockPill.BorderBrush = Get-Brush "#10A37F" })
$dockPill.Add_MouseLeave({ $dockPill.Background = Get-Brush "#181A20"; $dockPill.BorderBrush = Get-Brush "#2E3440" })

$dockCtx = New-Object System.Windows.Controls.ContextMenu
$miRef   = New-Object System.Windows.Controls.MenuItem; $miRef.Header   = "Refresh Limits";     $miRef.Add_Click({ Start-UsageRefreshAsync $true })
$miAdd   = New-Object System.Windows.Controls.MenuItem; $miAdd.Header   = "+ Add Account";      $miAdd.Add_Click({ Start-AddAccountFlow })
$miReset = New-Object System.Windows.Controls.MenuItem; $miReset.Header = "Reset Bar Position"; $miReset.Add_Click({ $s = Get-AppState; $s.offsetX = 12.0; $s.offsetY = 2.0; Save-AppState $s })
$miExit  = New-Object System.Windows.Controls.MenuItem; $miExit.Header  = "Exit Switcher";      $miExit.Add_Click({ Shutdown-App })
$dockCtx.Items.Add($miRef) | Out-Null; $dockCtx.Items.Add($miAdd) | Out-Null
$dockCtx.Items.Add((New-Object System.Windows.Controls.Separator)) | Out-Null
$dockCtx.Items.Add($miReset) | Out-Null; $dockCtx.Items.Add($miExit) | Out-Null
$dockPill.ContextMenu = $dockCtx

$dockPill.Add_MouseLeftButtonDown({
    param($s, $e)
    $script:IsDragging = $true; $script:DidDrag = $false
    $script:DragStartPt = [System.Windows.Forms.Control]::MousePosition
    $script:WinStartLeft = $overlayWin.Left; $script:WinStartTop = $overlayWin.Top
    $dockPill.CaptureMouse() | Out-Null; $e.Handled = $true
})
$dockPill.Add_MouseMove({
    param($s, $e)
    if (-not $script:IsDragging) { return }
    $cur = [System.Windows.Forms.Control]::MousePosition
    $dx = ($cur.X - $script:DragStartPt.X) * $script:DpiScaleX; $dy = ($cur.Y - $script:DragStartPt.Y) * $script:DpiScaleY
    if ([Math]::Abs($dx) -gt 5 -or [Math]::Abs($dy) -gt 5) {
        $script:DidDrag = $true; $overlayWin.Left = $script:WinStartLeft + $dx; $overlayWin.Top = $script:WinStartTop + $dy
    }
})
$dockPill.Add_MouseLeftButtonUp({
    param($s, $e)
    if (-not $script:IsDragging) { return }
    $dockPill.ReleaseMouseCapture(); $script:IsDragging = $false
    if ($script:DidDrag) {
        $st = Get-AppState
        $st.offsetX = [Math]::Round($overlayWin.Left - $script:LastCodexDipLeft)
        $st.offsetY = [Math]::Round($overlayWin.Top  - $script:LastCodexDipBottom)
        Save-AppState $st
    } else { Open-QuickPopup }
    $e.Handled = $true
})

# --- Codex Window Tracking Timer ---
$trackTimer = New-Object System.Windows.Threading.DispatcherTimer
$trackTimer.Interval = [TimeSpan]::FromMilliseconds(75)
$trackTimer.Add_Tick({
    if ($script:IsDragging) { return }
    $info = [CodexWinTracker]::Poll([uint32]$PID, $script:OverlayHwnd, $script:PopupHwnd)
    if (-not $info.Found -or $info.Minimized -or (-not $info.Uncovered -and -not $popupWin.IsVisible -and -not $script:DialogOpen)) {
        if ($overlayWin.IsVisible) { $overlayWin.Hide() }
        if ($popupWin.IsVisible -and (-not $info.Found -or $info.Minimized) -and -not $script:DialogOpen) { $popupWin.Hide() }
        return
    }
    if (-not $script:OverlayShownOnce) {
        $overlayWin.Opacity = 0; $overlayWin.Left = -10000; $overlayWin.Top = -10000
        $overlayWin.Show(); $overlayWin.UpdateLayout()
        $script:OverlayHwnd = (New-Object System.Windows.Interop.WindowInteropHelper $overlayWin).Handle
        $script:OverlayShownOnce = $true; $overlayWin.Opacity = 1
    } elseif (-not $overlayWin.IsVisible) { $overlayWin.Show() }

    $src = [System.Windows.PresentationSource]::FromVisual($overlayWin)
    if ($src -and $src.CompositionTarget) { $script:DpiScaleX = $src.CompositionTarget.TransformFromDevice.M11; $script:DpiScaleY = $src.CompositionTarget.TransformFromDevice.M22 }

    $dipL = $info.Rect.Left * $script:DpiScaleX; $dipB = $info.Rect.Bottom * $script:DpiScaleY
    $script:LastCodexDipLeft = $dipL; $script:LastCodexDipBottom = $dipB
    $tL = $dipL + $script:OffsetX; $tT = $dipB + $script:OffsetY

    $pt = New-Object System.Drawing.Point(($info.Rect.Left + 40), ($info.Rect.Bottom - 20))
    $wa = [System.Windows.Forms.Screen]::FromPoint($pt).WorkingArea
    $wL = $wa.Left * $script:DpiScaleX; $wT = $wa.Top * $script:DpiScaleY; $wR = $wa.Right * $script:DpiScaleX; $wB = $wa.Bottom * $script:DpiScaleY
    $ow = [Math]::Max($overlayWin.ActualWidth, 80); $oh = [Math]::Max($overlayWin.ActualHeight, 32)
    if (($tT + $oh) -gt ($wB - 2)) { $tT = $wB - $oh - 2 }
    if ($tT -lt ($wT + 2)) { $tT = $wT + 2 }
    if ($tL -lt ($wL + 2)) { $tL = $wL + 2 }
    if (($tL + $ow) -gt ($wR - 2)) { $tL = $wR - $ow - 2 }

    if ([Math]::Abs($overlayWin.Left - $tL) -gt 0.5) { $overlayWin.Left = $tL }
    if ([Math]::Abs($overlayWin.Top  - $tT) -gt 0.5) { $overlayWin.Top  = $tT }

    if ($info.IsForeground -or $popupWin.IsVisible) { if (-not $overlayWin.Topmost) { $overlayWin.Topmost = $true } }
    else {
        if ($overlayWin.Topmost) { $overlayWin.Topmost = $false }
        if ($script:OverlayHwnd -ne [IntPtr]::Zero) {
            $after = if ($info.PrevHwnd -eq [IntPtr]::Zero) { [IntPtr]::Zero } else { $info.PrevHwnd }
            [CodexWinTracker]::SetWindowPos($script:OverlayHwnd, $after, 0, 0, 0, 0, 0x0013) | Out-Null
        }
    }
})

# --- Auto-Detect New Login Timer ---
$watchTimer = New-Object System.Windows.Threading.DispatcherTimer
$watchTimer.Interval = [TimeSpan]::FromMilliseconds(1500)
$watchTimer.Add_Tick({
    if (-not $script:WatchingForLogin) { $watchTimer.Stop(); return }
    $meta = Get-CurrentAuthMeta
    if ($meta) { $watchTimer.Stop(); $script:WatchingForLogin = $false; Refresh-All; Prompt-SaveCurrentLogin $meta | Out-Null }
})

# --- Startup (Always Silent — Docked Only) ---
Ensure-FileAuthConfig
if (-not $initState.autoStartInit -or (Is-AutoStartEnabled)) {
    try { Set-AutoStart $true } catch { }
    if (-not $initState.autoStartInit) { $initState.autoStartInit = $true; Save-AppState $initState }
}

Refresh-All
$trackTimer.Start()
$autoUsageTimer.Start()
Start-UsageRefreshAsync $false

if (-not $IsBgLaunch -and (Get-CodexProcesses).Count -eq 0) {
    $trayIcon.ShowBalloonTip(2500, "Codex Switcher", "Running silently. Open Codex to see the switcher bar at the bottom-left.", [System.Windows.Forms.ToolTipIcon]::Info)
}

[System.Windows.Threading.Dispatcher]::Run()