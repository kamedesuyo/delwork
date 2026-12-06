$ErrorActionPreference = 'Stop'

function Start-DelWorkTray {
    Start-Process -FilePath (Join-Path $PSScriptRoot 'delWork-tray.exe') -WindowStyle Hidden
}

if ($MyInvocation.InvocationName -ne '.') { Start-DelWorkTray }
