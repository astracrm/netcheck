<# :
@echo off
setlocal
title AstraCRM network check
set "ASTRA_SELF=%~f0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$t=[IO.File]::ReadAllText($env:ASTRA_SELF,[Text.Encoding]::UTF8); & ([ScriptBlock]::Create($t))"
if errorlevel 1 pause
exit /b
#>

# ---------------------------------------------------------------------------
# Astra network check for Windows 10/11. Double-click the .cmd, nothing to
# install: uses only built-in Windows tools (PowerShell 5.1 + curl.exe).
# Collects what the hoster asked for (mtr -b equivalent, curl -vI with
# TLS 1.2 and default TLS) plus repeated probes to catch intermittent drops.
# Result: a .txt on the Desktop.
# ---------------------------------------------------------------------------

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

$Domain      = 'api.astracrm.pro'
$Target4     = '135.106.143.100'
$Target6     = '2a00:ab00:1403:7::100'
$RepeatHosts = @('https://api.astracrm.pro/health', 'https://my.astracrm.pro/', 'https://rt.astracrm.pro/')
$LoopControls = @('https://ya.ru/', 'https://selectel.ru/')
$Controls    = @('https://ya.ru/', 'https://www.gosuslugi.ru/', 'https://selectel.ru/', 'https://www.google.com/')
$MtrRounds   = 10

$stamp   = Get-Date -Format 'yyyyMMdd-HHmm'
$desktop = [Environment]::GetFolderPath('Desktop')
if (-not $desktop -or -not (Test-Path $desktop)) { $desktop = $env:USERPROFILE }
$OutFile = Join-Path $desktop "astra-netcheck-$stamp.txt"
[IO.File]::WriteAllText($OutFile, '', (New-Object Text.UTF8Encoding $true))
$Utf8 = New-Object Text.UTF8Encoding $false

function Log([string]$Text = '', [string]$Color = '') {
    if ($Color) { Write-Host $Text -ForegroundColor $Color } else { Write-Host $Text }
    [IO.File]::AppendAllText($OutFile, $Text + "`r`n", $Utf8)
}
function Section([string]$Title) {
    Log ''
    Log ('=' * 78) 'DarkGray'
    Log "== $Title" 'Cyan'
    Log ('=' * 78) 'DarkGray'
}
function Say([string]$Text) { Write-Host $Text -ForegroundColor Yellow }   # screen only

$CurlPath = $null
$c = Get-Command curl.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($c) { $CurlPath = $c.Source }

function Invoke-Curl([string[]]$CurlArgs, [int]$HardTimeoutSec = 90) {
    $quoted = foreach ($a in $CurlArgs) {
        if ($a -match '[\s"]') { '"' + ($a -replace '"', '\"') + '"' } else { $a }
    }
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $CurlPath
    $psi.Arguments = $quoted -join ' '
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = [Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync()
    $e = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($HardTimeoutSec * 1000)) { try { $p.Kill() } catch {} }
    $p.WaitForExit()
    [pscustomobject]@{ Code = $p.ExitCode; Out = $o.Result; Err = $e.Result; Cmd = 'curl.exe ' + $psi.Arguments }
}

function CurlHint([int]$Code) {
    switch ($Code) {
        0  { 'OK' }
        6  { 'DNS: имя не разрешилось' }
        7  { 'TCP: не удалось подключиться' }
        28 { 'TIMEOUT: соединение/ответ не пришли вовремя' }
        35 { 'TLS: сбой рукопожатия' }
        52 { 'пустой ответ от сервера' }
        56 { 'соединение оборвано при получении данных (RST)' }
        default { "curl exit $Code" }
    }
}

