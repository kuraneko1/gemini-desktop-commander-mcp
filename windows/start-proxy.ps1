# OAuth auth proxy (server.py) for the McpAuthProxy scheduled task, started
# through run-hidden.vbs. Log: <conf dir>\proxy.log (UTF-8, rotated to
# proxy.log.old above 10 MB at each start).
$ErrorActionPreference = "Stop"

$ConfDir = if ($env:MCP_PROXY_CONF) { $env:MCP_PROXY_CONF } else { Join-Path $HOME ".config\mcp-auth-proxy" }
New-Item -ItemType Directory -Force -Path $ConfDir | Out-Null
$LogFile = Join-Path $ConfDir "proxy.log"
$MaxLogBytes = 10MB

function Write-ServiceLog([string]$Message) {
    try {
        $line = "[start-proxy.ps1 {0}] {1}`r`n" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Message
        $bytes = (New-Object System.Text.UTF8Encoding $false).GetBytes($line)
        $fs = New-Object System.IO.FileStream($LogFile, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
        try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
    } catch { }
}

trap {
    Write-ServiceLog ("failed: " + $_)
    [Console]::Error.WriteLine("start-proxy.ps1: " + $_)
    exit 1
}

# Rotate at startup: a log above $MaxLogBytes becomes <log>.old (replacing
# the previous one). A UTF-16 log (written by Windows PowerShell 5.1's '>>'
# in older versions of this script) is rotated regardless, converted to
# UTF-8, so proxy.log and proxy.log.old are plain UTF-8.
function Invoke-LogRotation([string]$Path, [long]$MaxBytes) {
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
        $size = (Get-Item -LiteralPath $Path).Length
        $head = New-Object byte[] 2
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try { $n = $fs.Read($head, 0, 2) } finally { $fs.Dispose() }
        $utf16 = ($n -eq 2 -and $head[0] -eq 0xFF -and $head[1] -eq 0xFE)
        if (-not $utf16 -and $size -le $MaxBytes) { return }
        $old = "$Path.old"
        if ($utf16 -and $size -le 64MB) {
            $text = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::Unicode)
            [System.IO.File]::WriteAllText($old, $text, (New-Object System.Text.UTF8Encoding $false))
            Remove-Item -LiteralPath $Path -Force
        } else {
            Move-Item -LiteralPath $Path -Destination $old -Force
        }
    } catch {
        Write-ServiceLog ("log rotation skipped: " + $_.Exception.Message)
    }
}
Invoke-LogRotation $LogFile $MaxLogBytes

$HostFile = Join-Path $ConfDir "public_host"
if (-not $env:MCP_PUBLIC_HOST -and (Test-Path -LiteralPath $HostFile -PathType Leaf)) {
    $raw = [System.IO.File]::ReadAllText($HostFile, [System.Text.Encoding]::UTF8)
    if ($raw) { $env:MCP_PUBLIC_HOST = $raw.Trim() }
}
if (-not $env:MCP_PUBLIC_HOST) {
    throw "MCP_PUBLIC_HOST is not set and $HostFile was not found."
}

$env:PYTHONUNBUFFERED = "1"
$env:PYTHONUTF8 = "1"
$env:MCP_PROXY_CONF = $ConfDir
if (-not $env:MCP_PROXY_PORT) { $env:MCP_PROXY_PORT = "8020" }
if (-not $env:MCP_UPSTREAM_PORT) { $env:MCP_UPSTREAM_PORT = "8010" }

$ServerPy = Join-Path $PSScriptRoot "server.py"
if (-not (Test-Path -LiteralPath $ServerPy -PathType Leaf)) { throw "missing $ServerPy (run install-tasks.ps1)" }

# Prefer the py launcher; skip the WindowsApps python.exe stub (Microsoft Store alias).
$PyLauncher = Get-Command py.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($PyLauncher) {
    $PyCmd = '"' + $PyLauncher.Source + '" -3'
} else {
    $PyBin = Get-Command python.exe -All -CommandType Application -ErrorAction SilentlyContinue |
        Where-Object { $_.Source -notlike "*\WindowsApps\*" } |
        Select-Object -First 1
    if (-not $PyBin) {
        throw "Python 3.9+ not found (Microsoft Store stub in WindowsApps was skipped)."
    }
    $PyCmd = '"' + $PyBin.Source + '"'
}

Write-ServiceLog ("starting server.py on 127.0.0.1:{0} with {1}" -f $env:MCP_PROXY_PORT, $PyCmd)

# cmd.exe does the '>>' redirection: raw UTF-8 bytes from Python
# (PYTHONUTF8=1). Windows PowerShell 5.1's own '>>' would write UTF-16LE and
# wrap stderr lines in error records, which log readers such as
# proxy/approve_latest.py cannot parse.
$cmdLine = $PyCmd + ' "' + $ServerPy + '" >> "' + $LogFile + '" 2>&1'
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = Join-Path $env:SystemRoot "System32\cmd.exe"
$psi.Arguments = '/d /s /c "' + $cmdLine + '"'
$psi.WorkingDirectory = $PSScriptRoot
$psi.UseShellExecute = $false
$psi.RedirectStandardInput = $true
$psi.CreateNoWindow = $true

$proc = [System.Diagnostics.Process]::Start($psi)
$proc.WaitForExit()
$code = $proc.ExitCode
Write-ServiceLog ("server.py exited with code {0}" -f $code)
exit $code
