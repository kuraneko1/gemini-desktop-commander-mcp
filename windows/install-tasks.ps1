# Windows installer and upgrader (Task Scheduler). Idempotent: re-run it
# after `git pull` to upgrade server.py, the scripts and the bridge packages.
#
#   powershell -ExecutionPolicy Bypass -File .\windows\install-tasks.ps1 -PublicHost <host>
#
# 1. stops the running tasks AND their leftover child processes (stopping a
#    task only ends its top process), and waits for 127.0.0.1:8010/8020 to be free
# 2. installs/updates supergateway + Desktop Commander in
#    %USERPROFILE%\services\mcp-bridge (npm update, versions from bridge\package.json)
# 3. copies server.py and the task scripts to %USERPROFILE%\services\mcp-auth-proxy
# 4. registers the logon tasks (hidden through wscript.exe + run-hidden.vbs),
#    starts them and checks that both ports answer
param(
    [Parameter(Mandatory = $true)]
    [string]$PublicHost
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "service-common.ps1")

$PublicHost = $PublicHost.Trim()
if ($PublicHost -notmatch '^[A-Za-z0-9.-]+(:\d+)?$') {
    throw "Pass the bare public host name without scheme or path (e.g. my-pc.tailnet-name.ts.net): '$PublicHost'"
}

$RepoDir = Split-Path -Parent $PSScriptRoot
$L = Get-McpLayout
$MinNode = [version]"22.12.0"   # @wonderwhy-er/desktop-commander engines.node

# --- node / npm: fixed at install time (start-bridge.ps1 reads node-path.txt)
$NodeCmd = Get-Command node.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $NodeCmd) { throw "node.exe not found in PATH. Install Node.js $MinNode or later first." }
$Node = $NodeCmd.Source
if ($Node -like "*fnm_multishells*") {
    # Per-shell temporary path; use the real binary behind it.
    $Node = (& $Node -p "process.execPath").Trim()
}
$NodeVersion = ((& $Node -p "process.versions.node") -replace '[-+].*$', '').Trim()
if ([version]$NodeVersion -lt $MinNode) { throw "Node.js $MinNode or later is required (found $NodeVersion at $Node)." }
$NodeDir = Split-Path -Parent $Node
$Npm = Join-Path $NodeDir "npm.cmd"
if (-not (Test-Path -LiteralPath $Npm -PathType Leaf)) {
    $NpmCmd = Get-Command npm.cmd -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $NpmCmd) { throw "npm.cmd not found (looked next to $Node and in PATH)." }
    $Npm = $NpmCmd.Source
}
$Wscript = Join-Path $env:SystemRoot "System32\wscript.exe"
if (-not (Test-Path -LiteralPath $Wscript -PathType Leaf)) { throw "wscript.exe not found at $Wscript (Windows Script Host disabled?)" }

# --- 1. stop what is running (old or new layout), make sure ports are free
$PreviousTasks = @($script:McpTaskNames | Where-Object { Get-ScheduledTask -TaskName $_ -ErrorAction SilentlyContinue })
Stop-McpServices -Layout $L

# --- 2-3. install files. On failure, bring the previous installation back up.
try {
    Wait-McpPortsFree -Layout $L
    New-Item -ItemType Directory -Force -Path $L.ServiceDir, $L.BridgeDir, $L.ConfDir | Out-Null

    Copy-Item -Force (Join-Path $RepoDir "bridge\package.json") (Join-Path $L.BridgeDir "package.json")
    $env:Path = $NodeDir + ";" + $env:Path   # npm and the packages' install scripts use this node
    Write-Host "Installing/updating supergateway + Desktop Commander in $($L.BridgeDir) ..."
    $rc = Invoke-McpCmdLine -CommandLine ('"' + $Npm + '" update --no-audit --no-fund --no-update-notifier') -WorkingDirectory $L.BridgeDir
    if ($rc -ne 0) { throw "npm update failed with exit code $rc" }

    $SgJs = Get-McpBinEntry $L.BridgeDir "supergateway" "supergateway"
    $DcJs = Get-McpBinEntry $L.BridgeDir "@wonderwhy-er/desktop-commander" "desktop-commander"
    if (-not $SgJs -or -not $DcJs) { throw "supergateway / Desktop Commander entry points not found under $($L.BridgeDir)\node_modules" }
    $rc = Invoke-McpCmdLine -CommandLine ('"' + $Node + '" "' + $SgJs + '" --version >NUL') -WorkingDirectory $L.BridgeDir
    if ($rc -ne 0) { throw "supergateway does not start with $Node (exit code $rc)" }
    Write-McpUtf8File (Join-Path $L.BridgeDir "node-path.txt") $Node

    foreach ($f in @(
            @{ From = (Join-Path $RepoDir "proxy\server.py"); To = "server.py" },
            @{ From = (Join-Path $PSScriptRoot "start-bridge.ps1"); To = "start-bridge.ps1" },
            @{ From = (Join-Path $PSScriptRoot "start-proxy.ps1"); To = "start-proxy.ps1" },
            @{ From = (Join-Path $PSScriptRoot "run-hidden.vbs"); To = "run-hidden.vbs" })) {
        $dest = Join-Path $L.ServiceDir $f.To
        Copy-Item -Force $f.From $dest
        Unblock-File -LiteralPath $dest -ErrorAction SilentlyContinue   # drop "downloaded from the Internet" mark
    }
    Write-McpUtf8File (Join-Path $L.ConfDir "public_host") $PublicHost
} catch {
    foreach ($t in $PreviousTasks) { Start-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue }
    throw
}

