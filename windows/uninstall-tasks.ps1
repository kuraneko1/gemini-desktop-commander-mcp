# Stop and remove the scheduled tasks installed by install-tasks.ps1,
# including their leftover child processes (stopping a task only ends its top
# process). Files are kept: %USERPROFILE%\services\mcp-bridge,
# %USERPROFILE%\services\mcp-auth-proxy and %USERPROFILE%\.config\mcp-auth-proxy.
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "service-common.ps1")

$L = Get-McpLayout
try {
    Stop-McpServices -Layout $L
} catch {
    # Still remove the tasks; report what could not be stopped.
    Write-Warning $_
}

foreach ($name in $script:McpTaskNames) {
    if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $name -Confirm:$false
        Write-Host "Removed scheduled task: $name"
    }
}

$busy = @(Get-McpBusyPorts $L)
if ($busy.Count -gt 0) {
    Write-Warning ("Ports still in use by other programs (not removed):`n" + ($busy -join "`n"))
}
Write-Host ("Kept: {0}, {1}, {2} (delete them manually if no longer needed)." -f $L.BridgeDir, $L.ServiceDir, $L.ConfDir)
