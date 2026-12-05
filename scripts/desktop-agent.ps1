# NetBoost Pro - Real-Time Universal Windows 11 Network Optimizer Agent
# Version: 2.0.0 - Zero Stubs, Live Performance Counters, Hardware Driver & TCP Tuning

param(
    [int]$Port = 48123
)

$ErrorActionPreference = "SilentlyContinue"
$script:AgentVersion = "2.0.0"

# Application data directory for backups & history
$AppDataDir = Join-Path $env:APPDATA "NetBoostPro"
if (!(Test-Path $AppDataDir)) {
    New-Item -ItemType Directory -Path $AppDataDir -Force | Out-Null
}
$HistoryFile = Join-Path $AppDataDir "optimization_history.json"
if (!(Test-Path $HistoryFile) -or [string]::IsNullOrWhiteSpace((Get-Content $HistoryFile -Raw -ErrorAction SilentlyContinue))) {
    "[]" | Set-Content $HistoryFile -Force
}

# Live state tracking
$script:LastRxBytes = 0
$script:LastTxBytes = 0
$script:LastMeasureTime = [DateTime]::UtcNow
$script:ActiveAdapter = $null
$script:CachedLatency = 0
$script:CachedPacketLoss = 0
$script:LastLatencyCheck = [DateTime]::MinValue
$script:SteamDownloadMode = $false
$script:ThrottledPids = @()
$script:PerfProcCache = @{}
$script:LastPerfProcFetch = [DateTime]::MinValue

function ConvertTo-SafeJsonArray($items) {
    $arr = @($items | Where-Object { $_ -ne $null })
    if ($arr.Count -eq 0) { return "[]" }
    if ($arr.Count -eq 1) { return ("[" + ($arr[0] | ConvertTo-Json -Depth 6) + "]") }
    return ($arr | ConvertTo-Json -Depth 6)
}

function Get-PerfProcCachedMap {
    $now = [DateTime]::UtcNow
    if (($now - $script:LastPerfProcFetch).TotalSeconds -ge 3 -or $script:PerfProcCache.Count -eq 0) {
        $map = @{}
        try {
            Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -Filter "Name != '_Total' AND Name != 'Idle'" -ErrorAction SilentlyContinue | ForEach-Object {
                $map[[int]$_.IDProcess] = $_
            }
        } catch {}
        $script:PerfProcCache = $map
        $script:LastPerfProcFetch = $now
    }
    return $script:PerfProcCache
}

