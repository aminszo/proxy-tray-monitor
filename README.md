# Proxy Tray Monitor

Two tray icons (next to the clock) showing live status of local proxies 127.0.0.1:10808 and 127.0.0.1:10901.

- Green: connected (hover for latency) / Orange: slow / Red: proxy up, no internet / Gray: nothing listening
- Each check sends a real request through the proxy (SOCKS5, HTTP or mixed, auto-detected)
- Settings (ports, labels, interval) are at the top of `ProxyMonitor.ps1`

Run: double-click `Start-ProxyMonitor.vbs` (no console window). Exit: right-click an icon > Exit.
Autostart: a shortcut to `Start-ProxyMonitor.vbs` in `shell:startup`.
