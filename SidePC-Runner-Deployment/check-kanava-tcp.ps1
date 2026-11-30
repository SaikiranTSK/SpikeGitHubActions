param(
    [string] $InventoryPath = (Join-Path $PSScriptRoot 'sidepc-inventory.json'),
    [string] $Target = $env:SIDEPC_SURVEY_TARGET,
    [string] $ReportPath = $env:SIDEPC_SURVEY_REPORT
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Test-SurveyIPv4([string] $Text) {
    $ip = $null
    if (-not [Net.IPAddress]::TryParse($Text, [ref]$ip) -or
        $ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or $ip.ToString() -cne $Text) {
        return $false
    }
    $b = $ip.GetAddressBytes()
    # RFC1918 is permitted; other IANA special-purpose, multicast and reserved ranges are not.
    if ($b[0] -eq 10 -or ($b[0] -eq 172 -and $b[1] -ge 16 -and $b[1] -le 31) -or
        ($b[0] -eq 192 -and $b[1] -eq 168)) { return $true }
    return -not (
        $b[0] -eq 0 -or $b[0] -eq 127 -or $b[0] -ge 224 -or
        ($b[0] -eq 100 -and $b[1] -ge 64 -and $b[1] -le 127) -or
        ($b[0] -eq 169 -and $b[1] -eq 254) -or
        ($b[0] -eq 192 -and (
            ($b[1] -eq 0 -and $b[2] -in @(0, 2)) -or
            ($b[1] -eq 31 -and $b[2] -eq 196) -or
            ($b[1] -eq 52 -and $b[2] -eq 193) -or
            ($b[1] -eq 88 -and $b[2] -eq 99) -or
            ($b[1] -eq 175 -and $b[2] -eq 48)
        )) -or
        ($b[0] -eq 198 -and ($b[1] -in @(18, 19) -or ($b[1] -eq 51 -and $b[2] -eq 100))) -or
        ($b[0] -eq 203 -and $b[1] -eq 0 -and $b[2] -eq 113)
    )
}

function Test-SurveyPort([string] $Address, [int] $Port) {
    $client = [Net.Sockets.TcpClient]::new()
    $pending = $null
    try {
        $pending = $client.BeginConnect($Address, $Port, $null, $null)
        if (-not $pending.AsyncWaitHandle.WaitOne(2000)) { return 'timeout' }
        try {
            $client.EndConnect($pending)
            return 'reachable'
        } catch [System.Net.Sockets.SocketException] {
            return 'unreachable'
        }
    } catch {
        return 'error'
    } finally {
        if ($pending) { $pending.AsyncWaitHandle.Close() }
        $client.Close()
    }
}

function Invoke-KanavaSurvey($Inventory, [string] $SelectedTarget) {
    $entries = @($Inventory)
    if ([string]::IsNullOrWhiteSpace($SelectedTarget)) { throw 'Target is required.' }
    if ($SelectedTarget -ine 'ALL') {
        $entries = @($entries | Where-Object { $_.name -ieq $SelectedTarget })
        if ($entries.Count -ne 1) { throw 'Target must match exactly one inventory entry.' }
    }
    $names = @{}
    foreach ($entry in $entries) {
        if ($entry.name -isnot [string] -or $entry.name -notmatch '^[A-Za-z0-9][A-Za-z0-9 _-]{0,99}$' -or
            $names.ContainsKey($entry.name)) { throw 'Inventory has invalid or duplicate names.' }
        $names[$entry.name] = $true
    }

    $results = New-Object System.Collections.Generic.List[object]
    foreach ($entry in $entries) {
        $name = [string]$entry.name
        $hostName = [string]$entry.host
        $config = $entry.PSObject.Properties['kanavaTcpCheck']
        if ($null -eq $config -or $null -eq $config.Value) {
            $reason = $entry.PSObject.Properties['kanavaTcpSkipReason']
            foreach ($port in @(5985, 5986, 22)) {
                $results.Add([pscustomobject]@{ system = $name; hostname = $hostName; address = $null; port = $port; status = 'skipped_not_authorized'; reason = $(if ($reason) { $reason.Value } else { 'No survey authorization configured' }) })
            }
            continue
        }
        $check = $config.Value
        $mode = $check.PSObject.Properties['addressMode']
        $dnsMode = $null -ne $mode -and $mode.Value -ceq 'dns'
        $addressProperty = $check.PSObject.Properties['addresses']
        if (($null -ne $mode -and -not $dnsMode) -or
            ($dnsMode -and $null -ne $addressProperty) -or (-not $dnsMode -and $null -eq $addressProperty) -or
            $null -eq $check.PSObject.Properties['hostname'] -or $null -eq $check.PSObject.Properties['ports'] -or
            $check.hostname -isnot [string] -or $check.hostname -cne $hostName -or
            $hostName -notmatch '^(?=.{1,253}$)[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$' -or
            $check.ports -isnot [array] -or $check.ports.Count -lt 1 -or $check.ports.Count -gt 3 -or
            (-not $dnsMode -and ($check.addresses -isnot [array] -or $check.addresses.Count -lt 1 -or $check.addresses.Count -gt 8))) {
            $results.Add([pscustomobject]@{ system = $name; hostname = $hostName; address = $null; port = $null; status = 'invalid_authorization' })
            continue
        }
        $addresses = @()
        if (-not $dnsMode) { $addresses = @($check.addresses) }
        $ports = @($check.ports)
        $valid = @($addresses | Where-Object { $_ -isnot [string] -or -not (Test-SurveyIPv4 $_) }).Count -eq 0 -and
            @($ports | Where-Object { $_ -isnot [int] -and $_ -isnot [long] -or $_ -notin @(5985, 5986, 22) }).Count -eq 0 -and
            @($addresses | Select-Object -Unique).Count -eq $addresses.Count -and @($ports | Select-Object -Unique).Count -eq $ports.Count
        if (-not $valid) {
            $results.Add([pscustomobject]@{ system = $name; hostname = $hostName; address = $null; port = $null; status = 'invalid_authorization' })
            continue
        }
        foreach ($port in @(5985, 5986, 22)) {
            if ($port -notin $ports) {
                $results.Add([pscustomobject]@{ system = $name; hostname = $hostName; address = $null; port = $port; status = 'skipped_port_not_authorized' })
            }
        }
        try {
            $resolved = @(Resolve-DnsName -Name $hostName -Type A -DnsOnly -ErrorAction Stop |
                Where-Object { $_.Type -eq 'A' } | ForEach-Object { [string]$_.IPAddress } | Select-Object -Unique)
        } catch {
            $failedAddresses = @($null)
            if (-not $dnsMode) { $failedAddresses = $addresses }
            foreach ($address in $failedAddresses) {
                foreach ($port in $ports) {
                    $results.Add([pscustomobject]@{ system = $name; hostname = $hostName; address = $address; port = $port; status = 'dns_error' })
                }
            }
            continue
        }
        if ($dnsMode) {
            if ($resolved.Count -eq 0 -or $resolved.Count -gt 8 -or
                @($resolved | Where-Object { -not (Test-SurveyIPv4 $_) }).Count -gt 0) {
                foreach ($address in $resolved) {
                    $results.Add([pscustomobject]@{ system = $name; hostname = $hostName; address = $address; port = $null; status = 'dns_answers_rejected' })
                }
                if ($resolved.Count -eq 0) {
                    $results.Add([pscustomobject]@{ system = $name; hostname = $hostName; address = $null; port = $null; status = 'dns_answers_rejected' })
                }
                continue
            }
            $addresses = $resolved
        }
        foreach ($address in $resolved) {
            if (-not $dnsMode -and $address -notin $addresses) {
                $results.Add([pscustomobject]@{ system = $name; hostname = $hostName; address = $address; port = $null; status = 'skipped_address_not_authorized' })
            }
        }
        foreach ($address in $addresses) {
            foreach ($port in $ports) {
                $status = if ($address -notin $resolved) { 'address_not_in_dns' } else { Test-SurveyPort $address ([int]$port) }
                $results.Add([pscustomobject]@{ system = $name; hostname = $hostName; address = $address; port = $port; status = $status })
            }
        }
    }
    return $results.ToArray()
}

if ($MyInvocation.InvocationName -ne '.') {
    if ([string]::IsNullOrWhiteSpace($ReportPath)) { throw 'Report path is required.' }
    $inventory = @(foreach ($item in (Get-Content -LiteralPath $InventoryPath -Raw | ConvertFrom-Json)) { $item })
    $started = [DateTime]::UtcNow.ToString('o')
    $results = @(Invoke-KanavaSurvey $inventory $Target)
    $report = [ordered]@{
        source_runner = $env:RUNNER_NAME
        source_computer = $env:COMPUTERNAME
        started_utc = $started
        finished_utc = [DateTime]::UtcNow.ToString('o')
        selection = $Target
        limitations = 'TCP only; not service identity, authentication, encryption, or Code Hub reachability.'
        results = $results
    }
    $report | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ReportPath -Encoding UTF8
    $results | Group-Object status | Sort-Object Name | ForEach-Object { Write-Output ("{0}: {1}" -f $_.Name, $_.Count) }
    if (@($results | Where-Object { $_.status -in @('reachable', 'unreachable', 'timeout') }).Count -eq 0) {
        throw 'No authorized TCP checks were performed. See the report for skips and errors.'
    }
    if (@($results | Where-Object { $_.status -in @('invalid_authorization', 'dns_error', 'dns_answers_rejected', 'address_not_in_dns', 'unreachable', 'timeout', 'error') }).Count -gt 0) {
        throw 'Some authorized checks failed or could not be completed. See the report.'
    }
}