function Test-IsAdministrator {
    try {
        return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Invoke-ElevatedCommandBlock([string]$scriptBlockText) {
    if (Test-IsAdministrator) {
        try {
            Invoke-Expression $scriptBlockText | Out-Null
            return @{ success = $true; elevated = $true; error = "" }
        } catch {
            return @{ success = $false; elevated = $true; error = $_.Exception.Message }
        }
    }

    $tempScript = Join-Path $env:TEMP ("netboost_uac_" + [Guid]::NewGuid().ToString("N") + ".ps1")
    $wrapped = @"
`$ErrorActionPreference = 'Stop'
try {
$scriptBlockText
    exit 0
} catch {
    Write-Error `$_.Exception.Message
    exit 1
}
"@
    try {
        $wrapped | Set-Content -Path $tempScript -Encoding UTF8 -Force
        $proc = Start-Process -FilePath "powershell.exe" -ArgumentList "-ExecutionPolicy Bypass -NoProfile -WindowStyle Hidden -File `"$tempScript`"" -Verb RunAs -PassThru -Wait
        Remove-Item $tempScript -Force -ErrorAction SilentlyContinue
        if ($proc.ExitCode -eq 0) {
            return @{ success = $true; elevated = $true; error = "" }
        } else {
            return @{ success = $false; elevated = $false; error = "Elevated command exited with code $($proc.ExitCode)." }
        }
    } catch {
        Remove-Item $tempScript -Force -ErrorAction SilentlyContinue
        return @{ success = $false; elevated = $false; error = "Administrator privilege prompt was cancelled or failed: $($_.Exception.Message)" }
    }
}

function Get-PrimaryAdapter {
    try {
        $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Sort-Object RouteMetric | Select-Object -First 1
        if ($route) {
            $adap = Get-NetAdapter -InterfaceIndex $route.InterfaceIndex -ErrorAction SilentlyContinue
            if ($adap -and $adap.Status -eq "Up") {
                $script:ActiveAdapter = $adap.Name
                return $adap
            }
        }
        $adapUp = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq "Up" -and $_.Virtual -ne $true } | Select-Object -First 1
        if ($adapUp) {
            $script:ActiveAdapter = $adapUp.Name
            return $adapUp
        }
        $anyUp = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq "Up" } | Select-Object -First 1
        if ($anyUp) {
            $script:ActiveAdapter = $anyUp.Name
            return $anyUp
        }
    } catch {}
    return $null
}

function Get-HardwareSpecs {
    try {
        $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
        $cpu = Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
        $isAdmin = Test-IsAdministrator
        $memGb = if ($cs.TotalPhysicalMemory) { [math]::Round($cs.TotalPhysicalMemory / (1024*1024*1024), 1) } else { 0 }

        return @{
            manufacturer = if ($cs.Manufacturer -and $cs.Manufacturer.Trim() -ne "") { $cs.Manufacturer.Trim() } else { "Windows" }
            model = if ($cs.Model -and $cs.Model.Trim() -ne "") { $cs.Model.Trim() } else { "PC" }
            osName = if ($os.Caption) { $os.Caption.Trim() } else { "Microsoft Windows 11" }
            osVersion = if ($os.Version) { $os.Version } else { "10.0" }
            osBuild = if ($os.BuildNumber) { $os.BuildNumber } else { "Unknown" }
            architecture = if ($os.OSArchitecture) { $os.OSArchitecture } else { "64-bit" }
            isAdmin = $isAdmin
            cpuName = if ($cpu.Name) { $cpu.Name.Trim() } else { "x64 Processor" }
            totalMemoryGb = $memGb
            agentVersion = $script:AgentVersion
        }
    } catch {
        return @{
            manufacturer = "Windows"
            model = "PC"
            osName = "Microsoft Windows 11"
            osVersion = "10.0"
            osBuild = "Unknown"
            architecture = "64-bit"
            isAdmin = (Test-IsAdministrator)
            cpuName = "x64 Processor"
            totalMemoryGb = 0
            agentVersion = $script:AgentVersion
        }
    }
}

function Get-AdaptersList {
    $adapters = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Virtual -ne $true }
    if (!$adapters -or $adapters.Count -eq 0) {
        $adapters = Get-NetAdapter -ErrorAction SilentlyContinue
    }

    $primary = Get-PrimaryAdapter
    $defaultGw = (Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Sort-Object RouteMetric | Select-Object -First 1).NextHop

    $result = @()
    foreach ($a in $adapters) {
        $ipConf = Get-NetIPConfiguration -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue
        $ipv4 = @($ipConf.IPv4Address.IPAddress | Where-Object { $_ })
        $gw = if ($ipConf.IPv4DefaultGateway.NextHop) { $ipConf.IPv4DefaultGateway.NextHop } elseif ($primary -and $a.Name -eq $primary.Name) { $defaultGw } else { "" }
        $dns = @((Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses | Where-Object { $_ })

        $isWifi = ($a.InterfaceDescription -like "*Wi-Fi*" -or $a.InterfaceDescription -like "*Wireless*" -or $a.Name -like "*Wi-Fi*" -or $a.PhysicalMediaType -like "*Native 802.11*")

        $linkMbps = 0
        if ($a.LinkSpeed) {
            if ($a.LinkSpeed -match "([\d\.]+)\s*Mbps") {
                $linkMbps = [int][double]$matches[1]
            } elseif ($a.LinkSpeed -match "([\d\.]+)\s*Gbps") {
                $linkMbps = [int]([double]$matches[1] * 1000)
            }
        }

        $result += @{
            id = [string]$a.InterfaceGuid
            name = $a.Name
            description = $a.InterfaceDescription
            macAddress = $a.MacAddress
            status = [string]$a.Status
            linkSpeedMbps = $linkMbps
            ipAddresses = $ipv4
            gateway = if ($gw) { [string]$gw } else { "" }
            dnsServers = $dns
            isWifi = $isWifi
            isPhysical = $true
            interfaceIndex = [int]$a.ifIndex
        }
    }
    return $result
}

function Get-LiveMetrics {
    $adapter = Get-PrimaryAdapter
    $stat = if ($adapter) { Get-NetAdapterStatistics -Name $adapter.Name -ErrorAction SilentlyContinue } else { $null }
    $now = [DateTime]::UtcNow

    $downMegabits = 0.0
    $upMegabits = 0.0
    $downMegaBytes = 0.0
    $upMegaBytes = 0.0
    $downBps = 0.0
    $upBps = 0.0

    if ($stat) {
        if ($script:LastRxBytes -gt 0 -and $stat.ReceivedBytes -ge $script:LastRxBytes) {
            $diffSeconds = ($now - $script:LastMeasureTime).TotalSeconds
            if ($diffSeconds -gt 0.15) {
                $rxDelta = $stat.ReceivedBytes - $script:LastRxBytes
                $txDelta = $stat.SentBytes - $script:LastTxBytes
                if ($txDelta -lt 0) { $txDelta = 0 }

                $downBps = [double]($rxDelta / $diffSeconds)
                $upBps = [double]($txDelta / $diffSeconds)
                $downMegabits = [math]::Round(($downBps * 8) / 1000000, 2)
                $upMegabits = [math]::Round(($upBps * 8) / 1000000, 2)
                $downMegaBytes = [math]::Round($downBps / (1024 * 1024), 3)
                $upMegaBytes = [math]::Round($upBps / (1024 * 1024), 3)
            }
        }
        $script:LastRxBytes = $stat.ReceivedBytes
        $script:LastTxBytes = $stat.SentBytes
        $script:LastMeasureTime = $now
    }

    $totalRx = if ($stat) { [int64]$stat.ReceivedBytes } else { 0 }
    $totalTx = if ($stat) { [int64]$stat.SentBytes } else { 0 }

    # Real ICMP latency check every 4 seconds (non-blocking short timeout)
    if (($now - $script:LastLatencyCheck).TotalSeconds -ge 4) {
        $script:LastLatencyCheck = $now
        try {
            $pinger = New-Object System.Net.NetworkInformation.Ping
            $reply = $pinger.Send("1.1.1.1", 250)
            if ($reply.Status -eq "Success") {
                $script:CachedLatency = [int]$reply.RoundtripTime
                $script:CachedPacketLoss = 0
            } else {
                $reply2 = $pinger.Send("8.8.8.8", 250)
                if ($reply2.Status -eq "Success") {
                    $script:CachedLatency = [int]$reply2.RoundtripTime
                    $script:CachedPacketLoss = 0
                } else {
                    $script:CachedLatency = 0
                    $script:CachedPacketLoss = 100
                }
            }
            $pinger.Dispose()
        } catch {
            $script:CachedLatency = 0
        }
    }

    $isWifi = if ($adapter) { ($adapter.InterfaceDescription -like "*Wi-Fi*" -or $adapter.InterfaceDescription -like "*Wireless*" -or $adapter.Name -like "*Wi-Fi*" -or $adapter.PhysicalMediaType -like "*Native 802.11*") } else { $false }
    $connType = if (!$adapter) { "Disconnected" } elseif ($isWifi) { "Wi-Fi" } else { "Ethernet" }

    $ssid = ""
    if ($isWifi) {
        try {
            $wlanRaw = netsh wlan show interfaces 2>$null
            foreach ($l in $wlanRaw) {
                if ($l -match "^\s*SSID\s*:\s*(.+)$") {
                    $ssid = $matches[1].Trim()
                    break
                }
            }
        } catch {}
    }

    $actName = if ($adapter) { $adapter.Name } else { "Disconnected" }
    $ts = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $inv = [System.Globalization.CultureInfo]::InvariantCulture

    $escAct = ($actName -replace '\\', '\\\\' -replace '"', '\"')
    $escConn = ($connType -replace '\\', '\\\\' -replace '"', '\"')
    $escSsid = ($ssid -replace '\\', '\\\\' -replace '"', '\"')

    $rawJson = [string]::Format($inv,
        '{{"downloadSpeedBps":{0},"uploadSpeedBps":{1},"downloadSpeedMbps":{2},"uploadSpeedMbps":{3},"downloadSpeedMBps":{4},"uploadSpeedMBps":{5},"totalBytesReceived":{6},"totalBytesSent":{7},"currentLatencyMs":{8},"packetLossPercent":{9},"activeAdapterName":"{10}","connectionType":"{11}","networkSsid":"{12}","timestamp":{13}}}',
        [math]::Round($downBps),
        [math]::Round($upBps),
        $downMegabits,
        $upMegabits,
        $downMegaBytes,
        $upMegaBytes,
        $totalRx,
        $totalTx,
        $script:CachedLatency,
        $script:CachedPacketLoss,
        $escAct,
        $escConn,
        $escSsid,
        $ts
    )

    return @{ __rawJson = $rawJson }
}

function Test-PingEndpoint($hostName, $count) {
    if (!$count) { $count = 4 }
    if (!$hostName) { $hostName = "1.1.1.1" }

    $resolvedIp = $hostName
    try {
        $addrs = [System.Net.Dns]::GetHostAddresses($hostName)
        if ($addrs -and $addrs.Count -gt 0) {
            $v4 = $addrs | Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork } | Select-Object -First 1
            $resolvedIp = if ($v4) { $v4.IPAddressToString } else { $addrs[0].IPAddressToString }
        }
    } catch {}

    $pinger = New-Object System.Net.NetworkInformation.Ping
    $times = @()
    $received = 0

    for ($i = 0; $i -lt $count; $i++) {
        try {
            $reply = $pinger.Send($resolvedIp, 800)
            if ($reply.Status -eq "Success") {
                $times += [double]$reply.RoundtripTime
                $received++
            }
        } catch {}
    }
    $pinger.Dispose()

    if ($received -eq 0) {
        # Check TCP 443 fallback honestly to distinguish ICMP block vs offline
        $tcpReachable = $false
        $tcpMs = 0
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $tcp = New-Object System.Net.Sockets.TcpClient
            $iar = $tcp.BeginConnect($resolvedIp, 443, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne(1000, $false) -and $tcp.Connected) {
                $sw.Stop()
                $tcpReachable = $true
                $tcpMs = [int]$sw.ElapsedMilliseconds
            }
            $tcp.Close()
        } catch {}

        return @{
            host = $hostName
            ip = $resolvedIp
            latencyMs = $tcpMs
            packetLossPercent = 100
            jitterMs = 0
            packetsSent = $count
            packetsReceived = 0
            status = if ($tcpReachable) { "Timeout (ICMP Blocked - TCP 443 OK)" } else { "Timeout" }
            minMs = $tcpMs
            maxMs = $tcpMs
            avgMs = $tcpMs
        }
    }

    $loss = [math]::Round((($count - $received) / $count) * 100, 1)
    $min = [math]::Round(($times | Measure-Object -Minimum).Minimum, 1)
    $max = [math]::Round(($times | Measure-Object -Maximum).Maximum, 1)
    $avg = [math]::Round(($times | Measure-Object -Average).Average, 1)

    $jitter = 0.0
    if ($times.Count -gt 1) {
        $diffs = @()
        for ($j = 1; $j -lt $times.Count; $j++) {
            $diffs += [math]::Abs($times[$j] - $times[$j - 1])
        }
        $jitter = [math]::Round(($diffs | Measure-Object -Average).Average, 1)
    }

    return @{
        host = $hostName
        ip = $resolvedIp
        latencyMs = $avg
        packetLossPercent = $loss
        jitterMs = $jitter
        packetsSent = $count
        packetsReceived = $received
        status = if ($loss -eq 0) { "Success" } else { "Timeout" }
        minMs = $min
        maxMs = $max
        avgMs = $avg
    }
}

function Get-DnsDetails($adapterName) {
    if (!$adapterName) {
        $p = Get-PrimaryAdapter
        $adapterName = if ($p) { $p.Name } else { "Wi-Fi" }
    }
    $dns = Get-DnsClientServerAddress -InterfaceAlias $adapterName -ErrorAction SilentlyContinue
    $v4 = @($dns | Where-Object { $_.AddressFamily -eq 2 } | Select-Object -ExpandProperty ServerAddresses)
    $v6 = @($dns | Where-Object { $_.AddressFamily -eq 23 } | Select-Object -ExpandProperty ServerAddresses)

    $dhcp = (Get-NetIPInterface -InterfaceAlias $adapterName -AddressFamily IPv4 -ErrorAction SilentlyContinue).Dhcp
    $isDhcp = ($dhcp -eq "Enabled")
    # Static DNS on DHCP-assigned IP still shows manual servers via DnsClientServerAddress; check registry NameServer
    try {
        $adap = Get-NetAdapter -Name $adapterName -ErrorAction SilentlyContinue
        if ($adap) {
            $ifaceKey = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$($adap.InterfaceGuid)"
            $ns = (Get-ItemProperty -Path $ifaceKey -ErrorAction SilentlyContinue).NameServer
            if (![string]::IsNullOrWhiteSpace($ns)) {
                $isDhcp = $false
            } else {
                $isDhcp = $true
            }
        }
    } catch {}

    return @{
        adapterName = $adapterName
        isDhcp = $isDhcp
        ipv4Servers = if ($v4.Count -gt 0) { @($v4) } else { @() }
        ipv6Servers = if ($v6.Count -gt 0) { @($v6) } else { @() }
    }
}

function Set-SystemDns($adapterName, $ipv4Servers, $ipv6Servers) {
    if (!$adapterName) {
        $p = Get-PrimaryAdapter
        $adapterName = if ($p) { $p.Name } else { "Wi-Fi" }
    }
    $v4List = @($ipv4Servers | Where-Object { $_ -and $_.Trim() -ne "" })
    $v6List = @($ipv6Servers | Where-Object { $_ -and $_.Trim() -ne "" })
    if ($v4List.Count -eq 0) {
        return @{ success = $false; error = "No valid IPv4 DNS servers specified." }
    }

    $v4Literal = ($v4List | ForEach-Object { "'$_'" }) -join ","
    $v6Cmd = ""
    if ($v6List.Count -gt 0) {
        $v6Literal = ($v6List | ForEach-Object { "'$_'" }) -join ","
        $v6Cmd = "try { Set-DnsClientServerAddress -InterfaceAlias '$adapterName' -ServerAddresses @($v4Literal, $v6Literal) -ErrorAction Stop } catch { Set-DnsClientServerAddress -InterfaceAlias '$adapterName' -ServerAddresses @($v4Literal) -ErrorAction Stop }"
    } else {
        $v6Cmd = "Set-DnsClientServerAddress -InterfaceAlias '$adapterName' -ServerAddresses @($v4Literal) -ErrorAction Stop"
    }

    $scriptCmd = @"
$v6Cmd
Clear-DnsClientCache
"@

    $execRes = Invoke-ElevatedCommandBlock $scriptCmd
    if (!$execRes.success) {
        # Try netsh fallback elevated
        $netshCmd = "netsh interface ipv4 set dnsservers name=`"$adapterName`" static $($v4List[0]) primary`r`n"
        if ($v4List.Count -gt 1) {
            $netshCmd += "netsh interface ipv4 add dnsservers name=`"$adapterName`" $($v4List[1]) index=2`r`n"
        }
        $netshCmd += "ipconfig /flushdns"
        $execRes = Invoke-ElevatedCommandBlock $netshCmd
    }

    Start-Sleep -Milliseconds 300
    Clear-DnsClientCache
    $verify = Get-DnsDetails $adapterName
    $matched = $verify.ipv4Servers -contains $v4List[0]

    return @{
        success = ($execRes.success -and $matched)
        verified = $matched
        error = if ($matched) { "" } elseif ($execRes.error) { $execRes.error } else { "Windows adapter DNS check did not show $($v4List[0]) after update." }
        updatedConfig = $verify
    }
}

function Restore-SystemDns($adapterName) {
    if (!$adapterName) {
        $p = Get-PrimaryAdapter
        $adapterName = if ($p) { $p.Name } else { "Wi-Fi" }
    }

    $scriptCmd = @"
Set-DnsClientServerAddress -InterfaceAlias '$adapterName' -ResetServerAddresses -ErrorAction Stop
Clear-DnsClientCache
"@
    $execRes = Invoke-ElevatedCommandBlock $scriptCmd
    if (!$execRes.success) {
        $netshCmd = @"
netsh interface ipv4 set dnsservers name="$adapterName" source=dhcp
netsh interface ipv6 set dnsservers name="$adapterName" source=dhcp
ipconfig /flushdns
"@
        $execRes = Invoke-ElevatedCommandBlock $netshCmd
    }

    Start-Sleep -Milliseconds 350
    Clear-DnsClientCache
    $verify = Get-DnsDetails $adapterName

    return @{
        success = ($execRes.success -and $verify.isDhcp)
        verified = $verify.isDhcp
        error = if ($verify.isDhcp) { "" } elseif ($execRes.error) { $execRes.error } else { "Failed to reset adapter DNS to automatic DHCP." }
        updatedConfig = $verify
    }
}

function Benchmark-DnsServers {
    $presets = @(
        @{ id = "cloudflare"; name = "Cloudflare"; ip = "1.1.1.1" },
        @{ id = "google"; name = "Google Public DNS"; ip = "8.8.8.8" },
        @{ id = "quad9"; name = "Quad9 Secure"; ip = "9.9.9.9" },
        @{ id = "opendns"; name = "Cisco OpenDNS"; ip = "208.67.222.222" }
    )

    $results = @()
    foreach ($p in $presets) {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $dnsRes = Resolve-DnsName -Name "cloudflare.com" -Type A -Server $p.ip -DnsOnly -NoHostsFile -QuickTimeout -ErrorAction SilentlyContinue
        $sw.Stop()
        $ms = [int]$sw.ElapsedMilliseconds

        $ipRes = if ($dnsRes) {
            ($dnsRes | Where-Object { $_.IPAddress } | Select-Object -First 1).IPAddress
        } else { "" }

        $status = if (!$dnsRes -or !$ipRes) { "Failed" } elseif ($ms -gt 120) { "Slow" } else { "Success" }

        $results += @{
            presetId = $p.id
            name = $p.name
            primaryIp = $p.ip
            latencyMs = $ms
            status = $status
            resolvedIp = $ipRes
        }
    }
    return $results
}

function Get-NicRegistryKeyPath($adapterName) {
    try {
        $adap = Get-NetAdapter -Name $adapterName -ErrorAction SilentlyContinue
        if (!$adap) { return $null }
        $classKey = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}"
        foreach ($sub in (Get-ChildItem $classKey -ErrorAction SilentlyContinue)) {
            $props = Get-ItemProperty $sub.PSPath -ErrorAction SilentlyContinue
            if ($props.NetCfgInstanceId -eq $adap.InterfaceGuid) {
                return $sub.PSPath
            }
        }
    } catch {}
    return $null
}

function Get-AdapterPowerAllowTurnOff($adapterName) {
    $regPath = Get-NicRegistryKeyPath $adapterName
    if ($regPath) {
        $pnp = (Get-ItemProperty -Path $regPath -ErrorAction SilentlyContinue).PnPCapabilities
        if ($null -ne $pnp) {
            # Bit 0x18 (24) = Disable power off + wake; bit 0x08 (8) disabled = allow power off
            return (([int]$pnp -band 24) -ne 24)
        }
    }
    return $true
}

function Set-AdapterPowerAllowTurnOff($adapterName, [bool]$allowPowerOff) {
    $regPath = Get-NicRegistryKeyPath $adapterName
    if (!$regPath) {
        return @{ success = $false; error = "Could not locate Windows NIC driver registry key for $adapterName." }
    }
    $current = (Get-ItemProperty -Path $regPath -ErrorAction SilentlyContinue).PnPCapabilities
    $prevVal = if ($null -ne $current) { [int]$current } else { 0 }
    # 24 (0x18) turns OFF "Allow the computer to turn off this device to save power"; 16 (0x10) re-enables it
    $targetVal = if ($allowPowerOff) { 16 } else { 24 }

    $cmd = "Set-ItemProperty -Path '$regPath' -Name 'PnPCapabilities' -Value $targetVal -Type DWord -ErrorAction Stop"
    $res = Invoke-ElevatedCommandBlock $cmd
    $after = (Get-ItemProperty -Path $regPath -ErrorAction SilentlyContinue).PnPCapabilities

    return @{
        success = ($res.success -and ([int]$after -eq $targetVal))
        previousValue = $prevVal
        newValue = [int]$after
        error = $res.error
    }
}

function Get-PropertyRecommendation($prop) {
    $kw = $prop.RegistryKeyword
    $valid = @($prop.ValidDisplayValues)
    $rec = ""
    $benefit = ""

    switch ($kw) {
        "ThroughputBoosterEnabled" {
            if ($valid -contains "Enabled") { $rec = "Enabled" }
            $benefit = "Enables driver TX/RX packet burst scheduling for higher download throughput."
        }
        "MIMOPowerSaveMode" {
            if ($valid -contains "No SMPS") { $rec = "No SMPS" }
            $benefit = "Disables Spatial Multiplexing Power Save so all MIMO antennas stay active at peak speeds."
        }
        "ChannelWidth52" {
            if ($valid -contains "Auto") { $rec = "Auto" }
            $benefit = "Allows wide 80MHz/160MHz 5GHz channels instead of capping bandwidth at 20MHz."
        }
        "ChannelWidth24" {
            if ($valid -contains "Auto") { $rec = "Auto" }
            $benefit = "Enables automatic 20/40MHz channel width negotiation on 2.4GHz."
        }
        "FatChannelIntolerant" {
            if ($valid -contains "Disabled") { $rec = "Disabled" }
            $benefit = "Must stay Disabled so your adapter does not force the router down to narrow 20MHz channels."
        }
        "RoamingPreferredBandType" {
            $pref6 = $valid | Where-Object { $_ -like "*6GHz*" } | Select-Object -First 1
            $pref5 = $valid | Where-Object { $_ -like "*5GHz*" } | Select-Object -First 1
            $rec = if ($pref6) { $pref6 } elseif ($pref5) { $pref5 } else { "" }
            $benefit = "Prioritizes faster 5GHz/6GHz bands over congested 2.4GHz when dual-band is available."
        }
        "IbssTxPower" {
            $rec = ($valid | Where-Object { $_ -like "*Highest*" -or $_ -like "5.*" } | Select-Object -First 1)
            $benefit = "Maintains maximum transmit signal strength and SNR stability."
        }
        "IEEE11nMode" {
            $ax = $valid | Where-Object { $_ -like "*802.11be*" -or $_ -like "*802.11ax*" } | Select-Object -Last 1
            $rec = if ($ax) { $ax } else { ($valid | Select-Object -Last 1) }
            $benefit = "Enables highest supported Wi-Fi PHY standard (Wi-Fi 6 / 802.11ax)."
        }
        "RoamAggressiveness" {
            $rec = ($valid | Where-Object { $_ -like "*Medium-low*" -or $_ -like "2.*" } | Select-Object -First 1)
            $benefit = "Reduces background AP roaming scans that cause download stalls and ping spikes."
        }
        "*DeviceSleepOnDisconnect" {
            if ($valid -contains "Disabled") { $rec = "Disabled" }
            $benefit = "Prevents adapter deep-sleep transitions during brief link renegotiations."
        }
        "*PacketCoalescing" {
            if ($valid -contains "Enabled") { $rec = "Enabled" }
            $benefit = "Coalesces receive packets to boost sustained download efficiency."
        }
        "uAPSDSupport" {
            if ($valid -contains "Disabled") { $rec = "Disabled" }
            $benefit = "Prevents WMM power-save buffering delays on downloads and gaming traffic."
        }
        "WirelessMode" {
            $dual = $valid | Where-Object { $_ -like "*Dual Band*a/b/g*" } | Select-Object -Last 1
            $rec = if ($dual) { $dual } else { ($valid | Select-Object -Last 1) }
            $benefit = "Supports full dual-band modulation standards."
        }
        "*EEE" {
            if ($valid -contains "Disabled") { $rec = "Disabled" }
            $benefit = "Disables Energy-Efficient Ethernet link power throttling."
        }
        "EEE" {
            if ($valid -contains "Disabled") { $rec = "Disabled" }
            $benefit = "Disables Energy-Efficient Ethernet link power throttling."
        }
    }

    $isOptimal = if ($rec) { ($prop.DisplayValue -eq $rec) } else { $true }
    return @{
        recommendedValue = $rec
        benefit = $benefit
        isOptimal = $isOptimal
    }
}

function Get-AdapterDriverState($adapterName) {
    if (!$adapterName) {
        $p = Get-PrimaryAdapter
        $adapterName = if ($p) { $p.Name } else { "Wi-Fi" }
    }
    $adap = Get-NetAdapter -Name $adapterName -ErrorAction SilentlyContinue
    $adv = Get-NetAdapterAdvancedProperty -Name $adapterName -ErrorAction SilentlyContinue

    $propList = @()
    foreach ($item in $adv) {
        if (!$item.ValidDisplayValues -or $item.ValidDisplayValues.Count -eq 0) { continue }
        $meta = Get-PropertyRecommendation $item
        $propList += @{
            displayName = $item.DisplayName
            displayValue = $item.DisplayValue
            validValues = @($item.ValidDisplayValues)
            registryKeyword = $item.RegistryKeyword
            registryValue = ($item.RegistryValue -join ",")
            recommendedValue = $meta.recommendedValue
            benefit = $meta.benefit
            isOptimal = $meta.isOptimal
        }
    }

    return @{
        adapterName = $adapterName
        adapterDescription = if ($adap) { $adap.InterfaceDescription } else { "Network Adapter" }
        allowPowerOff = (Get-AdapterPowerAllowTurnOff $adapterName)
        properties = $propList
    }
}

function Set-SingleAdapterAdvancedProperty($adapterName, $registryKeyword, $displayValue) {
    if (!$adapterName) {
        $p = Get-PrimaryAdapter
        $adapterName = if ($p) { $p.Name } else { "Wi-Fi" }
    }

    $prop = Get-NetAdapterAdvancedProperty -Name $adapterName -RegistryKeyword $registryKeyword -ErrorAction SilentlyContinue
    if (!$prop) {
        return @{
            success = $false
            actionId = $registryKeyword
            title = "Property Not Supported"
            message = "Adapter '$adapterName' does not expose property '$registryKeyword'."
        }
    }

    $valid = @($prop.ValidDisplayValues)
    if ($valid.Count -gt 0 -and ($valid -notcontains $displayValue)) {
        return @{
            success = $false
            actionId = $registryKeyword
            title = "Unsupported Hardware Value"
            message = "'$displayValue' is not supported for $($prop.DisplayName). Valid options: $($valid -join ', ')"
        }
    }

    $prevValue = $prop.DisplayValue
    if ($prevValue -eq $displayValue) {
        return @{
            success = $true
            actionId = $registryKeyword
            title = "$($prop.DisplayName) Verified"
            message = "$($prop.DisplayName) is already set to '$displayValue'."
            previousValue = $prevValue
            newValue = $displayValue
        }
    }

    $escapedAdapter = $adapterName.Replace("'", "''")
    $escapedKw = $registryKeyword.Replace("'", "''")
    $escapedVal = $displayValue.Replace("'", "''")

    $cmd = "Set-NetAdapterAdvancedProperty -Name '$escapedAdapter' -RegistryKeyword '$escapedKw' -DisplayValue '$escapedVal' -ErrorAction Stop"
    $execRes = Invoke-ElevatedCommandBlock $cmd

    Start-Sleep -Milliseconds 300
    $after = (Get-NetAdapterAdvancedProperty -Name $adapterName -RegistryKeyword $registryKeyword -ErrorAction SilentlyContinue).DisplayValue
    $verified = ($after -eq $displayValue)

    return @{
        success = ($execRes.success -and $verified)
        actionId = $registryKeyword
        title = if ($verified) { "$($prop.DisplayName) Updated" } else { "$($prop.DisplayName) Failed" }
        message = if ($verified) { "Updated $($prop.DisplayName) from '$prevValue' to '$after' on $adapterName." } elseif ($execRes.error) { $execRes.error } else { "Driver did not confirm value '$displayValue'." }
        previousValue = $prevValue
        newValue = $after
    }
}

function Optimize-AdapterPropertiesBatch($adapterName) {
    if (!$adapterName) {
        $p = Get-PrimaryAdapter
        $adapterName = if ($p) { $p.Name } else { "Wi-Fi" }
    }

    $adv = Get-NetAdapterAdvancedProperty -Name $adapterName -ErrorAction SilentlyContinue
    if (!$adv) {
        return @(@{
            success = $false
            actionId = "adapter_props"
            title = "Adapter Properties Unavailable"
            message = "Could not query advanced driver properties for '$adapterName'."
        })
    }

    $targets = @()
    $cmds = @()
    $escapedAdapter = $adapterName.Replace("'", "''")

    foreach ($item in $adv) {
        $meta = Get-PropertyRecommendation $item
        if ($meta.recommendedValue -and ($item.DisplayValue -ne $meta.recommendedValue)) {
            $kw = $item.RegistryKeyword
            $recVal = $meta.recommendedValue
            $targets += @{
                keyword = $kw
                displayName = $item.DisplayName
                previousValue = $item.DisplayValue
                newValue = $recVal
            }
            $cmds += "Set-NetAdapterAdvancedProperty -Name '$escapedAdapter' -RegistryKeyword '$($kw.Replace("'","''"))' -DisplayValue '$($recVal.Replace("'","''"))' -NoRestart -ErrorAction SilentlyContinue"
        }
    }

    # Also disable adapter PnP power-off in driver key
    $regPath = Get-NicRegistryKeyPath $adapterName
    $prevPnp = $null
    if ($regPath) {
        $prevPnp = (Get-ItemProperty -Path $regPath -ErrorAction SilentlyContinue).PnPCapabilities
        if ($null -eq $prevPnp -or ([int]$prevPnp -band 24) -ne 24) {
            $cmds += "Set-ItemProperty -Path '$regPath' -Name 'PnPCapabilities' -Value 24 -Type DWord -ErrorAction SilentlyContinue"
        }
    }

    if ($cmds.Count -eq 0) {
        return @(@{
            success = $true
            actionId = "adapter_props_optimal"
            title = "Adapter Already Optimized"
            message = "All supported speed & throughput properties on $adapterName are already at peak configuration."
            previousValue = "Optimal"
            newValue = "Optimal"
        })
    }

    # Apply final restart once so adapter reloads all changed registry properties cleanly
    $cmds += "Restart-NetAdapter -Name '$escapedAdapter' -Confirm:`$false -ErrorAction SilentlyContinue"
    $fullScript = $cmds -join "`r`n"

    $execRes = Invoke-ElevatedCommandBlock $fullScript
    if (!$execRes.success) {
        return @(@{
            success = $false
            actionId = "adapter_props_uac"
            title = "Administrator Privileges Required"
            message = $execRes.error
        })
    }

    # Wait briefly for adapter to re-link after single clean restart
    for ($w = 0; $w -lt 15; $w++) {
        $st = (Get-NetAdapter -Name $adapterName -ErrorAction SilentlyContinue).Status
        if ($st -eq "Up") { break }
        Start-Sleep -Milliseconds 300
    }

    $results = @()
    $afterProps = Get-NetAdapterAdvancedProperty -Name $adapterName -ErrorAction SilentlyContinue
    foreach ($t in $targets) {
        $cur = ($afterProps | Where-Object { $_.RegistryKeyword -eq $t.keyword } | Select-Object -First 1).DisplayValue
        $ok = ($cur -eq $t.newValue)
        $results += @{
            success = $ok
            actionId = $t.keyword
            title = "$($t.displayName)"
            message = if ($ok) { "Changed from '$($t.previousValue)' to '$cur' (Verified)." } else { "Attempted '$($t.newValue)' (Current: '$cur')." }
            previousValue = $t.previousValue
            newValue = $cur
        }
    }

    if ($regPath) {
        $afterPnp = (Get-ItemProperty -Path $regPath -ErrorAction SilentlyContinue).PnPCapabilities
        $pnpOk = (([int]$afterPnp -band 24) -eq 24)
        $results += @{
            success = $pnpOk
            actionId = "adapter_power_mgmt"
            title = "NIC Power Management (Turn Off Device)"
            message = if ($pnpOk) { "Disabled Windows turning off '$adapterName' to save power (PnPCapabilities = 24)." } else { "Could not verify NIC power management change." }
            previousValue = "$prevPnp"
            newValue = "$afterPnp"
        }
    }

    return $results
}

function Get-RealWifiPowerIndex {
    try {
        $q = powercfg /query SCHEME_CURRENT 19cbb8fa-5279-450e-9fac-8a3d5fedd0c1 12bbebe6-58d6-4636-95bb-3217ef867c1a 2>$null
        $acLine = ($q | Select-String "Current AC Power Setting Index:\s*0x([0-9a-fA-F]+)")
        if ($acLine) {
            return [Convert]::ToInt32($acLine.Matches[0].Groups[1].Value, 16)
        }
    } catch {}
    return -1
}

function Get-WifiInfo {
    $raw = netsh wlan show interfaces 2>$null
    $hasWireless = $false
    $info = @{
        adapterName = "Wi-Fi"
        adapterDescription = "Wireless Network Adapter"
        ssid = "Not Connected"
        bssid = "-"
        radioType = "-"
        wifiStandard = "Wi-Fi"
        band = "-"
        channel = 0
        signalPercent = 0
        rssiDbm = -100
        receiveRateMbps = 0
        transmitRateMbps = 0
        authentication = "-"
        cipher = "-"
        powerProfile = "Balanced"
    }

    foreach ($line in $raw) {
        if ($line -match "^\s*Name\s*:\s*(.+)$") { $info.adapterName = $matches[1].Trim(); $hasWireless = $true }
        elseif ($line -match "^\s*Description\s*:\s*(.+)$") { $info.adapterDescription = $matches[1].Trim(); $hasWireless = $true }
        elseif ($line -match "^\s*SSID\s*:\s*(.+)$") { $info.ssid = $matches[1].Trim(); $hasWireless = $true }
        elseif ($line -match "^\s*AP BSSID\s*:\s*(.+)$") { $info.bssid = $matches[1].Trim() }
        elseif ($line -match "^\s*Radio type\s*:\s*(.+)$") {
            $info.radioType = $matches[1].Trim()
            if ($info.radioType -like "*802.11be*") { $info.wifiStandard = "Wi-Fi 7 (802.11be)" }
            elseif ($info.radioType -like "*802.11ax*") { $info.wifiStandard = "Wi-Fi 6 (802.11ax)" }
            elseif ($info.radioType -like "*802.11ac*") { $info.wifiStandard = "Wi-Fi 5 (802.11ac)" }
            elseif ($info.radioType -like "*802.11n*") { $info.wifiStandard = "Wi-Fi 4 (802.11n)" }
        }
        elseif ($line -match "^\s*Band\s*:\s*(.+)$") { $info.band = $matches[1].Trim() }
        elseif ($line -match "^\s*Channel\s*:\s*(\d+)") { $info.channel = [int]$matches[1] }
        elseif ($line -match "^\s*Signal\s*:\s*(\d+)%") { $info.signalPercent = [int]$matches[1] }
        elseif ($line -match "^\s*Rssi\s*:\s*(-?\d+)") { $info.rssiDbm = [int]$matches[1] }
        elseif ($line -match "^\s*Receive rate \(Mbps\)\s*:\s*([\d\.]+)") { $info.receiveRateMbps = [int][double]$matches[1] }
        elseif ($line -match "^\s*Transmit rate \(Mbps\)\s*:\s*([\d\.]+)") { $info.transmitRateMbps = [int][double]$matches[1] }
        elseif ($line -match "^\s*Authentication\s*:\s*(.+)$") { $info.authentication = $matches[1].Trim() }
        elseif ($line -match "^\s*Cipher\s*:\s*(.+)$") { $info.cipher = $matches[1].Trim() }
    }

    if (!$hasWireless -or $info.ssid -eq "Not Connected") {
        $adap = Get-PrimaryAdapter
        if ($adap -and $adap.PhysicalMediaType -notlike "*802.11*") {
            $info.adapterName = $adap.Name
            $info.adapterDescription = $adap.InterfaceDescription
            $info.ssid = "Wired Ethernet ($($adap.Name))"
            $info.radioType = "802.3 Ethernet"
            $info.wifiStandard = "Wired Gigabit"
            $info.band = "Full Duplex"
            $info.signalPercent = 100
            $info.rssiDbm = -30
            if ($adap.LinkSpeed -match "(\d+)\s*Mbps") {
                $info.receiveRateMbps = [int]$matches[1]
                $info.transmitRateMbps = [int]$matches[1]
            } elseif ($adap.LinkSpeed -match "(\d+)\s*Gbps") {
                $info.receiveRateMbps = [int]$matches[1] * 1000
                $info.transmitRateMbps = [int]$matches[1] * 1000
            }
        }
    }

    $pwrIdx = Get-RealWifiPowerIndex
    $info.powerProfile = switch ($pwrIdx) {
        0 { "HighPerformance" }
        1 { "Balanced" }
        2 { "Balanced" }
        3 { "PowerSaver" }
        default { "Unknown" }
    }

    return $info
}

function Set-WifiPowerProfileReal($profile) {
    $targetIdx = if ($profile -eq "HighPerformance") { 0 } else { 2 }
    $prevIdx = Get-RealWifiPowerIndex

    powercfg /setacvalueindex SCHEME_CURRENT 19cbb8fa-5279-450e-9fac-8a3d5fedd0c1 12bbebe6-58d6-4636-95bb-3217ef867c1a $targetIdx 2>$null
    powercfg /setdcvalueindex SCHEME_CURRENT 19cbb8fa-5279-450e-9fac-8a3d5fedd0c1 12bbebe6-58d6-4636-95bb-3217ef867c1a $targetIdx 2>$null
    powercfg /setactive SCHEME_CURRENT 2>$null

    # Also toggle driver PnPCapabilities if elevated/permitted
    $adap = Get-PrimaryAdapter
    $adapName = if ($adap) { $adap.Name } else { "Wi-Fi" }
    $pnpNote = ""
    if (Test-IsAdministrator) {
        $pnpRes = Set-AdapterPowerAllowTurnOff $adapName ($profile -ne "HighPerformance")
        if ($pnpRes.success) {
            $pnpNote = if ($profile -eq "HighPerformance") { " + NIC Power-Off Disabled" } else { " + NIC Power-Off Restored" }
        }
    }

    $afterIdx = Get-RealWifiPowerIndex
    $ok = ($afterIdx -eq $targetIdx)

    return @{
        success = $ok
        actionId = "wifi_power"
        title = if ($ok) { "Wi-Fi Power Profile Applied" } else { "Power Profile Update Failed" }
        message = if ($ok) { "Windows Wi-Fi Power Saving index set to $afterIdx ($profile)$pnpNote." } else { "Failed to apply powercfg wireless setting (current index: $afterIdx)." }
        previousValue = "$prevIdx"
        newValue = "$afterIdx"
    }
}

function Get-SteamRegionName([string]$regionId) {
    $map = @{
        "142" = "India - New Delhi (142)"
        "140" = "India - Mumbai (140)"
        "141" = "India - Chennai (141)"
        "143" = "India - Bangalore (143)"
        "144" = "India - Hyderabad (144)"
        "1"   = "US - New York (1)"
        "5"   = "US - Chicago (5)"
        "9"   = "US - Los Angeles (9)"
        "28"  = "UK - London (28)"
        "32"  = "Germany - Frankfurt (32)"
        "49"  = "Singapore (49)"
        "68"  = "Japan - Tokyo (68)"
    }
    if ($map.ContainsKey($regionId)) { return $map[$regionId] }
    if ($regionId) { return "Steam CDN Region #$regionId" }
    return "Automatic / Default"
}

function Get-SteamDetails {
    $steamReg = Get-ItemProperty -Path "HKCU:\Software\Valve\Steam" -ErrorAction SilentlyContinue
    if (!$steamReg) {
        $steamReg = Get-ItemProperty -Path "HKLM:\SOFTWARE\WOW6432Node\Valve\Steam" -ErrorAction SilentlyContinue
    }

    $steamPath = ""
    if ($steamReg.SteamPath) { $steamPath = $steamReg.SteamPath }
    elseif ($steamReg.InstallPath) { $steamPath = $steamReg.InstallPath }
    elseif (Test-Path "C:\Program Files (x86)\Steam\steam.exe") { $steamPath = "C:/Program Files (x86)/Steam" }
    elseif (Test-Path "C:\Program Files\Steam\steam.exe") { $steamPath = "C:/Program Files/Steam" }

    $installed = (![string]::IsNullOrWhiteSpace($steamPath) -and (Test-Path $steamPath))

    $steamProc = Get-Process -Name steam -ErrorAction SilentlyContinue | Select-Object -First 1
    $isRunning = [bool]$steamProc
    $procId = if ($isRunning) { [int]$steamProc.Id } else { $null }

    # Real config.vdf inspection (read-only)
    $regionId = ""
    $throttleKbps = 0
    if ($installed) {
        $cfgFile = Join-Path $steamPath "config\config.vdf"
        if (Test-Path $cfgFile) {
            $vdf = Get-Content $cfgFile -Raw -ErrorAction SilentlyContinue
            if ($vdf -match '"DownloadRegion"\s+"(\d+)"') { $regionId = $matches[1] }
            if ($vdf -match '"DownloadThrottleKbps"\s+"(\d+)"') { $throttleKbps = [int]$matches[1] }
        }
    }

    # Real disk space on Steam drive
    $freeGb = 0
    $totalGb = 0
    if ($installed -and $steamPath.Length -ge 2) {
        $driveLetter = $steamPath.Substring(0, 1)
        $drv = Get-PSDrive -Name $driveLetter -ErrorAction SilentlyContinue
        if ($drv) {
            $freeGb = [math]::Round($drv.Free / (1024*1024*1024), 1)
            $totalGb = [math]::Round(($drv.Used + $drv.Free) / (1024*1024*1024), 1)
        }
    }

    # Real Steam disk write & network activity from cached Windows PerfFormattedData
    $steamDiskBps = 0
    $steamNetBps = 0
    try {
        $perfMap = Get-PerfProcCachedMap
        foreach ($p in $perfMap.Values) {
            if ($p.Name -like "steam*") {
                $steamDiskBps += [int64]$p.IOWriteBytesPersec
                $steamNetBps += [int64]$p.IOOtherBytesPersec
            }
        }
    } catch {}

    # Real competing active processes (excluding Steam and protected system processes)
    $allProcs = Get-ProcessList
    $competing = @()
    foreach ($cp in $allProcs) {
        if ($cp.isSystemProcess -or $cp.name -eq "steam" -or $cp.name -eq "steamwebhelper") { continue }
        if ($cp.connectionsCount -gt 0) {
            $competing += @{
                pid = $cp.pid
                name = "$($cp.name).exe"
                bandwidthBps = $cp.downloadRateBps
            }
        }
        if ($competing.Count -ge 6) { break }
    }

    return @{
        isInstalled = $installed
        steamPath = if ($steamPath) { $steamPath } else { "Not detected" }
        isRunning = $isRunning
        pid = $procId
        downloadRegionId = $regionId
        downloadRegionName = Get-SteamRegionName $regionId
        downloadThrottleKbps = $throttleKbps
        downloadSpeedBps = $steamNetBps
        diskReadWriteBps = $steamDiskBps
        freeDiskSpaceGb = $freeGb
        totalDiskSpaceGb = $totalGb
        downloadModeActive = $script:SteamDownloadMode
        competingProcesses = $competing
    }
}

function Toggle-SteamDownloadModeReal([bool]$enable) {
    $actionsTaken = @()

    if ($enable) {
        Save-BackupRecord "Pre-Steam Download Mode" "Snapshot before enabling Steam Download Mode" | Out-Null

        # 1. Disable Windows Update P2P uploads
        try {
            if (!(Test-Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\DeliveryOptimization")) {
                New-Item -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\DeliveryOptimization" -Force | Out-Null
            }
            Set-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\DeliveryOptimization" -Name "DODownloadMode" -Value 1 -Type DWord
            $actionsTaken += "WUDO P2P paused (LAN Only)"
        } catch {}

        # 2. Wi-Fi High Performance power plan
        Set-WifiPowerProfileReal "HighPerformance" | Out-Null
        $actionsTaken += "Wi-Fi HighPerformance active"

        # 3. Prioritize Steam process & lower priority on competing non-essential background updaters
        try {
            Get-Process -Name steam -ErrorAction SilentlyContinue | ForEach-Object { $_.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::AboveNormal }
            $actionsTaken += "Steam priority boosted to AboveNormal"
        } catch {}

        $throttleTargets = @("OneDrive", "WinStore.App", "EpicGamesLauncher", "Battle.net", "Origin", "EA", "AdobeIPCBroker", "CCXProcess", "GoogleUpdate")
        $script:ThrottledPids = @()
        foreach ($name in $throttleTargets) {
            Get-Process -Name $name -ErrorAction SilentlyContinue | ForEach-Object {
                try {
                    if ($_.PriorityClass -ne [System.Diagnostics.ProcessPriorityClass]::Idle) {
                        $_.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal
                        $script:ThrottledPids += $_.Id
                    }
                } catch {}
            }
        }
        if ($script:ThrottledPids.Count -gt 0) {
            $actionsTaken += "Deprioritized $($script:ThrottledPids.Count) background updater process(es)"
        }

        # 4. If admin, optimize Throughput Booster & No SMPS on active adapter
        if (Test-IsAdministrator) {
            $adap = Get-PrimaryAdapter
            if ($adap) {
                Set-SingleAdapterAdvancedProperty $adap.Name "ThroughputBoosterEnabled" "Enabled" | Out-Null
                $actionsTaken += "NIC Throughput Booster enabled"
            }
        }

        $script:SteamDownloadMode = $true
        return @{
            success = $true
            actionId = "steam_download_mode"
            title = "Steam Download Mode Activated"
            message = "Real-time optimizations active: $($actionsTaken -join '; ')."
        }
    } else {
        # Restore process priorities
        try {
            Get-Process -Name steam -ErrorAction SilentlyContinue | ForEach-Object { $_.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::Normal }
        } catch {}
        foreach ($tPid in $script:ThrottledPids) {
            try {
                $p = Get-Process -Id $tPid -ErrorAction SilentlyContinue
                if ($p) { $p.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::Normal }
            } catch {}
        }
        $script:ThrottledPids = @()

        Set-WifiPowerProfileReal "Balanced" | Out-Null
        $script:SteamDownloadMode = $false
        return @{
            success = $true
            actionId = "steam_download_mode"
            title = "Steam Download Mode Deactivated"
            message = "Restored standard Windows power plan and normal process priorities."
        }
    }
}

function Get-ProcessList {
    $connections = Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue
    $grouped = $connections | Group-Object OwningProcess

    $allProcs = @{}
    Get-Process -ErrorAction SilentlyContinue | ForEach-Object { $allProcs[$_.Id] = $_ }

    # Real per-process I/O counters (cached 3s to prevent WMI queue buildup)
    $perfMap = Get-PerfProcCachedMap

    $result = @()
    foreach ($g in $grouped) {
        $itemPid = [int]$g.Name
        if ($itemPid -le 4) { continue }
        $proc = $allProcs[$itemPid]
        if (!$proc) { continue }

        $remotes = @($g.Group | Select-Object -First 3 | ForEach-Object { "$($_.RemoteAddress):$($_.RemotePort)" })
        $memMb = [math]::Round($proc.WorkingSet64 / (1024*1024), 1)
        $isSystem = ($proc.ProcessName -match "^(svchost|System|services|lsass|csrss|wininit|winlogon|explorer|smss|dwm|MsMpEng|SecurityHealthService|NisSrv)$")

        $perfRow = $perfMap[$itemPid]
        $dlRate = if ($perfRow) { [int64]$perfRow.IOOtherBytesPersec + [int64]$perfRow.IOWriteBytesPersec } else { 0 }
        $ulRate = if ($perfRow) { [int64]$perfRow.IOReadBytesPersec } else { 0 }

        $result += @{
            pid = $itemPid
            name = $proc.ProcessName
            connectionsCount = $g.Count
            remoteAddresses = $remotes
            downloadRateBps = $dlRate
            uploadRateBps = $ulRate
            memoryMb = $memMb
            isSystemProcess = $isSystem
        }
    }

    return @($result | Sort-Object connectionsCount -Descending | Select-Object -First 25)
}

function Terminate-RealProcess([int]$targetPid) {
    if ($targetPid -le 4) {
        return @{ success = $false; actionId = "process_terminate"; title = "Protected System PID"; message = "Cannot terminate critical Windows kernel process." }
    }
    $proc = Get-Process -Id $targetPid -ErrorAction SilentlyContinue
    if (!$proc) {
        return @{ success = $false; actionId = "process_terminate"; title = "Process Not Found"; message = "PID $targetPid is no longer running." }
    }
    $name = $proc.ProcessName
    if ($name -match "^(svchost|System|services|lsass|csrss|wininit|winlogon|explorer|smss|dwm|MsMpEng|SecurityHealthService|NisSrv)$") {
        return @{ success = $false; actionId = "process_terminate"; title = "Protected Windows Process"; message = "Blocked termination of critical system process '$name' ($targetPid)." }
    }

    try {
        Stop-Process -Id $targetPid -Force -ErrorAction Stop
        Start-Sleep -Milliseconds 150
        $stillThere = Get-Process -Id $targetPid -ErrorAction SilentlyContinue
        if (!$stillThere) {
            return @{ success = $true; actionId = "process_terminate"; title = "Process Terminated"; message = "Stopped '$name' (PID $targetPid) in real time." }
        }
    } catch {}

    # Try elevated Stop-Process
    $res = Invoke-ElevatedCommandBlock "Stop-Process -Id $targetPid -Force -ErrorAction Stop"
    return @{
        success = $res.success
        actionId = "process_terminate"
        title = if ($res.success) { "Process Terminated" } else { "Termination Failed" }
        message = if ($res.success) { "Stopped '$name' (PID $targetPid) cleanly." } else { $res.error }
    }
}

function Run-AllDiagnostics {
    $tests = @()
    $activeAdap = Get-PrimaryAdapter
    $adapName = if ($activeAdap) { $activeAdap.Name } else { "None" }
    $adapDesc = if ($activeAdap) { $activeAdap.InterfaceDescription } else { "No active physical adapter" }
    $gwRoute = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Sort-Object RouteMetric | Select-Object -First 1
    $gwIp = if ($gwRoute -and $gwRoute.NextHop) { $gwRoute.NextHop } else { "" }

    # 1. Real DNS Resolution Check
    $dnsSw = [System.Diagnostics.Stopwatch]::StartNew()
    $dnsRes = Resolve-DnsName -Name "google.com" -DnsOnly -QuickTimeout -ErrorAction SilentlyContinue
    $dnsSw.Stop()
    $dnsMs = [int]$dnsSw.ElapsedMilliseconds
    $dnsIp = if ($dnsRes) { ($dnsRes | Where-Object { $_.IPAddress } | Select-Object -First 1).IPAddress } else { "" }
    $tests += @{
        id = "dns_test"
        name = "DNS Resolution Check"
        status = if (!$dnsIp) { "failed" } elseif ($dnsMs -gt 120) { "warning" } else { "passed" }
        message = if ($dnsIp) { "Resolved google.com to $dnsIp in ${dnsMs}ms." } else { "Failed to resolve external domain name." }
        details = "Active DNS servers: $((Get-DnsDetails $adapName).ipv4Servers -join ', ')"
        suggestion = if ($dnsMs -gt 90 -or !$dnsIp) { "Switch to Cloudflare (1.1.1.1) or Google (8.8.8.8) in DNS Manager." } else { "DNS resolution latency is healthy." }
    }

    # 2. Real Gateway Reachability
    if ($gwIp) {
        $gwPing = Test-PingEndpoint $gwIp 2
        $tests += @{
            id = "gateway_test"
            name = "Default Gateway Reachability"
            status = if ($gwPing.packetsReceived -gt 0) { "passed" } else { "warning" }
            message = if ($gwPing.packetsReceived -gt 0) { "Default Gateway ($gwIp) responded in $($gwPing.avgMs)ms with $($gwPing.packetLossPercent)% loss." } else { "Gateway ($gwIp) did not answer ICMP ping." }
            details = "Route metric: $($gwRoute.RouteMetric)"
            suggestion = if ($gwPing.packetsReceived -gt 0) { "Local router link is responsive." } else { "Router may block ICMP or gateway is unreachable." }
        }
    } else {
        $tests += @{
            id = "gateway_test"
            name = "Default Gateway Reachability"
            status = "failed"
            message = "No IPv4 default gateway detected."
            details = "Interface: $adapName"
            suggestion = "Renew DHCP lease or check router cable/Wi-Fi association."
        }
    }

    # 3. Real Internet TCP 443 Connectivity
    $inetOk = $false
    $inetMs = 0
    $inetHost = "1.1.1.1"
    foreach ($target in @("1.1.1.1", "google.com")) {
        try {
            $sw443 = [System.Diagnostics.Stopwatch]::StartNew()
            $tcp443 = New-Object System.Net.Sockets.TcpClient
            $ar = $tcp443.BeginConnect($target, 443, $null, $null)
            if ($ar.AsyncWaitHandle.WaitOne(2000, $false) -and $tcp443.Connected) {
                $sw443.Stop()
                $inetOk = $true
                $inetMs = [int]$sw443.ElapsedMilliseconds
                $inetHost = $target
                $tcp443.Close()
                break
            }
            $tcp443.Close()
        } catch {}
    }
    $tests += @{
        id = "internet_test"
        name = "Internet Connectivity"
        status = if ($inetOk) { "passed" } else { "failed" }
        message = if ($inetOk) { "TCP/HTTPS handshake to ${inetHost}:443 succeeded in ${inetMs}ms." } else { "Unable to reach external internet endpoints on port 443." }
        details = "Verified live socket connection."
        suggestion = if ($inetOk) { "WAN internet route is active." } else { "Check ISP modem, firewall rules, or captive portal login." }
    }

    # 4. Real Latency & Jitter Check
    $wanPing = Test-PingEndpoint "1.1.1.1" 4
    $tests += @{
        id = "latency_jitter"
        name = "Latency & Jitter Stability"
        status = if ($wanPing.packetsReceived -eq 0) { "warning" } elseif ($wanPing.packetLossPercent -gt 0 -or $wanPing.jitterMs -gt 20) { "warning" } else { "passed" }
        message = if ($wanPing.packetsReceived -gt 0) { "Avg RTT: $($wanPing.avgMs)ms, Jitter: $($wanPing.jitterMs)ms, Loss: $($wanPing.packetLossPercent)%." } else { "ICMP ping timed out (status: $($wanPing.status))." }
        details = "Min/Max: $($wanPing.minMs)ms / $($wanPing.maxMs)ms"
        suggestion = if ($wanPing.jitterMs -gt 15) { "Enable Wi-Fi Maximum Performance & Disable Roaming Aggressiveness to reduce jitter." } else { "Latency and jitter are stable." }
    }

    # 5. Real Adapter & Advanced Driver Settings Audit
    if ($activeAdap) {
        $advState = Get-AdapterDriverState $activeAdap.Name
        $subOptimal = @($advState.properties | Where-Object { $_.recommendedValue -and !$_.isOptimal })
        $tests += @{
            id = "adapter_status"
            name = "Adapter Driver & Power Audit"
            status = if ($subOptimal.Count -gt 0 -or $advState.allowPowerOff) { "warning" } else { "passed" }
            message = if ($subOptimal.Count -gt 0) { "$adapDesc has $($subOptimal.Count) suboptimal driver property(ies) ($($subOptimal.displayName -join ', '))." } else { "$adapDesc is running with optimal driver settings." }
            details = "Link Speed: $($activeAdap.LinkSpeed) | Power-Off Allowed: $($advState.allowPowerOff)"
            suggestion = if ($subOptimal.Count -gt 0) { "Run Aggressive Optimizer or optimize adapter properties in Wi-Fi Optimizer tab." } else { "Driver configuration is tuned for maximum speed." }
        }
    }

    # 6. Real TCP Global Settings Check
    $tcpGlobal = netsh int tcp show global 2>$null
    $atMatch = ($tcpGlobal | Select-String "Receive Window Auto-Tuning Level\s*:\s*(\w+)")
    $rssMatch = ($tcpGlobal | Select-String "Receive-Side Scaling State\s*:\s*(\w+)")
    $atVal = if ($atMatch) { $atMatch.Matches[0].Groups[1].Value.Trim() } else { "unknown" }
    $rssVal = if ($rssMatch) { $rssMatch.Matches[0].Groups[1].Value.Trim() } else { "unknown" }
    $tcpHealthy = ($atVal -eq "normal" -and $rssVal -eq "enabled")
    $tests += @{
        id = "tcp_stack"
        name = "TCP Auto-Tuning & RSS Stack"
        status = if ($tcpHealthy) { "passed" } else { "warning" }
        message = "Auto-Tuning: '$atVal' | Receive-Side Scaling (RSS): '$rssVal'."
        details = "Inspected via netsh int tcp show global."
        suggestion = if ($tcpHealthy) { "Windows TCP scaling & multicore RSS are optimal." } else { "Apply TCP Auto-Tuning & RSS optimization." }
    }

    # 7. Real MTU 1500 Path Check (1472 DF payload)
    $mtuOk = $false
    try {
        $pMtu = New-Object System.Net.NetworkInformation.Ping
        $opts = New-Object System.Net.NetworkInformation.PingOptions(64, $true)
        $buf = New-Object byte[] 1472
        $mtuReply = $pMtu.Send("1.1.1.1", 1000, $buf, $opts)
        $mtuOk = ($mtuReply.Status -eq "Success")
        $pMtu.Dispose()
    } catch {}
    $tests += @{
        id = "mtu_path"
        name = "MTU Path Verification (1500 Bytes)"
        status = if ($mtuOk) { "passed" } else { "warning" }
        message = if ($mtuOk) { "Standard 1500-byte unfragmented frames succeeded to 1.1.1.1." } else { "1472-byte DF ICMP frame did not receive reply (ICMP or MTU limit)." }
        details = "Tested with DontFragment=True, Payload=1472 bytes."
        suggestion = if ($mtuOk) { "No MTU fragmentation bottleneck detected." } else { "May simply reflect network ICMP size filtering." }
    }

    return $tests
}

function Run-RealNetworkRepair($action) {
    $adap = Get-PrimaryAdapter
    $adapName = if ($adap) { $adap.Name } else { "Wi-Fi" }

    switch ($action) {
        "flush_dns" {
            Clear-DnsClientCache
            return @{
                success = $true
                actionId = "flush_dns"
                title = "DNS Cache Flushed"
                message = "Executed Clear-DnsClientCache across Windows DNS Resolver."
            }
        }
        "renew_dhcp" {
            ipconfig /release 2>$null | Out-Null
            Start-Sleep -Milliseconds 300
            ipconfig /renew 2>$null | Out-Null
            return @{
                success = $true
                actionId = "renew_dhcp"
                title = "DHCP Lease Renewed"
                message = "Executed ipconfig /release and ipconfig /renew on active interfaces."
            }
        }
        "restart_adapter" {
            $res = Invoke-ElevatedCommandBlock "Restart-NetAdapter -Name '$($adapName.Replace("'","''"))' -Confirm:`$false -ErrorAction Stop"
            return @{
                success = $res.success
                actionId = "restart_adapter"
                title = if ($res.success) { "Adapter Restarted" } else { "Adapter Restart Failed" }
                message = if ($res.success) { "Power-cycled '$adapName' driver cleanly." } else { $res.error }
            }
        }
        "reset_winsock" {
            $res = Invoke-ElevatedCommandBlock "netsh winsock reset"
            return @{
                success = $res.success
                actionId = "reset_winsock"
                title = if ($res.success) { "Winsock Catalog Reset" } else { "Winsock Reset Failed" }
                message = if ($res.success) { "Winsock catalog reset to Windows defaults. Please restart your PC for changes to take full effect." } else { $res.error }
                requiresRestart = $res.success
            }
        }
        "reset_tcpip" {
            $res = Invoke-ElevatedCommandBlock "netsh int ip reset"
            return @{
                success = $res.success
                actionId = "reset_tcpip"
                title = if ($res.success) { "TCP/IP Stack Reset" } else { "TCP/IP Reset Failed" }
                message = if ($res.success) { "Core TCP/IP stack parameters reset. Please restart your PC." } else { $res.error }
                requiresRestart = $res.success
            }
        }
        default {
            return @{ success = $false; actionId = $action; title = "Unknown Action"; message = "Unsupported repair action '$action'." }
        }
    }
}

function Save-BackupRecord($profileName, $note, $extraAdapterChanges) {
    try {
        $adap = Get-PrimaryAdapter
        $adapName = if ($adap) { $adap.Name } else { "Wi-Fi" }
        $dns = Get-DnsDetails $adapName

        $tcpGlobal = netsh int tcp show global 2>$null
        $atMatch = ($tcpGlobal | Select-String "Receive Window Auto-Tuning Level\s*:\s*(\w+)")
        $rssMatch = ($tcpGlobal | Select-String "Receive-Side Scaling State\s*:\s*(\w+)")
        $tcpVal = if ($atMatch) { $atMatch.Matches[0].Groups[1].Value.Trim() } else { "normal" }
        $rssVal = if ($rssMatch) { $rssMatch.Matches[0].Groups[1].Value.Trim() } else { "enabled" }

        $wudoVal = (Get-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\DeliveryOptimization" -ErrorAction SilentlyContinue).DODownloadMode
        $pwrIdx = Get-RealWifiPowerIndex
        $regPath = Get-NicRegistryKeyPath $adapName
        $pnpVal = if ($regPath) { (Get-ItemProperty -Path $regPath -ErrorAction SilentlyContinue).PnPCapabilities } else { $null }

        $record = @{
            id = [Guid]::NewGuid().ToString()
            timestamp = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
            dateStr = [DateTime]::Now.ToString("yyyy-MM-dd HH:mm:ss")
            profileName = $profileName
            adapterName = $adapName
            dnsServers = if ($dns.ipv4Servers.Count -gt 0) { @($dns.ipv4Servers) } else { @() }
            isDhcp = $dns.isDhcp
            tcpAutoTuning = $tcpVal
            rssState = $rssVal
            wudoPaused = ($wudoVal -eq 1)
            wudoMode = $wudoVal
            wifiPowerPlan = switch ($pwrIdx) { 0 { "HighPerformance" } 2 { "Balanced" } 3 { "PowerSaver" } default { "Unknown ($pwrIdx)" } }
            wifiPowerIndex = $pwrIdx
            pnpCapabilities = $pnpVal
            adapterPropertiesBackup = if ($extraAdapterChanges) { @($extraAdapterChanges) } else { @() }
            note = $note
        }

        $historyList = @($record)
        if (Test-Path $HistoryFile) {
            $content = Get-Content $HistoryFile -Raw -ErrorAction SilentlyContinue
            if (![string]::IsNullOrWhiteSpace($content) -and ($content.Trim().StartsWith("[") -or $content.Trim().StartsWith("{"))) {
                try {
                    $existing = $content | ConvertFrom-Json
                    if ($existing) {
                        $historyList = @($record) + @($existing | Select-Object -First 30)
                    }
                } catch {}
            }
        }
        $json = ConvertTo-SafeJsonArray $historyList
        $json | Set-Content $HistoryFile -Force -ErrorAction SilentlyContinue
        return $record
    } catch {
        Write-Warning "Save-BackupRecord error: $_"
        return @{ id = [Guid]::NewGuid().ToString(); profileName = $profileName }
    }
}

function Get-RealOptimizationItems {
    $adap = Get-PrimaryAdapter
    $adapName = if ($adap) { $adap.Name } else { "Wi-Fi" }
    $dns = Get-DnsDetails $adapName
    $tcpGlobal = netsh int tcp show global 2>$null
    $atMatch = ($tcpGlobal | Select-String "Receive Window Auto-Tuning Level\s*:\s*(\w+)")
    $rssMatch = ($tcpGlobal | Select-String "Receive-Side Scaling State\s*:\s*(\w+)")
    $atVal = if ($atMatch) { $atMatch.Matches[0].Groups[1].Value.Trim() } else { "unknown" }
    $rssVal = if ($rssMatch) { $rssMatch.Matches[0].Groups[1].Value.Trim() } else { "unknown" }
    $pwrIdx = Get-RealWifiPowerIndex
    $pwrLabel = if ($pwrIdx -eq 0) { "Maximum Performance (0)" } else { "Power Saving / Balanced ($pwrIdx)" }
    $wudoMode = (Get-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\DeliveryOptimization" -ErrorAction SilentlyContinue).DODownloadMode
    $wudoLabel = if ($wudoMode -eq 1) { "LAN Only (Mode 1)" } else { "Default P2P" }

    $advState = Get-AdapterDriverState $adapName
    $subCount = @($advState.properties | Where-Object { $_.recommendedValue -and !$_.isOptimal }).Count

    $dnsCur = if ($dns.ipv4Servers.Count -gt 0) { $dns.ipv4Servers -join ", " } else { "DHCP Default" }

    return @(
        @{
            id = "flush_dns"
            title = "Flush DNS Resolver Cache"
            category = "dns"
            level = "safe"
            description = "Purges stale or slow DNS lookup entries directly via Windows DNS Client."
            technicalDetails = "Executes Clear-DnsClientCache on local resolver."
            currentValue = "Active Cache"
            recommendedValue = "Clean Cache"
            requiresAdmin = $false
            reversible = $true
            isEnabled = $true
        },
        @{
            id = "tcp_autotuning"
            title = "TCP Window Auto-Tuning Optimization"
            category = "tcp"
            level = "safe"
            description = "Configures Windows TCP Receive Window scaling to 'normal' so high-speed downloads use full window capacity."
            technicalDetails = "netsh int tcp set global autotuninglevel=normal (Verified against active state)."
            currentValue = $atVal
            recommendedValue = "normal"
            requiresAdmin = $true
            reversible = $true
            isEnabled = $true
        },
        @{
            id = "rss_verification"
            title = "Receive-Side Scaling (RSS) Multicore Distribution"
            category = "tcp"
            level = "safe"
            description = "Spreads incoming network packet interrupts across multiple CPU cores instead of choking Core 0."
            technicalDetails = "netsh int tcp set global rss=enabled"
            currentValue = $rssVal
            recommendedValue = "enabled"
            requiresAdmin = $true
            reversible = $true
            isEnabled = $true
        },
        @{
            id = "adapter_speed_props"
            title = "Adapter Throughput Booster, MIMO & Channel Width"
            category = "adapter"
            level = "aggressive"
            description = "Sets Throughput Booster=Enabled, MIMO Power Save=No SMPS, Channel Width=Auto, Fat Channel Intolerant=Disabled, Preferred Band=5GHz, Roaming=Medium-Low, and disables NIC power-off sleep."
            technicalDetails = "Set-NetAdapterAdvancedProperty + PnPCapabilities on $adapName (hardware-validated values)."
            currentValue = if ($subCount -eq 0 -and !$advState.allowPowerOff) { "Optimal" } else { "$subCount suboptimal setting(s)" }
            recommendedValue = "Peak Download Tuning"
            requiresAdmin = $true
            reversible = $true
            isEnabled = $true
        },
        @{
            id = "wifi_power_plan"
            title = "Wireless Adapter Maximum Performance Power Policy"
            category = "power"
            level = "aggressive"
            description = "Disables Windows AC/DC Wi-Fi power-saving sleep states that introduce packet jitter and speed drops."
            technicalDetails = "powercfg /setacvalueindex & /setdcvalueindex 12bbebe6-58d6-4636-95bb-3217ef867c1a = 0"
            currentValue = $pwrLabel
            recommendedValue = "Maximum Performance (0)"
            requiresAdmin = $false
            reversible = $true
            isEnabled = $true
        },
        @{
            id = "wudo_pause"
            title = "Disable Windows Delivery Optimization Internet P2P"
            category = "system"
            level = "aggressive"
            description = "Stops Windows Update from uploading update chunks to external internet peers while you download."
            technicalDetails = "Sets DeliveryOptimization DODownloadMode = 1 (LAN Only)."
            currentValue = $wudoLabel
            recommendedValue = "LAN Only (Mode 1)"
            requiresAdmin = $false
            reversible = $true
            isEnabled = $true
        },
        @{
            id = "cloud_dns"
            title = "Switch to High-Speed Cloudflare Anycast DNS (1.1.1.1)"
            category = "dns"
            level = "aggressive"
            description = "Replaces ISP DNS with Cloudflare Anycast (1.1.1.1 / 1.0.0.1) with full DHCP rollback saved."
            technicalDetails = "Set-DnsClientServerAddress on $adapName ($dnsCur -> 1.1.1.1, 1.0.0.1)."
            currentValue = $dnsCur
            recommendedValue = "1.1.1.1, 1.0.0.1"
            requiresAdmin = $true
            reversible = $true
            isEnabled = $true
        }
    )
}

function Apply-RealOptimizations($profile) {
    $adap = Get-PrimaryAdapter
    $adapName = if ($adap) { $adap.Name } else { "Wi-Fi" }

    # Pre-capture current adapter properties that would change in aggressive mode for full rollback
    $backupChanges = @()
    if ($profile -eq "aggressive") {
        $adv = Get-NetAdapterAdvancedProperty -Name $adapName -ErrorAction SilentlyContinue
        foreach ($item in $adv) {
            $meta = Get-PropertyRecommendation $item
            if ($meta.recommendedValue -and ($item.DisplayValue -ne $meta.recommendedValue)) {
                $backupChanges += @{
                    keyword = $item.RegistryKeyword
                    displayName = $item.DisplayName
                    previousValue = $item.DisplayValue
                    newValue = $meta.recommendedValue
                }
            }
        }
    }

    Save-BackupRecord "Optimization Profile: $profile" "Full pre-change baseline snapshot ($adapName)" $backupChanges | Out-Null

    $results = @()

    # 1. Clear DNS Cache
    Clear-DnsClientCache
    $results += @{
        success = $true
        actionId = "flush_dns"
        title = "DNS Resolver Cache Flushed"
        message = "Cleared Windows local DNS cache."
        previousValue = "Cached"
        newValue = "Flushed"
    }

    # 2 & 3. Real TCP Auto-Tuning + RSS in a single elevated call if needed
    $tcpGlobal = netsh int tcp show global 2>$null
    $atMatch = ($tcpGlobal | Select-String "Receive Window Auto-Tuning Level\s*:\s*(\w+)")
    $rssMatch = ($tcpGlobal | Select-String "Receive-Side Scaling State\s*:\s*(\w+)")
    $curAt = if ($atMatch) { $atMatch.Matches[0].Groups[1].Value.Trim() } else { "unknown" }
    $curRss = if ($rssMatch) { $rssMatch.Matches[0].Groups[1].Value.Trim() } else { "unknown" }

    if ($curAt -ne "normal" -or $curRss -ne "enabled") {
        $tcpScript = @"
netsh int tcp set global autotuninglevel=normal
netsh int tcp set global rss=enabled
"@
        $tcpExec = Invoke-ElevatedCommandBlock $tcpScript
        $tcpAfter = netsh int tcp show global 2>$null
        $afterAt = ($tcpAfter | Select-String "Receive Window Auto-Tuning Level\s*:\s*(\w+)").Matches[0].Groups[1].Value.Trim()
        $afterRss = ($tcpAfter | Select-String "Receive-Side Scaling State\s*:\s*(\w+)").Matches[0].Groups[1].Value.Trim()

        $results += @{
            success = ($tcpExec.success -and $afterAt -eq "normal")
            actionId = "tcp_autotuning"
            title = "TCP Window Auto-Tuning"
            message = if ($afterAt -eq "normal") { "Set TCP Receive Window Auto-Tuning to 'normal' (Verified)." } else { $tcpExec.error }
            previousValue = $curAt
            newValue = $afterAt
        }
        $results += @{
            success = ($tcpExec.success -and $afterRss -eq "enabled")
            actionId = "rss_verification"
            title = "RSS Multicore Distribution"
            message = if ($afterRss -eq "enabled") { "Enabled Receive-Side Scaling across CPU cores (Verified)." } else { $tcpExec.error }
            previousValue = $curRss
            newValue = $afterRss
        }
    } else {
        $results += @{
            success = $true
            actionId = "tcp_autotuning"
            title = "TCP Auto-Tuning Verified"
            message = "Confirmed TCP Receive Window Auto-Tuning is set to 'normal'."
            previousValue = $curAt
            newValue = "normal"
        }
        $results += @{
            success = $true
            actionId = "rss_verification"
            title = "RSS Multicore Distribution"
            message = "Confirmed Receive-Side Scaling (RSS) is 'enabled'."
            previousValue = $curRss
            newValue = "enabled"
        }
    }

    if ($profile -eq "aggressive") {
        # 4. Delivery Optimization P2P disable
        try {
            if (!(Test-Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\DeliveryOptimization")) {
                New-Item -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\DeliveryOptimization" -Force | Out-Null
            }
            $prevWudo = (Get-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\DeliveryOptimization" -ErrorAction SilentlyContinue).DODownloadMode
            Set-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\DeliveryOptimization" -Name "DODownloadMode" -Value 1 -Type DWord -ErrorAction Stop
            $afterWudo = (Get-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\DeliveryOptimization").DODownloadMode
            $results += @{
                success = ($afterWudo -eq 1)
                actionId = "wudo_p2p"
                title = "Windows Delivery Optimization"
                message = "Set DODownloadMode=1 (LAN only; external P2P uploads disabled)."
                previousValue = "$prevWudo"
                newValue = "LAN Only (Mode 1)"
            }
        } catch {
            $results += @{
                success = $false
                actionId = "wudo_p2p"
                title = "Windows Delivery Optimization"
                message = $_.Exception.Message
            }
        }

        # 5. Wi-Fi Power Policy Maximum Performance
        $pwrRes = Set-WifiPowerProfileReal "HighPerformance"
        $results += $pwrRes

        # 6. Real Hardware Adapter Speed Properties (Throughput Booster, MIMO No SMPS, Channel Width Auto, Preferred Band, Roaming, PnPCapabilities)
        $adapResults = Optimize-AdapterPropertiesBatch $adapName
        $results += $adapResults
    }

    return $results
}

function Apply-RealCustomOptimizations($itemIds) {
    $adap = Get-PrimaryAdapter
    $adapName = if ($adap) { $adap.Name } else { "Wi-Fi" }
    Save-BackupRecord "Custom Optimizations" "Snapshot before custom tweaks ($($itemIds -join ', '))" @() | Out-Null

    $results = @()
    foreach ($id in $itemIds) {
        switch ($id) {
            "flush_dns" {
                Clear-DnsClientCache
                $results += @{ success = $true; actionId = $id; title = "DNS Cache Flushed"; message = "Cleared local Windows DNS resolver cache." }
            }
            "cloud_dns" {
                $dRes = Set-SystemDns $adapName @("1.1.1.1", "1.0.0.1") @()
                $results += @{
                    success = $dRes.success
                    actionId = $id
                    title = if ($dRes.success) { "Cloudflare Anycast DNS Applied" } else { "DNS Update Failed" }
                    message = if ($dRes.success) { "Verified DNS 1.1.1.1, 1.0.0.1 active on $adapName." } else { $dRes.error }
                }
            }
            "tcp_autotuning" {
                $curAt = ((netsh int tcp show global 2>$null) | Select-String "Receive Window Auto-Tuning Level\s*:\s*(\w+)").Matches[0].Groups[1].Value.Trim()
                if ($curAt -eq "normal") {
                    $results += @{ success = $true; actionId = $id; title = "TCP Auto-Tuning Verified"; message = "Confirmed TCP Receive Window Auto-Tuning is set to 'normal'." }
                } else {
                    $r = Invoke-ElevatedCommandBlock "netsh int tcp set global autotuninglevel=normal"
                    $results += @{ success = $r.success; actionId = $id; title = "TCP Auto-Tuning"; message = if ($r.success) { "TCP Auto-Tuning set to 'normal'." } else { $r.error } }
                }
            }
            "rss_verification" {
                $curRss = ((netsh int tcp show global 2>$null) | Select-String "Receive-Side Scaling State\s*:\s*(\w+)").Matches[0].Groups[1].Value.Trim()
                if ($curRss -eq "enabled") {
                    $results += @{ success = $true; actionId = $id; title = "RSS Multicore Verified"; message = "Confirmed Receive-Side Scaling (RSS) is 'enabled'." }
                } else {
                    $r = Invoke-ElevatedCommandBlock "netsh int tcp set global rss=enabled"
                    $results += @{ success = $r.success; actionId = $id; title = "RSS Multicore"; message = if ($r.success) { "Receive-Side Scaling enabled." } else { $r.error } }
                }
            }
            "adapter_speed_props" {
                $results += (Optimize-AdapterPropertiesBatch $adapName)
            }
            "wifi_power_plan" {
                $results += (Set-WifiPowerProfileReal "HighPerformance")
            }
            "wudo_pause" {
                if (!(Test-Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\DeliveryOptimization")) {
                    New-Item -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\DeliveryOptimization" -Force | Out-Null
                }
                Set-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\DeliveryOptimization" -Name "DODownloadMode" -Value 1 -Type DWord
                $results += @{ success = $true; actionId = $id; title = "Delivery Optimization"; message = "Set DODownloadMode=1 (Internet P2P disabled)." }
            }
            default {
                $results += @{ success = $false; actionId = $id; title = "Unknown Item"; message = "Unrecognized optimization ID '$id'." }
            }
        }
    }
    return $results
}

function Rollback-RealSnapshot($backupId) {
    $rec = $null
    if (Test-Path $HistoryFile) {
        $content = Get-Content $HistoryFile -Raw -ErrorAction SilentlyContinue
        if ($content -and $content.Trim().StartsWith("[")) {
            $arr = $content | ConvertFrom-Json
            $rec = ($arr | Where-Object { $_.id -eq $backupId } | Select-Object -First 1)
            if (!$rec -and $arr.Count -gt 0) { $rec = $arr[0] }
        }
    }

    if (!$rec) {
        return @{
            success = $false
            actionId = "rollback"
            title = "Snapshot Not Found"
            message = "No baseline snapshot found to roll back."
        }
    }

    $adapName = if ($rec.adapterName) { $rec.adapterName } else { "Wi-Fi" }
    $restoredParts = @()

    # 1. Restore DNS
    if ($rec.isDhcp) {
        $d = Restore-SystemDns $adapName
        if ($d.success) { $restoredParts += "DNS -> DHCP" }
    } elseif ($rec.dnsServers -and $rec.dnsServers.Count -gt 0) {
        $d = Set-SystemDns $adapName $rec.dnsServers @()
        if ($d.success) { $restoredParts += "DNS -> $($rec.dnsServers -join ', ')" }
    }

    # 2. Restore Power Plan
    if ($null -ne $rec.wifiPowerIndex -and $rec.wifiPowerIndex -ge 0) {
        $idx = [int]$rec.wifiPowerIndex
        powercfg /setacvalueindex SCHEME_CURRENT 19cbb8fa-5279-450e-9fac-8a3d5fedd0c1 12bbebe6-58d6-4636-95bb-3217ef867c1a $idx 2>$null
        powercfg /setdcvalueindex SCHEME_CURRENT 19cbb8fa-5279-450e-9fac-8a3d5fedd0c1 12bbebe6-58d6-4636-95bb-3217ef867c1a $idx 2>$null
        powercfg /setactive SCHEME_CURRENT 2>$null
        $restoredParts += "Wi-Fi Power Index -> $idx"
    }

    # 3. Restore WUDO Mode
    try {
        if ($null -ne $rec.wudoMode) {
            Set-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\DeliveryOptimization" -Name "DODownloadMode" -Value ([int]$rec.wudoMode) -Type DWord
        } else {
            Remove-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\DeliveryOptimization" -Name "DODownloadMode" -ErrorAction SilentlyContinue
        }
        $restoredParts += "Delivery Optimization restored"
    } catch {}

    # 4. Restore Adapter Advanced Properties + PnPCapabilities in one elevated batch
    $elevCmds = @()
    $escapedAdapter = $adapName.Replace("'", "''")
    if ($rec.adapterPropertiesBackup -and $rec.adapterPropertiesBackup.Count -gt 0) {
        foreach ($prop in $rec.adapterPropertiesBackup) {
            if ($prop.keyword -and $prop.previousValue) {
                $elevCmds += "Set-NetAdapterAdvancedProperty -Name '$escapedAdapter' -RegistryKeyword '$($prop.keyword.Replace("'","''"))' -DisplayValue '$($prop.previousValue.Replace("'","''"))' -NoRestart -ErrorAction SilentlyContinue"
            }
        }
        $restoredParts += "$($rec.adapterPropertiesBackup.Count) NIC driver properties"
    }
    if ($null -ne $rec.pnpCapabilities) {
        $regPath = Get-NicRegistryKeyPath $adapName
        if ($regPath) {
            $elevCmds += "Set-ItemProperty -Path '$regPath' -Name 'PnPCapabilities' -Value $([int]$rec.pnpCapabilities) -Type DWord -ErrorAction SilentlyContinue"
            $restoredParts += "PnPCapabilities -> $($rec.pnpCapabilities)"
        }
    }
    if ($elevCmds.Count -gt 0) {
        $elevCmds += "Restart-NetAdapter -Name '$escapedAdapter' -Confirm:`$false -ErrorAction SilentlyContinue"
        Invoke-ElevatedCommandBlock ($elevCmds -join "`r`n") | Out-Null
    }

    Clear-DnsClientCache

    return @{
        success = $true
        actionId = "rollback"
        title = "Configuration Restored"
        message = "Restored snapshot '$($rec.profileName)': $($restoredParts -join ', ')."
    }
}

# Start HTTP API & Frontend Server
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://127.0.0.1:$Port/")
$listener.Start()
Write-Host "NetBoost Pro Agent v$($script:AgentVersion) active at http://127.0.0.1:$Port/ (Admin: $(Test-IsAdministrator))"

$shouldExit = $false
while ($listener.IsListening -and !$shouldExit) {
    $context = $null
    $response = $null
    try {
        $context = $listener.GetContext()
        $request = $context.Request
        $response = $context.Response

        $response.Headers.Add("Access-Control-Allow-Origin", "*")
        $response.Headers.Add("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        $response.Headers.Add("Access-Control-Allow-Headers", "Content-Type")

        if ($request.HttpMethod -eq "OPTIONS") {
            $response.StatusCode = 200
            $response.Close()
            continue
        }

        $path = $request.Url.AbsolutePath

        # Serve static frontend bundle
        if (!$path.StartsWith("/api/")) {
            $distDir = (Resolve-Path "$PSScriptRoot\..\dist" -ErrorAction SilentlyContinue).Path
            if ($distDir -and (Test-Path $distDir)) {
                $relPath = $path.TrimStart('/').Replace('/', '\')
                if (!$relPath) { $relPath = "index.html" }
                $filePath = Join-Path $distDir $relPath
                if (!(Test-Path $filePath) -or (Get-Item $filePath).PSIsContainer) {
                    $filePath = Join-Path $distDir "index.html"
                }
                if (Test-Path $filePath) {
                    $bytes = [System.IO.File]::ReadAllBytes($filePath)
                    $ext = [System.IO.Path]::GetExtension($filePath).ToLower()
                    $contentType = switch ($ext) {
                        ".html"  { "text/html; charset=utf-8" }
                        ".js"    { "application/javascript; charset=utf-8" }
                        ".css"   { "text/css; charset=utf-8" }
                        ".json"  { "application/json; charset=utf-8" }
                        ".png"   { "image/png" }
                        ".svg"   { "image/svg+xml" }
                        ".ico"   { "image/x-icon" }
                        ".woff2" { "font/woff2" }
                        default  { "application/octet-stream" }
                    }
                    $response.ContentType = $contentType
                    $response.ContentLength64 = $bytes.Length
                    $response.OutputStream.Write($bytes, 0, $bytes.Length)
                    $response.Close()
                    continue
                }
            }
        }

        $body = ""
        if ($request.HasEntityBody) {
            $reader = New-Object System.IO.StreamReader($request.InputStream, $request.ContentEncoding)
            $body = $reader.ReadToEnd()
            $reader.Close()
        }
        $params = if ($body) { try { $body | ConvertFrom-Json } catch { @{} } } else { @{} }

        $outputObj = $null

        switch ($path) {
            "/api/get_system_specs" {
                $outputObj = Get-HardwareSpecs
            }
            "/api/get_network_adapters" {
                $outputObj = @{ __rawJson = (ConvertTo-SafeJsonArray (Get-AdaptersList)) }
            }
            "/api/get_realtime_metrics" {
                $outputObj = Get-LiveMetrics
            }
            "/api/test_latency_packet_loss" {
                $outputObj = Test-PingEndpoint $params.host $params.count
            }
            "/api/get_dns_configuration" {
                $outputObj = Get-DnsDetails $params.adapterName
            }
            "/api/benchmark_dns_servers" {
                $outputObj = @{ __rawJson = (ConvertTo-SafeJsonArray (Benchmark-DnsServers)) }
            }
            "/api/apply_dns_configuration" {
                $adap = if ($params.adapterName) { $params.adapterName } else { (Get-PrimaryAdapter).Name }
                if (!$adap) { $adap = "Wi-Fi" }
                Save-BackupRecord "Pre-DNS Modification ($adap)" "Snapshot before applying DNS $($params.ipv4Servers -join ', ')" @() | Out-Null
                $servers = @($params.ipv4Servers)
                $v6 = if ($params.ipv6Servers) { @($params.ipv6Servers) } else { @() }
                $dnsRes = Set-SystemDns $adap $servers $v6
                $outputObj = @{
                    success = $dnsRes.success
                    actionId = "dns_apply"
                    title = if ($dnsRes.success) { "DNS Updated (Verified)" } else { "DNS Update Failed" }
                    message = if ($dnsRes.success) { "Active DNS on '$adap' is now $($dnsRes.updatedConfig.ipv4Servers -join ', ')." } else { $dnsRes.error }
                    newValue = ($dnsRes.updatedConfig.ipv4Servers -join ", ")
                    updatedConfig = $dnsRes.updatedConfig
                }
            }
            "/api/restore_dns_configuration" {
                $adap = if ($params.adapterName) { $params.adapterName } else { (Get-PrimaryAdapter).Name }
                if (!$adap) { $adap = "Wi-Fi" }
                Save-BackupRecord "Pre-DNS Restore ($adap)" "Snapshot before restoring automatic DHCP DNS" @() | Out-Null
                $dnsRes = Restore-SystemDns $adap
                $outputObj = @{
                    success = $dnsRes.success
                    actionId = "dns_restore"
                    title = if ($dnsRes.success) { "Automatic DHCP DNS Restored" } else { "DNS Restore Failed" }
                    message = if ($dnsRes.success) { "Restored DHCP DNS on '$adap'." } else { $dnsRes.error }
                    newValue = "DHCP Automatic"
                    updatedConfig = $dnsRes.updatedConfig
                }
            }
            "/api/get_wifi_details" {
                $outputObj = Get-WifiInfo
            }
            "/api/set_wifi_power_profile" {
                Save-BackupRecord "Pre-Power Profile ($($params.profile))" "Snapshot before changing Wi-Fi power profile" @() | Out-Null
                $outputObj = Set-WifiPowerProfileReal $params.profile
            }
            "/api/get_adapter_driver_state" {
                $outputObj = Get-AdapterDriverState $params.adapterName
            }
            "/api/set_adapter_advanced_property" {
                $adap = if ($params.adapterName) { $params.adapterName } else { (Get-PrimaryAdapter).Name }
                $curProp = Get-NetAdapterAdvancedProperty -Name $adap -RegistryKeyword $params.registryKeyword -ErrorAction SilentlyContinue
                $bk = if ($curProp) { @(@{ keyword = $curProp.RegistryKeyword; displayName = $curProp.DisplayName; previousValue = $curProp.DisplayValue; newValue = $params.displayValue }) } else { @() }
                Save-BackupRecord "Adapter Property: $($params.registryKeyword)" "Snapshot before changing $($params.registryKeyword) to $($params.displayValue)" $bk | Out-Null
                $outputObj = Set-SingleAdapterAdvancedProperty $adap $params.registryKeyword $params.displayValue
            }
            "/api/set_adapter_power_management" {
                $adap = if ($params.adapterName) { $params.adapterName } else { (Get-PrimaryAdapter).Name }
                Save-BackupRecord "Adapter Power Management" "Snapshot before toggling NIC sleep capability" @() | Out-Null
                $pRes = Set-AdapterPowerAllowTurnOff $adap ([bool]$params.allowPowerOff)
                $outputObj = @{
                    success = $pRes.success
                    actionId = "adapter_power_mgmt"
                    title = if ($pRes.success) { "Power Management Updated" } else { "Power Management Failed" }
                    message = if ($pRes.success) { "NIC power-off saving set to '$($params.allowPowerOff)' (PnPCapabilities=$($pRes.newValue))." } else { $pRes.error }
                }
            }
            "/api/optimize_adapter_for_speed" {
                $adap = if ($params.adapterName) { $params.adapterName } else { (Get-PrimaryAdapter).Name }
                $adv = Get-NetAdapterAdvancedProperty -Name $adap -ErrorAction SilentlyContinue
                $bk = @()
                foreach ($it in $adv) {
                    $m = Get-PropertyRecommendation $it
                    if ($m.recommendedValue -and $it.DisplayValue -ne $m.recommendedValue) {
                        $bk += @{ keyword = $it.RegistryKeyword; displayName = $it.DisplayName; previousValue = $it.DisplayValue; newValue = $m.recommendedValue }
                    }
                }
                Save-BackupRecord "Adapter Speed Tune ($adap)" "Full NIC driver & power baseline before download optimization" $bk | Out-Null
                $outputObj = @{ __rawJson = (ConvertTo-SafeJsonArray (Optimize-AdapterPropertiesBatch $adap)) }
            }
            "/api/detect_steam" {
                $outputObj = Get-SteamDetails
            }
            "/api/get_steam_metrics" {
                $outputObj = Get-SteamDetails
            }
            "/api/toggle_steam_download_mode" {
                $outputObj = Toggle-SteamDownloadModeReal ([bool]$params.enable)
            }
            "/api/get_network_processes" {
                $outputObj = @{ __rawJson = (ConvertTo-SafeJsonArray (Get-ProcessList)) }
            }
            "/api/terminate_network_process" {
                $outputObj = Terminate-RealProcess ([int]$params.pid)
            }
            "/api/run_diagnostics" {
                $outputObj = @{ __rawJson = (ConvertTo-SafeJsonArray (Run-AllDiagnostics)) }
            }
            "/api/run_network_repair" {
                $outputObj = Run-RealNetworkRepair $params.action
            }
            "/api/get_optimization_items" {
                $outputObj = @{ __rawJson = (ConvertTo-SafeJsonArray (Get-RealOptimizationItems)) }
            }
            "/api/apply_optimization_profile" {
                $outputObj = @{ __rawJson = (ConvertTo-SafeJsonArray (Apply-RealOptimizations $params.profile)) }
            }
            "/api/apply_custom_optimizations" {
                $outputObj = @{ __rawJson = (ConvertTo-SafeJsonArray (Apply-RealCustomOptimizations $params.itemIds)) }
            }
            "/api/get_optimization_history" {
                if (Test-Path $HistoryFile) {
                    $content = Get-Content $HistoryFile -Raw -ErrorAction SilentlyContinue
                    if (![string]::IsNullOrWhiteSpace($content) -and ($content.Trim().StartsWith("[") -or $content.Trim().StartsWith("{"))) {
                        $parsed = $content | ConvertFrom-Json
                        $outputObj = @{ __rawJson = (ConvertTo-SafeJsonArray $parsed) }
                    } else {
                        $outputObj = @{ __rawJson = "[]" }
                    }
                } else {
                    $outputObj = @{ __rawJson = "[]" }
                }
            }
            "/api/rollback_optimization" {
                $outputObj = Rollback-RealSnapshot $params.backupId
            }
            "/api/create_system_restore_point" {
                $desc = if ($params.description) { $params.description } else { "NetBoost Pro Restore Point" }
                $rCmd = "Enable-ComputerRestore -Drive `"$($env:SystemDrive)\`" -ErrorAction SilentlyContinue; Checkpoint-Computer -Description `"$($desc.Replace('"',''))`" -RestorePointType `"MODIFY_SETTINGS`" -ErrorAction Stop"
                $res = Invoke-ElevatedCommandBlock $rCmd
                $outputObj = @{
                    success = $res.success
                    actionId = "restore_point"
                    title = if ($res.success) { "Recovery Point Created" } else { "Recovery Point Notice" }
                    message = if ($res.success) { "Created Windows System Restore point '$desc'." } else { $res.error }
                }
            }
            "/api/export_diagnostic_report" {
                $desktopDir = [Environment]::GetFolderPath("Desktop")
                $reportPath = Join-Path $desktopDir "NetBoost_Diagnostic_Report.txt"
                $specs = Get-HardwareSpecs
                $adaps = Get-AdaptersList
                $diag = Run-AllDiagnostics
                $tcpOut = (netsh int tcp show global 2>$null) -join "`r`n"
                $lines = @(
                    "================================================================",
                    "  NETBOOST PRO - REAL-TIME DIAGNOSTIC AUDIT REPORT",
                    "  Generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')",
                    "================================================================",
                    "System: $($specs.manufacturer) $($specs.model) | $($specs.osName) (Build $($specs.osBuild))",
                    "CPU: $($specs.cpuName) | RAM: $($specs.totalMemoryGb) GB | Admin: $($specs.isAdmin)",
                    "",
                    "--- NETWORK ADAPTERS ---",
                    ($adaps | ConvertTo-Json -Depth 4),
                    "",
                    "--- LIVE DIAGNOSTIC TESTS ---",
                    ($diag | ForEach-Object { "[$($_.status.ToUpper())] $($_.name): $($_.message) ($($_.details))" }),
                    "",
                    "--- TCP GLOBAL PARAMETERS ---",
                    $tcpOut
                )
                $lines | Set-Content $reportPath -Force -ErrorAction SilentlyContinue
                $outputObj = $reportPath
            }
            "/api/elevate_agent" {
                if (Test-IsAdministrator) {
                    $outputObj = @{ success = $true; actionId = "elevate"; title = "Already Elevated"; message = "Backend agent is already running with Administrator privileges." }
                } else {
                    try {
                        $scriptSelf = $PSCommandPath
                        Start-Process powershell.exe -ArgumentList "-ExecutionPolicy Bypass -NoProfile -WindowStyle Hidden -File `"$scriptSelf`" -Port $Port" -Verb RunAs
                        $shouldExit = $true
                        $outputObj = @{ success = $true; actionId = "elevate"; title = "Agent Elevated"; message = "Restarted backend service with Administrator privileges." }
                    } catch {
                        $outputObj = @{ success = $false; actionId = "elevate"; title = "Elevation Cancelled"; message = $_.Exception.Message }
                    }
                }
            }
            "/api/shutdown" {
                $shouldExit = $true
                $outputObj = @{ status = "stopping" }
            }
            default {
                $outputObj = @{ status = "ok"; message = "NetBoost Pro Agent v$($script:AgentVersion)" }
            }
        }

        $jsonStr = ""
        if ($outputObj -is [hashtable] -and $outputObj.ContainsKey("__rawJson")) {
            $jsonStr = [string]$outputObj["__rawJson"]
        } elseif ($outputObj -ne $null) {
            $jsonStr = $outputObj | ConvertTo-Json -Depth 6
        }
        if ([string]::IsNullOrEmpty($jsonStr)) {
            $jsonStr = '{"status":"ok"}'
        }

        $jsonBytes = [System.Text.Encoding]::UTF8.GetBytes($jsonStr)
        $response.ContentType = "application/json; charset=utf-8"
        $response.ContentLength64 = $jsonBytes.Length
        $response.OutputStream.Write($jsonBytes, 0, $jsonBytes.Length)
    }
    catch {
        Write-Warning "Agent error: $_"
        if ($response -ne $null) {
            try {
                $errObj = @{ success = $false; title = "Agent Error"; message = $_.Exception.Message } | ConvertTo-Json
                $errBytes = [System.Text.Encoding]::UTF8.GetBytes($errObj)
                $response.StatusCode = 500
                $response.ContentType = "application/json; charset=utf-8"
                $response.ContentLength64 = $errBytes.Length
                $response.OutputStream.Write($errBytes, 0, $errBytes.Length)
            } catch {}
        }
    }
    finally {
        if ($response -ne $null) {
            try { $response.Close() } catch {}
        }
    }
}
$listener.Stop()
