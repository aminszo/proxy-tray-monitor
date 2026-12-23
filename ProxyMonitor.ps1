# ProxyMonitor.ps1 — shows the live status of local proxies as tray icons (next to the clock).
#   Green  = proxy is up AND the internet works through it (tooltip shows latency)
#   Orange = works but slow
#   Red    = proxy program is running, but no internet through it
#   Gray   = nothing is listening on the port (proxy program closed)
# Works with SOCKS5, HTTP, and v2rayN "mixed" ports (auto-detected).

# ---------------- settings ----------------
$Proxies = @(
    @{ Port = 10808; Label = '08' },
    @{ Port = 10901; Label = '01' }
)
$IntervalSeconds = 3          # how often to check
$SlowMs          = 1500       # above this latency the icon turns orange
$TimeoutMs       = 6000       # give up on one check after this
$TestHost        = 'www.gstatic.com'
$TestPath        = '/generate_204'
$Notify          = $true      # show a Windows notification when a state changes
# ------------------------------------------

$ErrorActionPreference = 'Stop'

# one instance only
$created = $false
$mutex = New-Object System.Threading.Mutex($true, 'Local\ProxyTrayMonitor', [ref]$created)
if (-not $created) { exit }

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type -Namespace PM -Name Native -MemberDefinition '[DllImport("user32.dll")] public static extern bool DestroyIcon(System.IntPtr h);'

# --- the check, run in a background runspace so the tray never freezes ---
$checkScript = {
    param($Port, $TestHost, $TestPath, $TimeoutMs)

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

    $request = "GET {0} HTTP/1.1`r`nHost: {1}`r`nConnection: close`r`n`r`n"
    try {
        $s = $c.GetStream()
        # try SOCKS5 first
        $s.Write([byte[]](5,1,0), 0, 3)
        $hello = Read-Exact $s 2
        if ($hello[0] -eq 5) {
            if ($hello[1] -ne 0) { throw 'SOCKS auth required' }
            $h = [Text.Encoding]::ASCII.GetBytes($TestHost)
            $req = [byte[]](@(5,1,0,3,$h.Length) + $h + @(0,80))
            $s.Write($req, 0, $req.Length)
            $rep = Read-Exact $s 4
            if ($rep[1] -ne 0) { throw "SOCKS connect failed ($($rep[1]))" }
            switch ($rep[3]) { 1 { $null = Read-Exact $s 6 } 4 { $null = Read-Exact $s 18 }
                               3 { $l = (Read-Exact $s 1)[0]; $null = Read-Exact $s ($l + 2) } }
            $b = [Text.Encoding]::ASCII.GetBytes(($request -f $TestPath, $TestHost))
        } else {
            # not SOCKS: treat as an HTTP proxy on a fresh connection
            $c.Close(); $c = Open-Conn
            if (-not $c) { throw 'reconnect failed' }
            $s = $c.GetStream()
            $b = [Text.Encoding]::ASCII.GetBytes(($request -f "http://$TestHost$TestPath", $TestHost))
        }
        $s.Write($b, 0, $b.Length)
        $status = Read-HttpStatus $s
        $sw.Stop()
        if ($status -match '^HTTP/\d\.\d\s+(204|200)') {
            return @{ State = 'Up'; Ms = [int]$sw.ElapsedMilliseconds; Info = '' }
        }
        return @{ State = 'NoNet'; Ms = 0; Info = $(if ($status) { $status } else { 'no response' }) }
    } catch {
        return @{ State = 'NoNet'; Ms = 0; Info = $_.Exception.Message }
    } finally {
        if ($c) { $c.Close() }
    }
}

# --- icon drawing ---
function New-StatusIcon([string]$label, [System.Drawing.Color]$color) {
    $bmp = New-Object System.Drawing.Bitmap 32, 32
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.TextRenderingHint = 'AntiAliasGridFit'
    $brush = New-Object System.Drawing.SolidBrush $color
    $g.FillEllipse($brush, 0, 0, 31, 31)
    $font = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
    $sf = New-Object System.Drawing.StringFormat
    $sf.Alignment = 'Center'; $sf.LineAlignment = 'Center'
    $g.DrawString($label, $font, [System.Drawing.Brushes]::White, (New-Object System.Drawing.RectangleF(0, 1, 32, 32)), $sf)
    $hIcon = $bmp.GetHicon()
    $icon = [System.Drawing.Icon]::FromHandle($hIcon).Clone()
    [void][PM.Native]::DestroyIcon($hIcon)
    $g.Dispose(); $bmp.Dispose(); $brush.Dispose(); $font.Dispose()
    return $icon
}

