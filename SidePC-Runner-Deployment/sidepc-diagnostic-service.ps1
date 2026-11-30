param(
    [switch] $Run,
    [long] $RunId,
    [string] $SystemName,
    [string] $Root = 'C:\ProgramData\SidePcInstallService'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'sidepc-diagnostic-commands.ps1')
. (Join-Path $PSScriptRoot 'sidepc-diagnostic-storage.ps1')

function Get-DiagnosticError($record, [string] $password, [string] $username) {
    $message = [string]$record.Exception.Message
    if (-not [string]::IsNullOrEmpty($password)) { $message = $message.Replace($password, '[redacted]') }
    if (-not [string]::IsNullOrEmpty($username)) { $message = $message.Replace($username, '[redacted]') }
    return $message
}

function Read-DiagnosticInventory([string] $path) {
    return @(Get-Content -LiteralPath $path -Raw | ConvertFrom-Json | ForEach-Object { $_ })
}

function Get-DiagnosticConfiguration($settings) {
    if (-not $settings.PSObject.Properties['diagnostics'] -or $null -eq $settings.diagnostics -or
        -not $settings.diagnostics.PSObject.Properties['enabled'] -or
        $settings.diagnostics.enabled -isnot [bool] -or $settings.diagnostics.enabled -ne $true -or
        -not $settings.diagnostics.PSObject.Properties['targets'] -or
        -not $settings.PSObject.Properties['winrm_username'] -or
        [string]::IsNullOrWhiteSpace([string]$settings.winrm_username)) {
        throw 'Diagnostics are not enabled and configured on the service host.'
    }
    return [pscustomobject]@{
        username = [string]$settings.winrm_username
        targets = @($settings.diagnostics.targets)
    }
}

