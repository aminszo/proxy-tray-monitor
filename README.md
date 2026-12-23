# Proxy Tray Monitor

Tray icons (next to the clock) showing the live status of local proxies — by default 127.0.0.1:10808 and 127.0.0.1:10901.

- Green: connected (hover for latency) / Orange: slow / Red: proxy up, no internet / Gray: nothing listening
- Each check sends a real request through the proxy (SOCKS5, HTTP or mixed, auto-detected)

Run: double-click `Start-ProxyMonitor.vbs` (no console window).
Right-click an icon for **Settings...**, Check now, Notify on change, Exit. Double-click an icon also opens Settings.

## Settings
Proxies (port + icon label), check interval (default 5 s), slow threshold, check timeout, test URL,
notifications, and Start with Windows. They are saved to `settings.json` next to the script
(not in git); delete it to go back to the defaults at the top of `ProxyMonitor.ps1`.

Start with Windows can also be set from a terminal: `Install-Startup.ps1` (add) or `Install-Startup.ps1 -Remove`.
