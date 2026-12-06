param(
    [Parameter(Mandatory = $true)]
    [string]$PublicHost
)

$ErrorActionPreference = "Stop"

$RepoDir = Split-Path -Parent $PSScriptRoot
$ServiceDir = Join-Path $HOME "services\mcp-auth-proxy"
$ConfDir = Join-Path $HOME ".config\mcp-auth-proxy"

New-Item -ItemType Directory -Force -Path $ServiceDir | Out-Null
New-Item -ItemType Directory -Force -Path $ConfDir | Out-Null

Copy-Item -Force (Join-Path $RepoDir "proxy\server.py") (Join-Path $ServiceDir "server.py")
Copy-Item -Force (Join-Path $PSScriptRoot "start-bridge.ps1") (Join-Path $ServiceDir "start-bridge.ps1")
Copy-Item -Force (Join-Path $PSScriptRoot "start-proxy.ps1") (Join-Path $ServiceDir "start-proxy.ps1")
Copy-Item -Force (Join-Path $PSScriptRoot "run-hidden.vbs") (Join-Path $ServiceDir "run-hidden.vbs")
[System.IO.File]::WriteAllText((Join-Path $ConfDir "public_host"), $PublicHost.Trim(), [System.Text.UTF8Encoding]::new($false))

$Wscript = (Get-Command wscript.exe).Source
$CurrentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$Trigger = New-ScheduledTaskTrigger -AtLogOn -User $CurrentUser
$Settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)

$BridgeAction = New-ScheduledTaskAction -Execute $Wscript -Argument "//B //Nologo `"$ServiceDir\run-hidden.vbs`" `"$ServiceDir\start-bridge.ps1`""
$ProxyAction = New-ScheduledTaskAction -Execute $Wscript -Argument "//B //Nologo `"$ServiceDir\run-hidden.vbs`" `"$ServiceDir\start-proxy.ps1`""

Register-ScheduledTask -TaskName "DesktopCommanderBridge" -Action $BridgeAction -Trigger $Trigger -Settings $Settings -Force | Out-Null
Register-ScheduledTask -TaskName "McpAuthProxy" -Action $ProxyAction -Trigger $Trigger -Settings $Settings -Force | Out-Null

Start-ScheduledTask -TaskName "DesktopCommanderBridge"
Start-Sleep -Seconds 2
Start-ScheduledTask -TaskName "McpAuthProxy"

Write-Host "Installed and started Scheduled Tasks:"
Write-Host "  - DesktopCommanderBridge (127.0.0.1:8010)"
Write-Host "  - McpAuthProxy (127.0.0.1:8020, MCP_PUBLIC_HOST=$PublicHost)"
Write-Host "Proxy log: $ConfDir\proxy.log"
