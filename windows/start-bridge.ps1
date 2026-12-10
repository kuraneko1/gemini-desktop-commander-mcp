# Desktop Commander MCP bridge (supergateway, stdio -> streamable HTTP).
# Started by the DesktopCommanderBridge scheduled task through run-hidden.vbs.
# Listens on 127.0.0.1 only: --host 127.0.0.1 is essential so the upstream
# never bypasses the OAuth proxy.
# Runs the fixed install in %USERPROFILE%\services\mcp-bridge with node.exe
# directly. No npx: a purged npx cache used to leave the running gateway
# spamming ENOENT stack traces forever (issue #8).
$ErrorActionPreference = "Stop"

$ConfDir = if ($env:MCP_PROXY_CONF) { $env:MCP_PROXY_CONF } else { Join-Path $HOME ".config\mcp-auth-proxy" }
$HomeDir = $HOME.TrimEnd('\')
$BridgeDir = Join-Path $HomeDir "services\mcp-bridge"
$Port = if ($env:MCP_UPSTREAM_PORT) { $env:MCP_UPSTREAM_PORT } else { "8010" }
New-Item -ItemType Directory -Force -Path $ConfDir | Out-Null
$LogFile = Join-Path $ConfDir "bridge.log"
$MaxLogBytes = 10MB

function Write-ServiceLog([string]$Message) {
    try {
        $line = "[start-bridge.ps1 {0}] {1}`r`n" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Message
        $bytes = (New-Object System.Text.UTF8Encoding $false).GetBytes($line)
        $fs = New-Object System.IO.FileStream($LogFile, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
        try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
    } catch { }
}

trap {
    Write-ServiceLog ("failed: " + $_)
    [Console]::Error.WriteLine("start-bridge.ps1: " + $_)
    exit 1
}

# Rotate at startup: a log above $MaxLogBytes becomes <log>.old (replacing
# the previous one). A UTF-16 log (written by Windows PowerShell 5.1's '>>'
# in older versions of these scripts) is rotated regardless, converted to
# UTF-8, so the live log is always plain UTF-8.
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

if ($Port -notmatch '^\d{1,5}$') { throw "invalid MCP_UPSTREAM_PORT: $Port" }

# node.exe: the one install-tasks.ps1 installed the packages with, else PATH.
$Node = $null
$NodePathFile = Join-Path $BridgeDir "node-path.txt"
if (Test-Path -LiteralPath $NodePathFile -PathType Leaf) {
    $candidate = ([System.IO.File]::ReadAllText($NodePathFile, [System.Text.Encoding]::UTF8)).Trim()
    if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) { $Node = $candidate }
}
if (-not $Node) {
    $cmd = Get-Command node.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { $Node = $cmd.Source }
}
if (-not $Node) { throw "node.exe not found (install Node.js 22.12+ and re-run install-tasks.ps1)" }

function Get-BinEntry([string]$Package, [string]$Name) {
    $pkgDir = Join-Path (Join-Path $BridgeDir "node_modules") ($Package -replace '/', '\')
    $metaPath = Join-Path $pkgDir "package.json"
    if (-not (Test-Path -LiteralPath $metaPath -PathType Leaf)) {
        throw "$Package is not installed in $BridgeDir (run install-tasks.ps1)"
    }
    $meta = [System.IO.File]::ReadAllText($metaPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $rel = if ($meta.bin -is [string]) { $meta.bin } elseif ($meta.bin) { $meta.bin.$Name } else { $null }
    if (-not $rel) { throw "$Package has no '$Name' bin entry" }
    $full = [System.IO.Path]::GetFullPath((Join-Path $pkgDir ($rel -replace '/', '\')))
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { throw "missing $full (run install-tasks.ps1)" }
    return $full
}
$SgJs = Get-BinEntry "supergateway" "supergateway"
$DcJs = Get-BinEntry "@wonderwhy-er/desktop-commander" "desktop-commander"

# supergateway runs the --stdio command with cmd.exe ("cmd /d /s /c <cmd>").
# Keep that command free of quotes and spaces, so it survives both this
# cmd.exe line and node's own argument parsing: run it from %USERPROFILE%
# (also Desktop Commander's working directory, as on Linux) with a relative
# script path, and put this node.exe first in PATH.
if (-not $DcJs.StartsWith($HomeDir + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "unexpected Desktop Commander path: $DcJs"
}
$DcRel = $DcJs.Substring($HomeDir.Length + 1)
if ($DcRel -notmatch '^[A-Za-z0-9_.@\\/-]+$') { throw "unsupported characters in $DcRel" }
$NodeDir = Split-Path -Parent $Node
$env:Path = $NodeDir + ";" + $env:Path
$Inner = "node.exe " + $DcRel

Write-ServiceLog ("starting supergateway on 127.0.0.1:{0} with {1}" -f $Port, $Node)

# cmd.exe does the '>>' redirection (raw UTF-8 bytes, nothing buffered or
# re-encoded by PowerShell). RedirectStandardInput keeps stdin open:
# supergateway exits with "stdin closed. Exiting..." when stdin reaches EOF.
$cmdLine = '"' + $Node + '" "' + $SgJs + '" --stdio "' + $Inner + '"' +
    ' --outputTransport streamableHttp --stateful --host 127.0.0.1 --port ' + $Port +
    ' --streamableHttpPath /mcp >> "' + $LogFile + '" 2>&1'
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = Join-Path $env:SystemRoot "System32\cmd.exe"
$psi.Arguments = '/d /s /c "' + $cmdLine + '"'
$psi.WorkingDirectory = $HomeDir
$psi.UseShellExecute = $false
$psi.RedirectStandardInput = $true
$psi.CreateNoWindow = $true

$proc = [System.Diagnostics.Process]::Start($psi)
$proc.WaitForExit()
$code = $proc.ExitCode
Write-ServiceLog ("supergateway exited with code {0}" -f $code)
exit $code
