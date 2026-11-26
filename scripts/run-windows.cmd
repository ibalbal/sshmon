@echo off
rem Launcher that works from cmd.exe, PowerShell, or double-click.
rem Usage:  scripts\run-windows.cmd          -> demo mode (6 sample hosts)
rem         scripts\run-windows.cmd real     -> real mode
if /I "%~1"=="real" (
  powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0run-windows-demo.ps1" -RealMode
) else (
  powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0run-windows-demo.ps1"
)