function Invoke-Diagnostics($inventory, $configuration, [string] $name, [string] $root) {
    $entries = @($inventory | Where-Object { $name -ieq 'ALL' -or $_.name -ieq $name })
    if ($entries.Count -eq 0 -or ($name -ine 'ALL' -and $entries.Count -ne 1)) {
        throw 'SystemName must match exactly one inventory entry or ALL.'
    }
    $results = @()
    foreach ($entry in $entries) {
        $targetName = [string]$entry.name
        $result = [ordered]@{ system_name = $targetName; status = 'skipped'; error = $null; commands = $null }
        if (@($inventory | Where-Object { $_.name -ieq $targetName }).Count -ne 1) {
            $result.error = 'Inventory system name is ambiguous.'
            $results += [pscustomobject]$result
            continue
        }
        $matches = @($configuration.targets | Where-Object {
            $null -ne $_ -and $_.PSObject.Properties['name'] -and $_.name -ieq $targetName
        })
        if ($matches.Count -ne 1) {
            $result.error = 'Target is not uniquely configured for authenticated diagnostics.'
            $results += [pscustomobject]$result
            continue
        }
        $target = $matches[0]
        if (-not $target.PSObject.Properties['fqdn'] -or
            -not $target.PSObject.Properties['expected_hostname'] -or
            -not $target.PSObject.Properties['approved']) {
            $result.error = 'Target diagnostics configuration is incomplete.'
            $results += [pscustomobject]$result
            continue
        }
        $fqdn = [string]$target.fqdn
        $expected = [string]$target.expected_hostname
        if ($target.approved -isnot [bool] -or $target.approved -ne $true -or $fqdn -ine [string]$entry.host -or
            $fqdn -notmatch '^(?=.{1,253}$)(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z][A-Za-z0-9-]{1,62}$' -or
            $expected -notmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,14}$' -or
            $expected -ine $fqdn.Split('.')[0]) {
            $result.error = 'Target approval, inventory FQDN or expected hostname is invalid.'
            $results += [pscustomobject]$result
            continue
        }
        $session = $null
        $password = ''
        $secure = $null
        try {
            $password = [IO.File]::ReadAllText((Join-Path $root 'winrm-password.txt'))
            if ([string]::IsNullOrEmpty($password)) { throw 'Service WinRM password is empty.' }
            $secure = ConvertTo-SecureString $password -AsPlainText -Force
            $credential = New-Object Management.Automation.PSCredential([string]$configuration.username, $secure)
            $options = New-PSSessionOption -OpenTimeout 15000 -OperationTimeout 30000
            $session = New-PSSession -ComputerName $fqdn -Port 5985 -Authentication Kerberos `
                -Credential $credential -SessionOption $options -ErrorAction Stop
            $actual = @(Invoke-Command -Session $session -ErrorAction Stop -ScriptBlock {
                $value = hostname
                if ($LASTEXITCODE -ne 0) { throw "hostname exited with code $LASTEXITCODE" }
                $value
            })
            if ($actual.Count -ne 1 -or ([string]$actual[0]).Trim() -ine $expected) {
                throw 'Authenticated target hostname does not match the reviewed hostname.'
            }
            $output = @(Invoke-Command -Session $session -ErrorAction Stop -ScriptBlock (Get-SidePcDiagnosticCommands))
            if ($output.Count -ne 1) { throw 'Unexpected diagnostics output.' }
            if ($output[0].hostname.success -ne $true) {
                throw "Diagnostics hostname failed: $($output[0].hostname.error)"
            }
            if (@($output[0].hostname.output).Count -ne 1 -or
                ([string]$output[0].hostname.output[0]).Trim() -ine $expected) {
                throw 'Diagnostics hostname does not match the reviewed hostname.'
            }
            $result.commands = $output[0]
            $result.status = 'complete'
            foreach ($command in @('hostname', 'ipv4_interfaces', 'winrm_listeners', 'winrm_auth', 'winrm_service', 'listening_processes')) {
                if ($output[0].$command.success -ne $true) { $result.status = 'error' }
            }
        } catch {
            $result.status = 'error'
            $result.error = Get-DiagnosticError $_ $password ([string]$configuration.username)
        } finally {
            if ($session) { Remove-PSSession -Session $session -ErrorAction SilentlyContinue }
            if ($secure) { $secure.Dispose() }
            $password = ''
        }
        $results += [pscustomobject]$result
    }
    return $results
}

function Write-DiagnosticReport([string] $directory, [long] $id, $results) {
    if ($id -le 0) { throw 'Invalid diagnostics request ID.' }
    Assert-DiagnosticDirectory $directory
    $report = [ordered]@{ run_id = $id; created_utc = [DateTime]::UtcNow.ToString('o'); targets = @($results) }
    $json = ConvertTo-Json -InputObject $report -Depth 12
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($json)
    if ($bytes.Length -gt 8MB) { throw 'Diagnostics report exceeds the 8 MiB limit.' }
    $path = Join-Path $directory "$id.json"
    $temp = Join-Path $directory "$id.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $file = [IO.File]::Open($temp, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try { $file.Write($bytes, 0, $bytes.Length); $file.Flush($true) } finally { $file.Dispose() }
        [IO.File]::Move($temp, $path)
    } finally {
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
}

if ($Run) {
    if ($RunId -le 0 -or $SystemName -notmatch '^[A-Za-z0-9][A-Za-z0-9 _-]{0,99}$' -or
        $Root -cne 'C:\ProgramData\SidePcInstallService') { throw 'Invalid diagnostics request.' }
    $settings = Get-Content -LiteralPath (Join-Path $Root 'settings.json') -Raw | ConvertFrom-Json
    $configuration = Get-DiagnosticConfiguration $settings
    $inventory = @(Read-DiagnosticInventory (Join-Path $PSScriptRoot 'sidepc-inventory.json'))
    $directory = Join-Path $Root 'diagnostic-results'
    Assert-DiagnosticDirectory $directory
    $results = @(Invoke-Diagnostics $inventory $configuration $SystemName $Root)
    Write-DiagnosticReport $directory $RunId $results
    if (@($results | Where-Object { $_.status -eq 'error' }).Count -gt 0) {
        return 'failure'
    }
    return 'success'
}
