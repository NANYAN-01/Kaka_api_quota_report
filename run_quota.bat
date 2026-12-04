@echo off
rem Double-click friendly launcher (pure ASCII, no encoding issues).
rem No args -> export: writes report\quota_export.csv and prints a recap.
rem Otherwise forwards all arguments to quota.ps1.
rem Only when a credential is invalid does it open that channel's login window.
powershell -ExecutionPolicy Bypass -NoProfile -File "%~dp0tools\run-interactive.ps1" %*
exit /b %ERRORLEVEL%
