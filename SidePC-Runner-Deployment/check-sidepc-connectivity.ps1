$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$stage = 'Configuration'
$session = $null
$completed = New-Object System.Collections.Generic.List[string]
try {
    foreach ($key in @('SIDEPC_SYSTEM_NAME', 'SIDEPC_PASSWORD',
        'SIDEPC_WINRM_PORT', 'SIDEPC_WINRM_TRANSPORT', 'SIDEPC_WINRM_AUTHENTICATION')) {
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
    $hostName = [string]$entries[0].host
    if ($hostName -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$') {
        throw 'Invalid hostname in the approved inventory.'
    }
    $usernameProperty = $entries[0].PSObject.Properties['username']
    if ($null -eq $usernameProperty -or $usernameProperty.Value -isnot [string] -or
        [string]::IsNullOrWhiteSpace($usernameProperty.Value)) {
        throw 'The approved inventory entry must contain a WinRM username.'
    }
    $username = $usernameProperty.Value.Trim()

    $port = 0
    if (-not [int]::TryParse($env:SIDEPC_WINRM_PORT, [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
        throw 'SIDEPC_WINRM_PORT must be a valid TCP port.'
    }
    $transport = $env:SIDEPC_WINRM_TRANSPORT.ToLowerInvariant()
    $authentication = $env:SIDEPC_WINRM_AUTHENTICATION
    if ($transport -notin @('http', 'https') -or $authentication -notin @('Kerberos', 'Negotiate')) {
        throw 'Configure an IT-approved HTTP or HTTPS transport and Kerberos or Negotiate authentication.'
    }
    if ($transport -eq 'http' -and $authentication -ine 'Kerberos') {
        throw 'HTTP requires Kerberos; Negotiate requires HTTPS.'
    }
    $completed.Add($stage)

    $stage = 'DNS'
    $records = @(Resolve-DnsName -Name $hostName -ErrorAction Stop)
    if (@($records | Where-Object { $_.Type -in @('A', 'AAAA') }).Count -eq 0) {
        throw 'The hostname did not resolve to an address.'
    }
    $completed.Add($stage)

    $stage = 'Network'
    if (-not (Test-NetConnection -ComputerName $hostName -Port $port -InformationLevel Quiet -WarningAction SilentlyContinue)) {
        throw 'The WinRM TCP port is unreachable.'
    }
    $completed.Add($stage)

    $stage = 'WinRM session and authentication'
    $password = ConvertTo-SecureString $env:SIDEPC_PASSWORD -AsPlainText -Force
    $credential = New-Object System.Management.Automation.PSCredential($username, $password)
    $session = New-PSSession -ComputerName $hostName -Port $port -UseSSL:($transport -eq 'https') `
        -Credential $credential -Authentication $authentication -ErrorAction Stop
    $completed.Add($stage)

    $stage = 'Remote inspection'
    $remote = Invoke-Command -Session $session -ErrorAction Stop -ScriptBlock {
        $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        [pscustomobject]@{
            Elevated = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
            SystemName = [Environment]::GetEnvironmentVariable('TAF_SUT_NAME', 'Machine')
        }
    }
    $stage = 'Elevated administrator access'
    if (-not $remote.Elevated) {
        throw 'The remote session does not have elevated administrator access.'
    }
    $completed.Add($stage)

    $stage = 'Machine identity'
    if ([string]::IsNullOrWhiteSpace($remote.SystemName) -or $remote.SystemName -ine $name) {
        throw 'The machine-level TAF_SUT_NAME is missing or does not match the approved SystemName.'
    }
    $completed.Add($stage)
    Write-Output 'PASS: DNS, network, WinRM session, elevated administrator access and identity.'
}
catch {
    Write-Output "FAIL: $stage. $($_.Exception.Message)"
    throw
}
finally {
    if ($session) {
        Remove-PSSession -Session $session
    }
    if ($env:GITHUB_STEP_SUMMARY) {
        Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value '## Side PC connectivity check'
        foreach ($check in $completed) {
            Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value "- PASS: $check"
        }
        if ($completed.Count -lt 6) {
            Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value "- FAIL: $stage (see job log)"
        }
    }
}
