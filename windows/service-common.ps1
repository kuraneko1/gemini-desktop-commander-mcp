# Shared helpers for install-tasks.ps1 / uninstall-tasks.ps1 (dot-sourced).
# Windows PowerShell 5.1 compatible; keep this file ASCII-only (5.1 reads
# BOM-less files in the ANSI code page).

$script:McpTaskNames = @("McpAuthProxy", "DesktopCommanderBridge")

function Get-McpLayout {
    $bridgePort = if ($env:MCP_UPSTREAM_PORT) { $env:MCP_UPSTREAM_PORT } else { "8010" }
    $proxyPort = if ($env:MCP_PROXY_PORT) { $env:MCP_PROXY_PORT } else { "8020" }
    foreach ($p in @($bridgePort, $proxyPort)) {
        if ($p -notmatch '^\d{1,5}$' -or [int]$p -lt 1 -or [int]$p -gt 65535) { throw "Invalid port: $p" }
    }
    $home_ = $HOME.TrimEnd('\')
    [pscustomobject]@{
        ServiceDir = Join-Path $home_ "services\mcp-auth-proxy"
        BridgeDir  = Join-Path $home_ "services\mcp-bridge"
        ConfDir    = if ($env:MCP_PROXY_CONF) { $env:MCP_PROXY_CONF } else { Join-Path $home_ ".config\mcp-auth-proxy" }
        BridgePort = [int]$bridgePort
        ProxyPort  = [int]$proxyPort
    }
}

# True if a process command line belongs to this project's services:
# the task scripts in the service dir, anything run from the bridge dir, or
# (layout before issue #8) an npx-launched supergateway serving Desktop
# Commander on our bridge port. Children such as the per-session Desktop
# Commander processes are found through the process tree, never by name, so
# e.g. a Desktop Commander started by Claude Desktop is never matched.
function Test-McpCommandLine {
    param([string]$CommandLine, $Layout)
    if (-not $CommandLine) { return $false }
    $ci = [System.StringComparison]::OrdinalIgnoreCase
    $needles = @(
        (Join-Path $Layout.ServiceDir "start-bridge.ps1"),
        (Join-Path $Layout.ServiceDir "start-proxy.ps1"),
        (Join-Path $Layout.ServiceDir "run-hidden.vbs"),
        (Join-Path $Layout.ServiceDir "server.py"),
        ($Layout.BridgeDir + "\node_modules\")
    )
    foreach ($n in $needles) {
        if ($CommandLine.IndexOf($n, $ci) -ge 0) { return $true }
    }
    if ($CommandLine.IndexOf("supergateway", $ci) -ge 0 -and
        $CommandLine.IndexOf("desktop-commander", $ci) -ge 0 -and
        $CommandLine -match ('--port[ =]+"?' + $Layout.BridgePort + '(\D|$)')) {
        return $true
    }
    return $false
}

function Test-McpOwnedByMe {
    param($Process)
    try {
        $o = Invoke-CimMethod -InputObject $Process -MethodName GetOwner -ErrorAction Stop
        if ($o.ReturnValue -ne 0) { return $false }
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        return [string]::Equals(("{0}\{1}" -f $o.Domain, $o.User), $me, [System.StringComparison]::OrdinalIgnoreCase)
    } catch {
        return $false
    }
}

function Get-McpListeningPids {
    param([int]$Port)
    if (Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue) {
        $conns = @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue)
        return @($conns | ForEach-Object { [int]$_.OwningProcess } | Sort-Object -Unique)
    }
    # Fallback: a listening socket has foreign address 0.0.0.0:0 / [::]:0
    # (the state column is localized on some Windows languages).
    $found = @()
    foreach ($line in @(netstat -ano -p TCP) + @(netstat -ano -p TCPv6)) {
        if ($line -match '^\s*TCP\s+\S+:(\d+)\s+(0\.0\.0\.0:0|\[::\]:0)\s+\S+\s+(\d+)\s*$' -and [int]$Matches[1] -eq $Port) {
            $found += [int]$Matches[3]
        }
    }
    return @($found | Sort-Object -Unique)
}

function Get-McpProcessInfo {
    param([int]$ProcessId)
    $p = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $ProcessId" -ErrorAction SilentlyContinue
    if ($p) { return ("PID {0} {1}: {2}" -f $p.ProcessId, $p.Name, $p.CommandLine) }
    return ("PID {0} (no details; another user's or a system process)" -f $ProcessId)
}

# Our service processes plus all of their descendants (per-session Desktop
# Commander, cmd.exe, py.exe -> python.exe, ...), owned by the current user.
function Get-McpServiceProcesses {
    param($Layout)
    $all = @(Get-CimInstance -ClassName Win32_Process)
    $byParent = @{}
    foreach ($p in $all) {
        $key = [int]$p.ParentProcessId
        if (-not $byParent.ContainsKey($key)) { $byParent[$key] = New-Object System.Collections.ArrayList }
        [void]$byParent[$key].Add($p)
    }
    # Never touch this script or the processes that started it.
    $protected = @{}
    $cur = $all | Where-Object { $_.ProcessId -eq $PID } | Select-Object -First 1
    for ($i = 0; $cur -and $i -lt 64; $i++) {
        $protected[[int]$cur.ProcessId] = $true
        $ppid = [int]$cur.ParentProcessId
        $cur = $all | Where-Object { $_.ProcessId -eq $ppid } | Select-Object -First 1
    }
    # Plain hashtable: an [ordered] dictionary's [int] indexer is positional.
    $result = @{}
    $queue = New-Object System.Collections.Queue
    foreach ($p in $all) {
        if (-not $protected.ContainsKey([int]$p.ProcessId) -and (Test-McpCommandLine $p.CommandLine $Layout) -and (Test-McpOwnedByMe $p)) {
            $queue.Enqueue($p)
        }
    }
    while ($queue.Count -gt 0) {
        $p = $queue.Dequeue()
        $id = [int]$p.ProcessId
        if ($result.ContainsKey($id) -or $protected.ContainsKey($id)) { continue }
        $result[$id] = $p
        if ($byParent.ContainsKey($id)) {
            foreach ($child in $byParent[$id]) {
                # A child created before its "parent" is a PID-reuse leftover, not ours.
                if ($child.CreationDate -ge $p.CreationDate) { $queue.Enqueue($child) }
            }
        }
    }
    return @($result.Values)
}

# Stop the scheduled tasks and every leftover process of ours. Stopping a task
# only ends its top process (wscript.exe, or powershell.exe before PR #4);
# the cmd.exe / node.exe / python.exe children would keep ports 8010/8020.
function Stop-McpServices {
    param($Layout, [int]$TimeoutSec = 30)
    foreach ($name in $script:McpTaskNames) {
        if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) {
            Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
        }
    }
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ($true) {
        $procs = @(Get-McpServiceProcesses $Layout)
        if ($procs.Count -eq 0) { return }
        if ((Get-Date) -gt $deadline) {
            throw ("These service processes could not be stopped:`n" + (($procs | ForEach-Object { Get-McpProcessInfo $_.ProcessId }) -join "`n"))
        }
        foreach ($p in $procs) {
            Write-Host ("Stopping PID {0} ({1})" -f $p.ProcessId, $p.Name)
            Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
        }
        Start-Sleep -Milliseconds 500
    }
}