# --- 4. register (hidden via wscript.exe, PR #4) and start
$CurrentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$Trigger = New-ScheduledTaskTrigger -AtLogOn -User $CurrentUser
$Settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
$Vbs = Join-Path $L.ServiceDir "run-hidden.vbs"
$BridgeAction = New-ScheduledTaskAction -Execute $Wscript -Argument ('//B //Nologo "{0}" "{1}"' -f $Vbs, (Join-Path $L.ServiceDir "start-bridge.ps1")) -WorkingDirectory $L.ServiceDir
$ProxyAction = New-ScheduledTaskAction -Execute $Wscript -Argument ('//B //Nologo "{0}" "{1}"' -f $Vbs, (Join-Path $L.ServiceDir "start-proxy.ps1")) -WorkingDirectory $L.ServiceDir

Register-ScheduledTask -TaskName "DesktopCommanderBridge" -Action $BridgeAction -Trigger $Trigger -Settings $Settings -Force | Out-Null
Register-ScheduledTask -TaskName "McpAuthProxy" -Action $ProxyAction -Trigger $Trigger -Settings $Settings -Force | Out-Null

function Show-LogTail([string]$Name) {
    $p = Join-Path $L.ConfDir $Name
    if (Test-Path -LiteralPath $p) {
        Write-Host "--- last lines of $p"
        Get-Content -LiteralPath $p -Tail 30 -Encoding UTF8 | ForEach-Object { Write-Host $_ }
    }
}
function Test-ListenerIsOurs([int]$Port) {
    $pids = @(Get-McpListeningPids $Port)
    if ($pids.Count -eq 0) { return $false }
    foreach ($procId in $pids) {
        $p = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $procId" -ErrorAction SilentlyContinue
        if (-not $p -or -not (Test-McpCommandLine $p.CommandLine $L)) { return $false }
    }
    return $true
}
function Test-Healthz([int]$Port) {
    try {
        $r = Invoke-WebRequest -UseBasicParsing -Uri ("http://127.0.0.1:{0}/healthz" -f $Port) -TimeoutSec 3
        return ($r.Content.Trim() -eq "ok")
    } catch {
        return $false
    }
}

Start-ScheduledTask -TaskName "DesktopCommanderBridge"
$ok = $false
for ($i = 0; $i -lt 120; $i++) {
    if (Test-ListenerIsOurs $L.BridgePort) { $ok = $true; break }
    Start-Sleep -Seconds 1
}
if (-not $ok) {
    Show-LogTail "bridge.log"
    throw ("DesktopCommanderBridge did not start listening on 127.0.0.1:{0} (task result: {1})" -f $L.BridgePort, (Get-ScheduledTaskInfo -TaskName "DesktopCommanderBridge").LastTaskResult)
}

Start-ScheduledTask -TaskName "McpAuthProxy"
$ok = $false
for ($i = 0; $i -lt 60; $i++) {
    if ((Test-ListenerIsOurs $L.ProxyPort) -and (Test-Healthz $L.ProxyPort)) { $ok = $true; break }
    Start-Sleep -Seconds 1
}
if (-not $ok) {
    Show-LogTail "proxy.log"
    throw ("McpAuthProxy did not answer on http://127.0.0.1:{0}/healthz (task result: {1})" -f $L.ProxyPort, (Get-ScheduledTaskInfo -TaskName "McpAuthProxy").LastTaskResult)
}

Write-Host "Installed and started Scheduled Tasks (hidden, via wscript.exe + run-hidden.vbs):"
Write-Host ("  - DesktopCommanderBridge (127.0.0.1:{0}, {1})" -f $L.BridgePort, $L.BridgeDir)
Write-Host ("  - McpAuthProxy (127.0.0.1:{0}, MCP_PUBLIC_HOST={1})" -f $L.ProxyPort, $PublicHost)
Write-Host ("Logs: {0}\proxy.log, {0}\bridge.log (moved to *.old above 10 MB at each start)" -f $L.ConfDir)
