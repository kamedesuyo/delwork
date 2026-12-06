@echo off
powershell.exe -NoProfile -File "%~dp0delWork.ps1" %*
exit /b %ERRORLEVEL%