# Returns "port N: <process>" lines for ports still in use (empty if free).
function Get-McpBusyPorts {
    param($Layout)
    $busy = @()
    foreach ($port in @($Layout.BridgePort, $Layout.ProxyPort)) {
        foreach ($procId in @(Get-McpListeningPids $port)) {
            $busy += ("port {0}: {1}" -f $port, (Get-McpProcessInfo $procId))
        }
    }
    return $busy
}

function Wait-McpPortsFree {
    param($Layout, [int]$TimeoutSec = 30)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ($true) {
        $busy = @(Get-McpBusyPorts $Layout)
        if ($busy.Count -eq 0) { return }
        if ((Get-Date) -gt $deadline) {
            throw ("127.0.0.1 ports are still in use by processes that are not this project's services:`n" +
                ($busy -join "`n") +
                "`nStop them (or set MCP_UPSTREAM_PORT / MCP_PROXY_PORT for your user) and run this script again.")
        }
        Start-Sleep -Milliseconds 500
    }
}

# Run one command line through cmd.exe exactly as written (no PowerShell 5.1
# native-argument re-quoting, stderr not turned into PowerShell errors).
# Output goes straight to this console. Returns the exit code.
function Invoke-McpCmdLine {
    param([string]$CommandLine, [string]$WorkingDirectory)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path $env:SystemRoot "System32\cmd.exe"
    $psi.Arguments = '/d /s /c "' + $CommandLine + '"'
    $psi.UseShellExecute = $false
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    $proc = [System.Diagnostics.Process]::Start($psi)
    $proc.WaitForExit()
    return $proc.ExitCode
}

# Absolute path of a package's CLI entry, from its package.json "bin".
function Get-McpBinEntry {
    param([string]$BridgeDir, [string]$Package, [string]$Name)
    $pkgDir = Join-Path (Join-Path $BridgeDir "node_modules") ($Package -replace '/', '\')
    $metaPath = Join-Path $pkgDir "package.json"
    if (-not (Test-Path -LiteralPath $metaPath -PathType Leaf)) { return $null }
    $meta = [System.IO.File]::ReadAllText($metaPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $rel = if ($meta.bin -is [string]) { $meta.bin } elseif ($meta.bin) { $meta.bin.$Name } else { $null }
    if (-not $rel) { return $null }
    $full = [System.IO.Path]::GetFullPath((Join-Path $pkgDir ($rel -replace '/', '\')))
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return $null }
    return $full
}

function Write-McpUtf8File {
    param([string]$Path, [string]$Text)
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding $false))
}