$colors = @{
    Up    = [System.Drawing.Color]::FromArgb(22, 163, 74)
    Slow  = [System.Drawing.Color]::FromArgb(234, 138, 0)
    NoNet = [System.Drawing.Color]::FromArgb(220, 38, 38)
    Down  = [System.Drawing.Color]::FromArgb(110, 110, 110)
    Wait  = [System.Drawing.Color]::FromArgb(70, 110, 200)
}
$stateText = @{ Up = 'Connected'; Slow = 'Connected (slow)'; NoNet = 'No internet'; Down = 'Proxy not running'; Wait = 'Checking...' }

# --- build one tray icon per proxy ---
$pool = [RunspaceFactory]::CreateRunspacePool(1, $Proxies.Count)
$pool.Open()
$items = @()
foreach ($p in $Proxies) {
    $ni = New-Object System.Windows.Forms.NotifyIcon
    $ni.Icon = New-StatusIcon $p.Label $colors.Wait
    $ni.Text = "Proxy $($p.Port): checking..."
    $ni.Visible = $true
    $items += [pscustomobject]@{ Port = $p.Port; Label = $p.Label; Icon = $ni; State = 'Wait'; Ps = $null; Handle = $null }
}

$exit = {
    $timer.Stop()
    foreach ($it in $items) { $it.Icon.Visible = $false; $it.Icon.Dispose() }
    $pool.Close()
    [System.Windows.Forms.Application]::Exit()
}

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miNotify = $menu.Items.Add('Notify on change')
$miNotify.Checked = $Notify
$miNotify.add_Click({ $script:Notify = -not $script:Notify; $miNotify.Checked = $script:Notify })
[void]$menu.Items.Add('-')
$menu.Items.Add('Exit').add_Click($exit) | Out-Null
foreach ($it in $items) { $it.Icon.ContextMenuStrip = $menu }

function Set-ItemState($it, $res) {
    $state = $res.State
    if ($state -eq 'Up' -and $res.Ms -gt $SlowMs) { $state = 'Slow' }
    $tip = "Proxy $($it.Port): $($stateText[$state])"
    if ($state -in 'Up', 'Slow') { $tip += " - $($res.Ms) ms" }
    elseif ($res.Info) { $tip += " ($($res.Info))" }
    if ($tip.Length -gt 63) { $tip = $tip.Substring(0, 63) }
    $it.Icon.Text = $tip

    $wasGood = $it.State -in 'Up', 'Slow'
    $isGood  = $state -in 'Up', 'Slow'
    if ($state -ne $it.State) {
        $old = $it.Icon.Icon
        $it.Icon.Icon = New-StatusIcon $it.Label $colors[$state]
        if ($old) { $old.Dispose() }
        if ($script:Notify -and $it.State -ne 'Wait' -and $wasGood -ne $isGood) {
            $it.Icon.ShowBalloonTip(3000, "Proxy $($it.Port)", $stateText[$state],
                $(if ($isGood) { 'Info' } else { 'Warning' }))
        }
        $it.State = $state
    }
}

$tick = {
    foreach ($it in $items) {
        if ($it.Ps -and $it.Handle.IsCompleted) {
            try { $r = $it.Ps.EndInvoke($it.Handle); if ($r) { Set-ItemState $it $r[0] } } catch {}
            $it.Ps.Dispose(); $it.Ps = $null
        }
        if (-not $it.Ps) {
            $ps = [PowerShell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript($checkScript).AddArgument($it.Port).AddArgument($TestHost).AddArgument($TestPath).AddArgument($TimeoutMs)
            $it.Ps = $ps
            $it.Handle = $ps.BeginInvoke()
        }
    }
}

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 500
$script:last = [datetime]::MinValue
$timer.add_Tick({
    # collect finished results quickly, start new checks every $IntervalSeconds
    foreach ($it in $items) {
        if ($it.Ps -and $it.Handle.IsCompleted) {
            try { $r = $it.Ps.EndInvoke($it.Handle); if ($r) { Set-ItemState $it $r[0] } } catch {}
            $it.Ps.Dispose(); $it.Ps = $null
        }
    }
    if (([datetime]::Now - $script:last).TotalSeconds -ge $IntervalSeconds) {
        $script:last = [datetime]::Now
        & $tick
    }
})
$timer.Start()

[System.Windows.Forms.Application]::Run()
$mutex.ReleaseMutex()
