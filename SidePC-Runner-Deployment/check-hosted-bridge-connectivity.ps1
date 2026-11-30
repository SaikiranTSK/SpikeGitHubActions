$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Get-WinRMSettings {
    param([string] $PortText, [string] $Transport, [string] $Authentication)
    $port = 0
    if (-not [int]::TryParse($PortText, [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
        throw 'WinRM port must be a valid TCP port.'
    }
    if ($Transport -notin @('http', 'https') -or $Authentication -notin @('Kerberos', 'Negotiate')) {
        throw 'Configure an IT-approved HTTP or HTTPS transport and Kerberos or Negotiate authentication.'
    }
    if ($Transport -ieq 'http' -and $Authentication -ine 'Kerberos') {
        throw 'HTTP requires Kerberos; Negotiate requires HTTPS.'
    }
    return @{ Port = $port; UseSSL = ($Transport -ieq 'https'); Authentication = $Authentication }
}

$stage = 'Configuration'
$bridgeSession = $null
$completed = New-Object System.Collections.Generic.List[string]
try {
    foreach ($key in @('SIDEPC_SYSTEM_NAME', 'SIDEPC_PASSWORD', 'SIDEPC_WINRM_PORT',
        'SIDEPC_WINRM_TRANSPORT', 'SIDEPC_WINRM_AUTHENTICATION', 'BRIDGE_USERNAME',
        'BRIDGE_PASSWORD', 'BRIDGE_WINRM_PORT', 'BRIDGE_WINRM_TRANSPORT', 'BRIDGE_WINRM_AUTHENTICATION')) {
        if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($key))) {
            throw "Required input, variable or secret $key is missing."
        }
    }
    $name = $env:SIDEPC_SYSTEM_NAME.Trim()
    if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9 _-]{0,99}$') {
        throw 'Invalid SystemName.'
    }
    $inventory = @(foreach ($item in (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'sidepc-inventory.json') -Raw | ConvertFrom-Json)) {
        $item
    })
    $entries = @($inventory | Where-Object { $_.name -ieq $name })
    if ($entries.Count -ne 1 -or $entries[0].approved -ne $true) {
        throw 'SystemName must match exactly one approved inventory entry.'
    }
    $name = [string]$entries[0].name
    $targetHost = [string]$entries[0].host
    $usernameProperty = $entries[0].PSObject.Properties['username']
    if ($targetHost -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$' -or
        $null -eq $usernameProperty -or $usernameProperty.Value -isnot [string] -or
        [string]::IsNullOrWhiteSpace($usernameProperty.Value)) {
        throw 'The approved inventory entry must contain a valid hostname and WinRM username.'
    }
    $bridgeSettings = Get-WinRMSettings $env:BRIDGE_WINRM_PORT $env:BRIDGE_WINRM_TRANSPORT $env:BRIDGE_WINRM_AUTHENTICATION
    $targetSettings = Get-WinRMSettings $env:SIDEPC_WINRM_PORT $env:SIDEPC_WINRM_TRANSPORT $env:SIDEPC_WINRM_AUTHENTICATION
    $bridgeHost = 'INGBTCPIC5DT152.code1.emi.philips.com'
    $completed.Add($stage)

    $stage = 'Bridge DNS'
    $records = @(Resolve-DnsName -Name $bridgeHost -ErrorAction Stop)
    if (@($records | Where-Object { $_.Type -in @('A', 'AAAA') }).Count -eq 0) {
        throw 'The bridge hostname did not resolve to an address.'
    }
    $completed.Add($stage)

    $stage = 'Bridge network'
    if (-not (Test-NetConnection -ComputerName $bridgeHost -Port $bridgeSettings.Port -InformationLevel Quiet -WarningAction SilentlyContinue)) {
        throw 'The bridge WinRM TCP port is unreachable.'
    }
    $completed.Add($stage)

    $stage = 'Bridge WinRM session and authentication'
    $bridgePassword = ConvertTo-SecureString $env:BRIDGE_PASSWORD -AsPlainText -Force
    $bridgeCredential = New-Object System.Management.Automation.PSCredential($env:BRIDGE_USERNAME.Trim(), $bridgePassword)
    $bridgeSession = New-PSSession -ComputerName $bridgeHost -Port $bridgeSettings.Port -UseSSL:$bridgeSettings.UseSSL `
        -Credential $bridgeCredential -Authentication $bridgeSettings.Authentication -ErrorAction Stop
    $completed.Add($stage)

    $stage = 'Bridge identity'
    $bridgeName = Invoke-Command -Session $bridgeSession -ErrorAction Stop -ScriptBlock { $env:COMPUTERNAME }
    if ($bridgeName -ine 'INGBTCPIC5DT152') {
        throw 'The connected bridge computer name does not match Bhargava.'
    }
    $completed.Add($stage)

    $stage = 'Target checks from bridge'
    $targetPassword = ConvertTo-SecureString $env:SIDEPC_PASSWORD -AsPlainText -Force
    $targetCredential = New-Object System.Management.Automation.PSCredential($usernameProperty.Value.Trim(), $targetPassword)
    Invoke-Command -Session $bridgeSession -ErrorAction Stop `
        -ArgumentList $targetHost, $name, $targetSettings.Port, $targetSettings.UseSSL, $targetSettings.Authentication, $targetCredential `
        -ScriptBlock {
            param($TargetHost, $ExpectedName, $Port, $UseSSL, $Authentication, $Credential)
            $ErrorActionPreference = 'Stop'
            $targetSession = $null
            $targetStage = 'DNS'
            try {
                $records = @(Resolve-DnsName -Name $TargetHost -ErrorAction Stop)
                if (@($records | Where-Object { $_.Type -in @('A', 'AAAA') }).Count -eq 0) {
                    throw 'The target hostname did not resolve to an address.'
                }
                $targetStage = 'network'
                if (-not (Test-NetConnection -ComputerName $TargetHost -Port $Port -InformationLevel Quiet -WarningAction SilentlyContinue)) {
                    throw 'The target WinRM TCP port is unreachable.'
                }
                $targetStage = 'WinRM session and authentication'
                $targetSession = New-PSSession -ComputerName $TargetHost -Port $Port -UseSSL:$UseSSL `
                    -Credential $Credential -Authentication $Authentication -ErrorAction Stop
                $targetStage = 'remote inspection'
                $remote = Invoke-Command -Session $targetSession -ErrorAction Stop -ScriptBlock {
                    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
                    [pscustomobject]@{
                        Elevated = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
                        SystemName = [Environment]::GetEnvironmentVariable('TAF_SUT_NAME', 'Machine')
                    }
                }
                $targetStage = 'elevated administrator access'
                if (-not $remote.Elevated) { throw 'The target session is not elevated.' }
                $targetStage = 'machine identity'
                if ([string]::IsNullOrWhiteSpace($remote.SystemName) -or $remote.SystemName -ine $ExpectedName) {
                    throw 'The machine-level TAF_SUT_NAME is missing or does not match the approved SystemName.'
                }
            }
            catch {
                throw "Target $targetStage failed: $($_.Exception.Message)"
            }
            finally {
                if ($targetSession) { Remove-PSSession -Session $targetSession }
            }
        }
    $completed.Add($stage)
    Write-Output 'PASS: Both WinRM hops, bridge identity, target elevated access and target identity.'
}
catch {
    Write-Output "FAIL: $stage. $($_.Exception.Message)"
    throw
}
finally {
    if ($bridgeSession) { Remove-PSSession -Session $bridgeSession }
    if ($env:GITHUB_STEP_SUMMARY) {
        Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value '## Hosted runner to Side PC via Bhargava'
        foreach ($check in $completed) {
            Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value "- PASS: $check"
        }
        if ($completed.Count -lt 6) {
            Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value "- FAIL: $stage (see job log)"
        }
    }
}
