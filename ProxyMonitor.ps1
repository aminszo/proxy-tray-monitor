# ProxyMonitor.ps1 — shows the live status of local proxies as tray icons (next to the clock).
#   Green  = proxy is up AND the internet works through it (tooltip shows latency)
#   Orange = works but slow
#   Red    = proxy program is running, but no internet through it
#   Gray   = nothing is listening on the port (proxy program closed)
# Works with SOCKS5, HTTP, and v2rayN "mixed" ports (auto-detected).
#
# Settings: right-click an icon > Settings... (or double-click an icon).
# They are saved to settings.json next to this script; the defaults below are used when it is missing.

$ErrorActionPreference = 'Stop'

$AppDir       = $PSScriptRoot
$SettingsPath = Join-Path $AppDir 'settings.json'
$StartupLnk   = Join-Path ([Environment]::GetFolderPath('Startup')) 'Proxy Tray Monitor.lnk'

$Defaults = [ordered]@{
    Proxies         = @(@{ Port = 10808; Label = '08' }, @{ Port = 10901; Label = '01' })
    IntervalSeconds = 5
    SlowMs          = 1500
    TimeoutMs       = 6000
    TestUrl         = 'http://www.gstatic.com/generate_204'
    Notify          = $true
}

# ---------------- settings file ----------------
function Get-Settings {
    $s = [pscustomobject]$Defaults
    if (Test-Path $SettingsPath) {
        try {
            $j = Get-Content $SettingsPath -Raw | ConvertFrom-Json
            foreach ($k in 'IntervalSeconds', 'SlowMs', 'TimeoutMs', 'TestUrl', 'Notify') {
                if ($null -ne $j.$k) { $s.$k = $j.$k }
            }
            if ($j.Proxies) { $s.Proxies = @($j.Proxies | ForEach-Object { @{ Port = [int]$_.Port; Label = [string]$_.Label } }) }
        } catch {}
    }
    return $s
}

function Save-Settings($s) {
    [ordered]@{
        Proxies         = @($s.Proxies | ForEach-Object { [ordered]@{ Port = $_.Port; Label = $_.Label } })
        IntervalSeconds = $s.IntervalSeconds
        SlowMs          = $s.SlowMs
        TimeoutMs       = $s.TimeoutMs
        TestUrl         = $s.TestUrl
        Notify          = $s.Notify
    } | ConvertTo-Json -Depth 4 | Set-Content -Encoding UTF8 $SettingsPath
}

function Set-Startup([bool]$on) {
    if ($on) {
        $sc = (New-Object -ComObject WScript.Shell).CreateShortcut($StartupLnk)
        $sc.TargetPath = "$env:WINDIR\System32\wscript.exe"
        $sc.Arguments = '"' + (Join-Path $AppDir 'Start-ProxyMonitor.vbs') + '"'
        $sc.WorkingDirectory = $AppDir
        $sc.Save()
    } elseif (Test-Path $StartupLnk) {
        Remove-Item $StartupLnk
    }
}

