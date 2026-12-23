# Adds (or with -Remove, deletes) a Startup shortcut so the monitor runs when you sign in.
param([switch]$Remove)
$lnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'Proxy Tray Monitor.lnk'
if ($Remove) { Remove-Item $lnk -ErrorAction SilentlyContinue; "Removed: $lnk"; return }
$vbs = Join-Path $PSScriptRoot 'Start-ProxyMonitor.vbs'
$s = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk)
$s.TargetPath = "$env:WINDIR\System32\wscript.exe"
$s.Arguments = "`"$vbs`""
$s.WorkingDirectory = $PSScriptRoot
$s.Save()
"Created: $lnk -> $vbs"
