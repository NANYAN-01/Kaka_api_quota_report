@echo off
rem Thin wrapper: unified quota CLI (Agent-friendly entry point).
rem Usage: run_quota.bat summary --json
powershell -ExecutionPolicy Bypass -NoProfile -File "%~dp0quota.ps1" %*
exit /b %ERRORLEVEL%