# ---------------- the check (runs in a background runspace) ----------------
$checkScript = {
    param($Port, $TestHost, $TestPath, $DestPort, $TimeoutMs)

    function Read-Exact($stream, [int]$n) {
        $buf = New-Object byte[] $n; $got = 0
        while ($got -lt $n) {
            $r = $stream.Read($buf, $got, $n - $got)
            if ($r -le 0) { throw 'closed' }
            $got += $r
        }
        return ,$buf
    }
    function Open-Conn {
        $c = New-Object System.Net.Sockets.TcpClient
        $ar = $c.BeginConnect('127.0.0.1', $Port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne(1500)) { $c.Close(); return $null }
        try { $c.EndConnect($ar) } catch { $c.Close(); return $null }
        $c.ReceiveTimeout = $TimeoutMs; $c.SendTimeout = $TimeoutMs
        return $c
    }
    function Read-HttpStatus($stream) {
        $sb = New-Object System.Text.StringBuilder
        $one = New-Object byte[] 1
        while ($sb.Length -lt 200) {
            if ($stream.Read($one, 0, 1) -le 0) { break }
            $ch = [char]$one[0]
            if ($ch -eq "`n") { break }
            [void]$sb.Append($ch)
        }
        return $sb.ToString().Trim()
    }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $c = Open-Conn
    if (-not $c) { return @{ State = 'Down'; Ms = 0; Info = 'nothing listening on the port' } }

    $hostHeader = if ($DestPort -eq 80) { $TestHost } else { "${TestHost}:$DestPort" }
    $request = "GET {0} HTTP/1.1`r`nHost: $hostHeader`r`nConnection: close`r`n`r`n"
    try {
        $s = $c.GetStream()
        # try SOCKS5 first
        $s.Write([byte[]](5, 1, 0), 0, 3)
        $hello = Read-Exact $s 2
        if ($hello[0] -eq 5) {
            if ($hello[1] -ne 0) { throw 'SOCKS auth required' }
            $h = [Text.Encoding]::ASCII.GetBytes($TestHost)
            $req = [byte[]](@(5, 1, 0, 3, $h.Length) + $h + @(($DestPort -shr 8), ($DestPort -band 255)))
            $s.Write($req, 0, $req.Length)
            $rep = Read-Exact $s 4
            if ($rep[1] -ne 0) { throw "SOCKS connect failed ($($rep[1]))" }
            switch ($rep[3]) {
                1 { $null = Read-Exact $s 6 }
                4 { $null = Read-Exact $s 18 }
                3 { $l = (Read-Exact $s 1)[0]; $null = Read-Exact $s ($l + 2) }
            }
            $b = [Text.Encoding]::ASCII.GetBytes(($request -f $TestPath))
        } else {
            # not SOCKS: treat as an HTTP proxy on a fresh connection
            $c.Close(); $c = Open-Conn
            if (-not $c) { throw 'reconnect failed' }
            $s = $c.GetStream()
            $b = [Text.Encoding]::ASCII.GetBytes(($request -f "http://$hostHeader$TestPath"))
        }
        $s.Write($b, 0, $b.Length)
        $status = Read-HttpStatus $s
        $sw.Stop()
        if ($status -match '^HTTP/\d(\.\d)?\s+(2\d\d|3\d\d)') {
            return @{ State = 'Up'; Ms = [int]$sw.ElapsedMilliseconds; Info = '' }
        }
        return @{ State = 'NoNet'; Ms = 0; Info = $(if ($status) { $status } else { 'no response' }) }
    } catch {
        return @{ State = 'NoNet'; Ms = 0; Info = $_.Exception.Message }
    } finally {
        if ($c) { $c.Close() }
    }
}

