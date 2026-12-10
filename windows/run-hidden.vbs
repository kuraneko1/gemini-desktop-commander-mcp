' run-hidden.vbs - run one PowerShell script with no visible window.
' Based on PR #4 (swirhen). Task Scheduler action:
'   wscript.exe //B //Nologo "<dir>\run-hidden.vbs" "<dir>\start-bridge.ps1"
' On Windows 11 with Windows Terminal as the default terminal,
' "powershell.exe -WindowStyle Hidden" started by Task Scheduler still opens
' a terminal window, and closing it kills the service. wscript.exe is a GUI
' program; WshShell.Run(..., 0, True) starts PowerShell with its console
' hidden, waits for it and returns its exit code, which is passed on so the
' task's "Last Run Result" shows the service's real exit code.
' Stopping the task ends only wscript.exe: install-tasks.ps1 and
' uninstall-tasks.ps1 also end the PowerShell/cmd/node/python processes.
Option Explicit
Dim sh, ps, rc
If WScript.Arguments.Count < 1 Then WScript.Quit 2
Set sh = CreateObject("WScript.Shell")
' Absolute path: do not depend on PATH (or a powershell.exe planted in the
' working directory).
ps = sh.ExpandEnvironmentStrings("%SystemRoot%") & "\System32\WindowsPowerShell\v1.0\powershell.exe"
On Error Resume Next
rc = sh.Run("""" & ps & """ -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File """ & WScript.Arguments(0) & """", 0, True)
If Err.Number <> 0 Then WScript.Quit 1
On Error GoTo 0
WScript.Quit rc
