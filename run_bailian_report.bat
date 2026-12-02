@echo off
set QUOTA_REPORT_LAUNCHER=bat
powershell -ExecutionPolicy Bypass -File "%~dp0quota_report.ps1"
if errorlevel 1 pause