# ---------------- icons ----------------
function New-StatusIcon([string]$label, [System.Drawing.Color]$color) {
    $bmp = New-Object System.Drawing.Bitmap 32, 32
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.TextRenderingHint = 'AntiAliasGridFit'
    $brush = New-Object System.Drawing.SolidBrush $color
    $g.FillEllipse($brush, 0, 0, 31, 31)
    $size = if ($label.Length -ge 3) { 10 } else { 13 }
    $font = New-Object System.Drawing.Font('Segoe UI', $size, [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
    $sf = New-Object System.Drawing.StringFormat
    $sf.Alignment = 'Center'; $sf.LineAlignment = 'Center'
    $g.DrawString($label, $font, [System.Drawing.Brushes]::White, (New-Object System.Drawing.RectangleF(0, 1, 32, 32)), $sf)
    $hIcon = $bmp.GetHicon()
    $icon = [System.Drawing.Icon]::FromHandle($hIcon).Clone()
    [void][PM.Native]::DestroyIcon($hIcon)
    $g.Dispose(); $bmp.Dispose(); $brush.Dispose(); $font.Dispose()
    return $icon
}

# ---------------- settings window ----------------
function Show-SettingsDialog($cur) {
    $f = New-Object System.Windows.Forms.Form
    $f.Text = 'Proxy Monitor - Settings'
    $f.Font = New-Object System.Drawing.Font('Segoe UI', 9)
    $f.AutoScaleMode = 'Font'
    $f.ClientSize = New-Object System.Drawing.Size(430, 440)
    $f.FormBorderStyle = 'FixedDialog'
    $f.MaximizeBox = $false; $f.MinimizeBox = $false
    $f.StartPosition = 'CenterScreen'
    $f.TopMost = $true

    function Add-Label($text, $x, $y) {
        $l = New-Object System.Windows.Forms.Label
        $l.Text = $text; $l.AutoSize = $true; $l.Location = New-Object System.Drawing.Point($x, $y)
        $f.Controls.Add($l)
    }
    function Add-Number($val, $min, $max, $x, $y) {
        $n = New-Object System.Windows.Forms.NumericUpDown
        $n.Minimum = $min; $n.Maximum = $max; $n.Value = [Math]::Min($max, [Math]::Max($min, $val))
        $n.Location = New-Object System.Drawing.Point($x, $y); $n.Width = 90
        $f.Controls.Add($n); return $n
    }

    Add-Label 'Proxies (127.0.0.1). Label = text on the icon, up to 3 characters.' 12 12
    $grid = New-Object System.Windows.Forms.DataGridView
    $grid.Location = New-Object System.Drawing.Point(12, 34)
    $grid.Size = New-Object System.Drawing.Size(406, 150)
    $grid.AllowUserToAddRows = $true
    $grid.AllowUserToResizeRows = $false
    $grid.RowHeadersWidth = 30
    $grid.AutoSizeColumnsMode = 'Fill'
    $grid.BackgroundColor = [System.Drawing.SystemColors]::Window
    [void]$grid.Columns.Add('Port', 'Port')
    [void]$grid.Columns.Add('Label', 'Label')
    $grid.Columns['Label'].MaxInputLength = 3
    foreach ($p in $cur.Proxies) { [void]$grid.Rows.Add([string]$p.Port, $p.Label) }
    $f.Controls.Add($grid)
    Add-Label 'Select a row and press Delete to remove it. Type in the last row to add one.' 12 188

    Add-Label 'Check every (seconds):' 12 222;          $nInt  = Add-Number $cur.IntervalSeconds 1 600 230 220
    Add-Label 'Slow (orange) above (ms):' 12 254;       $nSlow = Add-Number $cur.SlowMs 100 60000 230 252
    Add-Label 'Give up a check after (ms):' 12 286;     $nTo   = Add-Number $cur.TimeoutMs 1000 60000 230 284

    Add-Label 'Test URL (http only):' 12 318
    $tUrl = New-Object System.Windows.Forms.TextBox
    $tUrl.Text = $cur.TestUrl; $tUrl.Location = New-Object System.Drawing.Point(150, 315); $tUrl.Width = 268
    $f.Controls.Add($tUrl)

    $cNotify = New-Object System.Windows.Forms.CheckBox
    $cNotify.Text = 'Show a notification when a proxy connects or disconnects'
    $cNotify.AutoSize = $true; $cNotify.Checked = [bool]$cur.Notify
    $cNotify.Location = New-Object System.Drawing.Point(12, 350)
    $f.Controls.Add($cNotify)

    $cStart = New-Object System.Windows.Forms.CheckBox
    $cStart.Text = 'Start with Windows'
    $cStart.AutoSize = $true; $cStart.Checked = (Test-Path $StartupLnk)
    $cStart.Location = New-Object System.Drawing.Point(12, 376)
    $f.Controls.Add($cStart)

    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'Save'; $ok.Location = New-Object System.Drawing.Point(262, 405); $ok.Width = 75
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Cancel'; $cancel.Location = New-Object System.Drawing.Point(343, 405); $cancel.Width = 75
    $cancel.DialogResult = 'Cancel'
    $f.Controls.Add($ok); $f.Controls.Add($cancel)
    $f.AcceptButton = $ok; $f.CancelButton = $cancel

    $result = @{ Value = $null }
    $ok.add_Click({
        $proxies = @()
        foreach ($row in $grid.Rows) {
            if ($row.IsNewRow) { continue }
            $portText = [string]$row.Cells['Port'].Value
            $label = ([string]$row.Cells['Label'].Value).Trim()
            if (-not $portText.Trim() -and -not $label) { continue }
            $port = 0
            if (-not [int]::TryParse($portText.Trim(), [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
                [void][System.Windows.Forms.MessageBox]::Show($f, "Port '$portText' is not valid (1-65535).", 'Settings'); return
            }
            if (-not $label) { $label = ([string]$port).Substring([Math]::Max(0, ([string]$port).Length - 2)) }
            $proxies += @{ Port = $port; Label = $label }
        }
        if ($proxies.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show($f, 'Add at least one proxy.', 'Settings'); return }
        $u = $null
        if (-not [uri]::TryCreate($tUrl.Text.Trim(), 'Absolute', [ref]$u) -or $u.Scheme -ne 'http') {
            [void][System.Windows.Forms.MessageBox]::Show($f, 'Test URL must be a full http:// address.', 'Settings'); return
        }
        $result.Value = [pscustomobject]@{
            Proxies = $proxies; IntervalSeconds = [int]$nInt.Value; SlowMs = [int]$nSlow.Value
            TimeoutMs = [int]$nTo.Value; TestUrl = $u.AbsoluteUri; Notify = $cNotify.Checked
            StartWithWindows = $cStart.Checked
        }
        $f.DialogResult = 'OK'
        $f.Close()
    })

    [void]$f.ShowDialog()
    $f.Dispose()
    return $result.Value
}

# =====================================================================
if ($env:PROXYMONITOR_NO_RUN) { return }   # lets tests load the functions above without starting the app

# one instance only
$created = $false
$mutex = New-Object System.Threading.Mutex($true, 'Local\ProxyTrayMonitor', [ref]$created)
if (-not $created) { exit }

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type -Namespace PM -Name Native -MemberDefinition '[DllImport("user32.dll")] public static extern bool DestroyIcon(System.IntPtr h);'
[System.Windows.Forms.Application]::EnableVisualStyles()

$colors = @{
    Up    = [System.Drawing.Color]::FromArgb(22, 163, 74)
    Slow  = [System.Drawing.Color]::FromArgb(234, 138, 0)
    NoNet = [System.Drawing.Color]::FromArgb(220, 38, 38)
    Down  = [System.Drawing.Color]::FromArgb(110, 110, 110)
    Wait  = [System.Drawing.Color]::FromArgb(70, 110, 200)
}
$stateText = @{ Up = 'Connected'; Slow = 'Connected (slow)'; NoNet = 'No internet'; Down = 'Proxy not running'; Wait = 'Checking...' }

$script:cfg = Get-Settings
$script:items = @()
$script:last = [datetime]::MinValue
$script:settingsOpen = $false

$pool = [RunspaceFactory]::CreateRunspacePool(1, 16)
$pool.Open()

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miSettings = $menu.Items.Add('Settings...')
$miSettings.Font = New-Object System.Drawing.Font($miSettings.Font, [System.Drawing.FontStyle]::Bold)
$miCheck = $menu.Items.Add('Check now')
$miNotify = $menu.Items.Add('Notify on change')
[void]$menu.Items.Add('-')
$miExit = $menu.Items.Add('Exit')

function Set-ItemIcon($it, $state) {
    $old = $it.Icon.Icon
    $it.Icon.Icon = New-StatusIcon $it.Label $colors[$state]
    if ($old) { $old.Dispose() }
}

# Creates/updates one tray icon per configured proxy. Existing icons are reused so
# Windows keeps them where you pinned them on the taskbar.
function Sync-Items {
    $want = @($script:cfg.Proxies)
    $new = @()
    for ($i = 0; $i -lt $want.Count; $i++) {
        if ($i -lt $script:items.Count) {
            $it = $script:items[$i]
            if ($it.Ps) { [void]$it.Ps.BeginStop($null, $null); $it.Ps = $null }
        } else {
            $ni = New-Object System.Windows.Forms.NotifyIcon
            $ni.ContextMenuStrip = $menu
            $ni.add_MouseDoubleClick({ Open-Settings })
            $it = [pscustomobject]@{ Port = 0; Label = ''; Icon = $ni; State = 'Wait'; Ps = $null; Handle = $null }
        }
        $it.Port = [int]$want[$i].Port
        $it.Label = [string]$want[$i].Label
        $it.State = 'Wait'
        Set-ItemIcon $it 'Wait'
        $it.Icon.Text = "Proxy $($it.Port): checking..."
        $it.Icon.Visible = $true
        $new += $it
    }
    for ($i = $want.Count; $i -lt $script:items.Count; $i++) {
        $it = $script:items[$i]
        if ($it.Ps) { [void]$it.Ps.BeginStop($null, $null) }
        $it.Icon.Visible = $false
        if ($it.Icon.Icon) { $it.Icon.Icon.Dispose() }
        $it.Icon.Dispose()
    }
    $script:items = $new
    $miNotify.Checked = [bool]$script:cfg.Notify
    $script:last = [datetime]::MinValue
}

function Set-ItemState($it, $res) {
    $state = $res.State
    if ($state -eq 'Up' -and $res.Ms -gt $script:cfg.SlowMs) { $state = 'Slow' }
    $tip = "Proxy $($it.Port): $($stateText[$state])"
    if ($state -in 'Up', 'Slow') { $tip += " - $($res.Ms) ms" }
    elseif ($res.Info) { $tip += " ($($res.Info))" }
    if ($tip.Length -gt 63) { $tip = $tip.Substring(0, 63) }
    $it.Icon.Text = $tip

    if ($state -ne $it.State) {
        $wasGood = $it.State -in 'Up', 'Slow'
        $isGood  = $state -in 'Up', 'Slow'
        Set-ItemIcon $it $state
        if ($script:cfg.Notify -and $it.State -ne 'Wait' -and $wasGood -ne $isGood) {
            $it.Icon.ShowBalloonTip(3000, "Proxy $($it.Port)", $stateText[$state],
                $(if ($isGood) { 'Info' } else { 'Warning' }))
        }
        $it.State = $state
    }
}

function Open-Settings {
    if ($script:settingsOpen) { return }
    $script:settingsOpen = $true
    try {
        $r = Show-SettingsDialog $script:cfg
        if ($r) {
            try { Set-Startup $r.StartWithWindows } catch {
                [void][System.Windows.Forms.MessageBox]::Show("Could not change Start with Windows: $($_.Exception.Message)", 'Proxy Monitor')
            }
            $r.PSObject.Properties.Remove('StartWithWindows')
            $script:cfg = $r
            Save-Settings $script:cfg
            Sync-Items
        }
    } finally { $script:settingsOpen = $false }
}

$miSettings.add_Click({ Open-Settings })
$miCheck.add_Click({ $script:last = [datetime]::MinValue })
$miNotify.add_Click({
    $script:cfg.Notify = -not $script:cfg.Notify
    $miNotify.Checked = $script:cfg.Notify
    Save-Settings $script:cfg
})

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 500
$timer.add_Tick({
    # collect finished results
    foreach ($it in $script:items) {
        if ($it.Ps -and $it.Handle.IsCompleted) {
            try { $r = $it.Ps.EndInvoke($it.Handle); if ($r) { Set-ItemState $it $r[0] } } catch {}
            $it.Ps.Dispose(); $it.Ps = $null
        }
    }
    # start new checks every IntervalSeconds
    if (([datetime]::Now - $script:last).TotalSeconds -ge $script:cfg.IntervalSeconds) {
        $script:last = [datetime]::Now
        $u = [uri]$script:cfg.TestUrl
        foreach ($it in $script:items) {
            if ($it.Ps) { continue }   # previous check still running
            $ps = [PowerShell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript($checkScript).AddArgument($it.Port).AddArgument($u.Host).AddArgument($u.PathAndQuery).AddArgument($u.Port).AddArgument([int]$script:cfg.TimeoutMs)
            $it.Ps = $ps
            $it.Handle = $ps.BeginInvoke()
        }
    }
})

$miExit.add_Click({
    $timer.Stop()
    foreach ($it in $script:items) { $it.Icon.Visible = $false; $it.Icon.Dispose() }
    $pool.Close()
    [System.Windows.Forms.Application]::Exit()
})

Sync-Items
$timer.Start()
[System.Windows.Forms.Application]::Run()
$mutex.ReleaseMutex()