function Invoke-Mtr([string]$Target, [int]$Rounds, [int]$TimeoutMs = 1000, [int]$MaxHops = 30) {
    $ip   = [Net.IPAddress]::Parse($Target)
    $ping = New-Object Net.NetworkInformation.Ping
    $buf  = New-Object byte[] 32
    $hops = @{}
    $limit = $MaxHops
    for ($r = 1; $r -le $Rounds; $r++) {
        Write-Host ("   mtr {0}: проход {1}/{2}" -f $Target, $r, $Rounds) -ForegroundColor DarkGray
        $silent = 0
        $lastAnswered = 0
        for ($ttl = 1; $ttl -le $limit; $ttl++) {
            if (-not $hops.ContainsKey($ttl)) {
                $hops[$ttl] = @{ Sent = 0; Recv = 0; Last = $null; Rtts = New-Object Collections.Generic.List[double]; Addrs = New-Object Collections.Generic.List[string] }
            }
            $h = $hops[$ttl]
            $h.Sent++
            $opt = New-Object Net.NetworkInformation.PingOptions($ttl, $true)
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $reply = $null
            try { $reply = $ping.Send($ip, $TimeoutMs, $buf, $opt) } catch {}
            $sw.Stop()
            $st = if ($reply) { [string]$reply.Status } else { 'Error' }
            if ($st -eq 'Success' -or $st -eq 'TtlExpired' -or $st -eq 'TimeExceeded') {
                $ms = [double]$sw.Elapsed.TotalMilliseconds
                if ($st -eq 'Success' -and $reply.RoundtripTime -gt 0) { $ms = [double]$reply.RoundtripTime }
                $h.Recv++
                $h.Last = $ms
                $h.Rtts.Add($ms)
                $a = if ($reply.Address) { $reply.Address.ToString() } else { '?' }
                if (-not $h.Addrs.Contains($a)) { $h.Addrs.Add($a) }
                $silent = 0
                $lastAnswered = $ttl
                if ($st -eq 'Success') { $limit = $ttl; break }
            } else {
                $silent++
                if ($r -eq 1 -and $silent -ge 6) { $limit = $ttl; break }
            }
        }
        if ($r -eq 1 -and $lastAnswered -lt $limit) { $limit = [Math]::Min($MaxHops, $lastAnswered + 2) }
    }

    $ptr = @{}
    foreach ($k in $hops.Keys) {
        foreach ($a in $hops[$k].Addrs) {
            if (-not $ptr.ContainsKey($a)) {
                $n = Resolve-DnsName -Name $a -Type PTR -DnsOnly -QuickTimeout -ErrorAction SilentlyContinue |
                     Where-Object { $_.Type -eq 'PTR' } | Select-Object -First 1
                $ptr[$a] = if ($n) { $n.NameHost } else { $null }
            }
        }
    }

    Log ("Start: {0}   (ICMP, {1} проходов, аналог mtr -b -r -c {1})" -f (Get-Date -Format 'yyyy-MM-ddTHH:mm:sszzz'), $Rounds)
    if ($hops.ContainsKey(1) -and $hops[1].Addrs.Contains($Target)) {
        Log 'ВНИМАНИЕ: цель ответила уже на 1-м прыжке. Роутер клиента переписывает TTL (частая настройка для LTE-модемов), трассировка по этому пути недостоверна.' 'Yellow'
    }
    Log ('{0,-58} {1,6} {2,4} {3,7} {4,7} {5,7} {6,7} {7,6}' -f 'HOST: client', 'Loss%', 'Snt', 'Last', 'Avg', 'Best', 'Wrst', 'StDev')
    foreach ($ttl in ($hops.Keys | Sort-Object)) {
        if ($ttl -gt $limit) { continue }
        $h = $hops[$ttl]
        $loss = if ($h.Sent) { 100.0 * ($h.Sent - $h.Recv) / $h.Sent } else { 100 }
        if ($h.Addrs.Count -eq 0) {
            $name = '???'
            $last = ''; $avg = ''; $best = ''; $wrst = ''; $sd = ''
        } else {
            $a0 = $h.Addrs[0]
            $name = if ($ptr[$a0]) { "$($ptr[$a0]) ($a0)" } else { $a0 }
            $m = $h.Rtts | Measure-Object -Average -Minimum -Maximum
            $mean = $m.Average
            $var = 0.0
            foreach ($v in $h.Rtts) { $var += ($v - $mean) * ($v - $mean) }
            $sd   = '{0:N1}' -f [Math]::Sqrt($var / [Math]::Max(1, $h.Rtts.Count))
            $last = '{0:N1}' -f $h.Last
            $avg  = '{0:N1}' -f $mean
            $best = '{0:N1}' -f $m.Minimum
            $wrst = '{0:N1}' -f $m.Maximum
        }
        Log ('{0,-58} {1,5:N1}% {2,4} {3,7} {4,7} {5,7} {6,7} {7,6}' -f ("{0,3}.|-- {1}" -f $ttl, $name), $loss, $h.Sent, $last, $avg, $best, $wrst, $sd)
        for ($i = 1; $i -lt $h.Addrs.Count; $i++) {
            $ai = $h.Addrs[$i]
            $ni = if ($ptr[$ai]) { "$($ptr[$ai]) ($ai)" } else { $ai }
            Log ("        $ni")
        }
    }

    $okp = 0; $rtts = @()
    for ($i = 1; $i -le 10; $i++) {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $rp = $null
        try { $rp = $ping.Send($ip, $TimeoutMs) } catch {}
        $sw.Stop()
        if ($rp -and [string]$rp.Status -eq 'Success') {
            $okp++
            $rtts += $(if ($rp.RoundtripTime -gt 0) { [double]$rp.RoundtripTime } else { $sw.Elapsed.TotalMilliseconds })
        }
    }
    $pavg = if ($rtts.Count) { '{0:N1}' -f (($rtts | Measure-Object -Average).Average) } else { '-' }
    Log ("Прямой ping {0} (без ограничения TTL): ответов {1} из 10, среднее {2} мс" -f $Target, $okp, $pavg)
}

try {
    Clear-Host
    Say  'Проверка связи с AstraCRM'
    Say  '-------------------------------'
    Say  '1. ВЫКЛЮЧИТЕ VPN / прокси (если включены).'
    Say  '2. Подключитесь к тому интернету, где приложение не работает'
    Say  '   (например, раздайте мобильный интернет с телефона на этот компьютер).'
    Say  '3. Проверка идёт 3-8 минут. Не закрывайте окно.'
    Write-Host ''
    $how = Read-Host 'Какой интернет сейчас? 1: мобильный (раздача с телефона), 2: домашний/офисный, Enter: пропустить'
    $isp = Read-Host 'Оператор/провайдер (например: МТС, Билайн, Ростелеком), Enter: пропустить'
    $now = Read-Host 'Приложение AstraCRM Pro прямо сейчас работает? 1: да, 2: нет, 3: через раз, Enter: не знаю'
    $howTxt = switch ($how) { '1' { 'мобильный (раздача с телефона)' } '2' { 'домашний/офисный' } default { 'не указано' } }
    $nowTxt = switch ($now) { '1' { 'да' } '2' { 'нет' } '3' { 'через раз' } default { 'не знаю' } }
    if (-not $isp) { $isp = 'не указано' }

    Section 'Общее'
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    Log ("Время (локальное): {0}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz'))
    Log ("Время (UTC):       {0}" -f ((Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss')))
    if ($os) { Log ("Windows:           {0} {1}" -f $os.Caption, $os.Version) }
    Log ("Подключение:       $howTxt")
    Log ("Оператор (со слов): $isp")
    Log ("Приложение сейчас: $nowTxt")
    Log ("Цель:              $Domain -> $Target4 / $Target6")

    Section 'Публичный IP клиента (IPv4 и IPv6 отдельно)'
    $pub6ok = $false
    if ($CurlPath) {
        foreach ($p in @(
            @{ F = '-4'; Urls = @('https://ipinfo.io/json', 'https://ifconfig.co/json') },
            @{ F = '-6'; Urls = @('https://v6.ipinfo.io/json', 'https://ifconfig.co/json') }
        )) {
            $got = $false
            foreach ($u in $p.Urls) {
                $ipinfo = Invoke-Curl @($p.F, '-s', '--ssl-no-revoke', '-m', '10', $u)
                if ($ipinfo.Code -eq 0 -and $ipinfo.Out -match '"ip"') {
                    Log ("[{0}] {1}" -f $p.F, $u)
                    Log $ipinfo.Out.Trim()
                    $got = $true
                    break
                }
            }
            if (-not $got) { Log ("[{0}] не определён (exit {1}: {2})" -f $p.F, $ipinfo.Code, (CurlHint $ipinfo.Code)) }
            if ($p.F -eq '-6') { $pub6ok = $got }
        }
    }

    Section 'Сетевые адаптеры (активные) и прокси'
    $vpnRe = 'tap|tun|wintun|wireguard|vpn|openvpn|outline|amnezia|hiddify|sing-box|v2ray|xray|clash|nekoray|zerotier|tailscale|hamachi|radmin|warp|cloudflare'
    $vpnSeen = $false
    Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' } | ForEach-Object {
        $flag = ''
        if (("$($_.Name) $($_.InterfaceDescription)") -match $vpnRe) { $flag = '   <-- похоже на VPN'; $vpnSeen = $true }
        Log ("{0} | {1}{2}" -f $_.Name, $_.InterfaceDescription, $flag)
    }
    $route4 = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Sort-Object RouteMetric | Select-Object -First 1
    if ($route4) { Log ("Маршрут по умолчанию IPv4: через {0} ({1})" -f $route4.NextHop, $route4.InterfaceAlias) }
    foreach ($tgt in @($Target4, $Target6)) {
        $fr = @(Find-NetRoute -RemoteIPAddress $tgt -ErrorAction SilentlyContinue)
        $src = $fr | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_NetIPAddress' } | Select-Object -First 1
        $rt  = $fr | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_NetRoute' } | Select-Object -First 1
        if ($rt) { Log ("Фактический маршрут до {0}: интерфейс {1}, шлюз {2}, локальный адрес {3}" -f $tgt, $rt.InterfaceAlias, $rt.NextHop, $(if ($src) { $src.IPAddress } else { '?' })) }
        else { Log ("Фактический маршрут до {0}: нет" -f $tgt) }
    }
    $route6 = Get-NetRoute -DestinationPrefix '::/0' -ErrorAction SilentlyContinue | Where-Object { $_.NextHop -ne '::' } | Select-Object -First 1
    $hasV6 = ([bool]$route6) -or $pub6ok
    Log ("IPv6 маршрут по умолчанию: {0}" -f $(if ($route6) { "есть ($($route6.InterfaceAlias))" } else { 'нет' }))
    Log ("IPv6 у клиента: {0}" -f $(if ($hasV6) { 'есть - все проверки ниже идут отдельно по IPv4 и по IPv6' } else { 'нет - проверки только по IPv4' }))
    $ie = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
    if ($ie -and $ie.ProxyEnable -eq 1) { Log ("Системный прокси ВКЛЮЧЁН: {0}" -f $ie.ProxyServer) 'Red'; $vpnSeen = $true }
    else { Log 'Системный прокси: выключен' }
    if ($vpnSeen) {
        Write-Host ''
        Say 'Похоже, включён VPN или прокси. Результат будет неверным.'
        Say 'Выключите его и запустите проверку заново, или нажмите Enter, чтобы продолжить как есть.'
        [void](Read-Host)
    }

    Section "DNS: $Domain"
    foreach ($srv in @('', '77.88.8.8', '8.8.8.8')) {
        $label = if ($srv) { "сервер $srv" } else { 'системный DNS' }
        $params = @{ Name = $Domain; DnsOnly = $true; QuickTimeout = $true; ErrorAction = 'Stop' }
        if ($srv) { $params.Server = $srv }
        foreach ($t in @('A', 'AAAA')) {
            try {
                $res = Resolve-DnsName @params -Type $t | Where-Object { $_.Type -eq $t } | ForEach-Object { $_.IPAddress }
                Log ("{0,-16} {1,-4} {2}" -f $label, $t, (($res | Sort-Object -Unique) -join ', '))
            } catch { Log ("{0,-16} {1,-4} ОШИБКА: {2}" -f $label, $t, $_.Exception.Message) }
        }
    }

    Section "mtr -b $Target4  (IPv4)"
    Invoke-Mtr -Target $Target4 -Rounds $MtrRounds

    if ($hasV6) {
        Section "mtr -b $Target6  (IPv6)"
        Invoke-Mtr -Target $Target6 -Rounds $MtrRounds
    }

    $tcpTargets = @($Target4)
    if ($hasV6) { $tcpTargets += $Target6 }
    Section "TCP connect :443 и :80 (по 5 попыток)"
    foreach ($tgt in $tcpTargets) {
        $ipObj = [Net.IPAddress]::Parse($tgt)
        foreach ($port in 443, 80) {
            $line = @()
            for ($i = 1; $i -le 5; $i++) {
                $tc = New-Object Net.Sockets.TcpClient($ipObj.AddressFamily)
                $sw = [Diagnostics.Stopwatch]::StartNew()
                try {
                    $task = $tc.ConnectAsync($ipObj, $port)
                    if ($task.Wait(7000) -and $tc.Connected) { $line += ('{0:N0}ms' -f $sw.Elapsed.TotalMilliseconds) } else { $line += 'TIMEOUT' }
                } catch { $line += 'FAIL' }
                $tc.Close()
                Start-Sleep -Milliseconds 300
            }
            Log ("{0,-24} :{1,-4} {2}" -f $tgt, $port, ($line -join '  '))
        }
    }

    if (-not $CurlPath) {
        Section 'curl'
        Log 'curl.exe не найден (Windows старее 10 версии 1803). Тесты curl пропущены.' 'Red'
    } else {
        $fams = @('-4')
        if ($hasV6) { $fams += '-6' }
        $famName = @{ '-4' = 'IPv4'; '-6' = 'IPv6' }

        $tests = @()
        foreach ($f in $fams) {
            $tests += @{ T = "curl $f -vI --tlsv1.2 --tls-max 1.2 https://$Domain   ($($famName[$f]))"; A = @($f, '-vI', '--tlsv1.2', '--tls-max', '1.2', '--connect-timeout', '15', '-m', '30', "https://$Domain") }
            $tests += @{ T = "curl $f -vI https://$Domain   ($($famName[$f]))";                         A = @($f, '-vI', '--connect-timeout', '15', '-m', '30', "https://$Domain") }
        }
        foreach ($t in $tests) {
            Section $t.T
            $r = Invoke-Curl $t.A
            if ($r.Code -eq 35 -and $r.Err -match 'revocation|CRYPT_E') {
                Log $r.Cmd 'DarkGray'
                Log $r.Err.TrimEnd()
                Log ("exit code: {0} - Windows не смог проверить отзыв сертификата, повтор с --ssl-no-revoke" -f $r.Code) 'Yellow'
                $r = Invoke-Curl (@('--ssl-no-revoke') + $t.A)
            }
            Log $r.Cmd 'DarkGray'
            if ($r.Err) { Log $r.Err.TrimEnd() }
            if ($r.Out) { Log $r.Out.TrimEnd() }
            Log ("exit code: {0} ({1})" -f $r.Code, (CurlHint $r.Code)) $(if ($r.Code -eq 0) { 'Green' } else { 'Red' })
        }

        $wfmt = 'http=%{http_code} ip=%{remote_ip} lport=%{local_port} dns=%{time_namelookup}s tcp=%{time_connect}s tls=%{time_appconnect}s ttfb=%{time_starttransfer}s total=%{time_total}s bytes=%{size_download}'

        Section 'Повторные запросы (ловим "периодически не работает"): 10 кругов, контрольные сайты в каждом круге'
        $loopUrls = $RepeatHosts + $LoopControls
        $ok = @{}; $all = @{}
        for ($i = 1; $i -le 10; $i++) {
            Write-Host ("   круг {0}/10" -f $i) -ForegroundColor DarkGray
            foreach ($u in $loopUrls) {
                foreach ($f in $fams) {
                    $k = "$($famName[$f]) $u"
                    if (-not $all.ContainsKey($k)) { $all[$k] = 0; $ok[$k] = 0 }
                    $all[$k]++
                    $r = Invoke-Curl @($f, '-s', '-o', 'NUL', '--ssl-no-revoke', '--connect-timeout', '8', '-m', '12', '-w', $wfmt, $u)
                    if ($r.Code -eq 0) { $ok[$k]++ }
                    $ts = Get-Date -Format 'HH:mm:ss'
                    Log ("{0} {1} {2,-34} exit={3,-3} {4}  {5}" -f $ts, $famName[$f], $u, $r.Code, $r.Out, $(if ($r.Code -ne 0) { CurlHint $r.Code } else { '' })) $(if ($r.Code -eq 0) { '' } else { 'Red' })
                }
            }
            Start-Sleep -Seconds 2
        }
        Log ''
        foreach ($k in $all.Keys | Sort-Object) {
            Log ("Итого {0,-44} {1} из {2}" -f $k, $ok[$k], $all[$k]) $(if ($ok[$k] -eq $all[$k]) { 'Green' } else { 'Red' })
        }

        Section 'Скачивание крупного файла (обрыв на ~16 КБ = признак ТСПУ)'
        $idx = Invoke-Curl @('-4', '-s', '--ssl-no-revoke', '-m', '20', 'https://my.astracrm.pro/')
        if ($idx.Code -ne 0 -and $hasV6) { $idx = Invoke-Curl @('-6', '-s', '--ssl-no-revoke', '-m', '20', 'https://my.astracrm.pro/') }
        $asset = $null
        $mm = [regex]::Matches([string]$idx.Out, '/assets/[^"''\s]+?\.js')
        foreach ($m in $mm) { if ($m.Value -match 'vendor-[^/]+\.js$') { $asset = $m.Value; break } }
        if (-not $asset -and $mm.Count -gt 0) { $asset = $mm[0].Value }
        if ($asset) {
            $u = "https://my.astracrm.pro$asset"
            Log "URL: $u"
            foreach ($f in $fams) {
                for ($i = 1; $i -le 3; $i++) {
                    $r = Invoke-Curl @($f, '-s', '-o', 'NUL', '--ssl-no-revoke', '--connect-timeout', '10', '-m', '40', '-w', ($wfmt + ' speed=%{speed_download}B/s'), $u)
                    Log ("{0} #{1} exit={2} {3} {4}" -f $famName[$f], $i, $r.Code, $r.Out, $(if ($r.Code -ne 0) { CurlHint $r.Code } else { '' })) $(if ($r.Code -eq 0) { '' } else { 'Red' })
                }
            }
        } else {
            Log ("Не удалось получить страницу my.astracrm.pro (exit {0}: {1})" -f $idx.Code, (CurlHint $idx.Code)) 'Red'
        }

        Section 'Контроль: другие сайты с этого же подключения'
        foreach ($u in $Controls) {
            foreach ($f in $fams) {
                $r = Invoke-Curl @($f, '-s', '-o', 'NUL', '--ssl-no-revoke', '--connect-timeout', '8', '-m', '12', '-w', $wfmt, $u)
                Log ("{0} {1,-28} exit={2,-3} {3}  {4}" -f $famName[$f], $u, $r.Code, $r.Out, $(if ($r.Code -ne 0) { CurlHint $r.Code } else { '' })) $(if ($r.Code -eq 0) { '' } else { 'Red' })
            }
        }
    }

    Section 'Готово'
    Log ("Завершено: {0}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz'))
    Write-Host ''
    Write-Host 'ГОТОВО. Файл с результатом:' -ForegroundColor Green
    Write-Host "   $OutFile" -ForegroundColor Green
    Write-Host 'Отправьте этот файл в поддержку AstraCRM.' -ForegroundColor Green
    Start-Process explorer.exe -ArgumentList "/select,`"$OutFile`""
    Start-Process notepad.exe -ArgumentList "`"$OutFile`""
} catch {
    Write-Host ''
    Write-Host ("Ошибка: {0}" -f $_) -ForegroundColor Red
    try { Log ("SCRIPT ERROR: {0}`r`n{1}" -f $_, $_.ScriptStackTrace) } catch {}
    Write-Host "Отправьте файл $OutFile и скриншот этого окна в поддержку AstraCRM." -ForegroundColor Yellow
}
Write-Host ''
[void](Read-Host 'Нажмите Enter, чтобы закрыть окно')
