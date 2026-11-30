$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$repository = 'philips-internal/STA-jenkinsToGithubActions'
if ($env:TARGET_REPOSITORY -cne $repository) {
    throw 'This deployment is restricted to the intended internal repository.'
}
foreach ($key in @('SIDEPC_SYSTEM_NAME', 'SIDEPC_USERNAME', 'SIDEPC_PASSWORD', 'RUNNER_REGISTRATION_PAT')) {
    if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($key))) {
        throw "Required input or secret $key is missing."
    }
}

$name = $env:SIDEPC_SYSTEM_NAME.Trim()
if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9 _-]{0,99}$') {
    throw 'Invalid SystemName.'
}
$inventory = @(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'sidepc-inventory.json') -Raw | ConvertFrom-Json | ForEach-Object { $_ })
$entries = @($inventory | Where-Object { $_.name -ieq $name })
if ($entries.Count -ne 1) {
    throw 'SystemName must match exactly one inventory entry.'
}
$name = [string]$entries[0].name
$hostName = [string]$entries[0].host
if ($hostName -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$') {
    throw 'The inventory entry has an invalid hostname.'
}

$headers = @{
    Authorization = "Bearer $env:RUNNER_REGISTRATION_PAT"
    Accept = 'application/vnd.github+json'
    'X-GitHub-Api-Version' = '2022-11-28'
}
$baseUrl = "https://api.github.com/repos/$repository/actions/runners"
$session = $null
try {
    $runners = @()
    $page = 1
    do {
        $response = Invoke-RestMethod -Headers $headers -Uri "${baseUrl}?per_page=100&page=$page" -TimeoutSec 30
        $batch = @($response.runners)
        $runners += $batch
        $page++
    } while ($batch.Count -eq 100)
    if (@($runners | Where-Object {
        $_.name -ieq $name -or @($_.labels | Where-Object {
            $_.name -ieq $name -or $_.name -ieq $hostName
        }).Count -gt 0
    }).Count -gt 0) {
        throw 'An existing GitHub runner matches the system name or hostname. Investigate it before installation.'
    }

    $password = ConvertTo-SecureString $env:SIDEPC_PASSWORD -AsPlainText -Force
    $credential = New-Object System.Management.Automation.PSCredential($env:SIDEPC_USERNAME, $password)
    $session = New-PSSession -ComputerName $hostName -Credential $credential -Authentication Kerberos
    $targetName = Invoke-Command -Session $session -ScriptBlock {
        $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            throw 'The remote session does not have elevated administrator privileges.'
        }
        if (Test-Path -LiteralPath 'C:\actions-runner') {
            throw 'C:\actions-runner already exists. Investigate existing or partial installation; nothing was removed.'
        }
        if (@(Get-CimInstance Win32_Service -Filter "Name LIKE 'actions.runner.%'").Count -gt 0) {
            throw 'An Actions runner service already exists on this PC. Nothing was removed.'
        }
        [Environment]::GetEnvironmentVariable('TAF_SUT_NAME', 'Machine')
    }
    if ($targetName -isnot [string] -or $targetName -ine $name) {
        throw 'The remote machine TAF_SUT_NAME does not match the selected SystemName.'
    }

    $installerDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'GitHub-Runner-Client'
    $installer = Get-Content -LiteralPath (Join-Path $installerDir 'install.ps1') -Raw

    $registration = Invoke-RestMethod -Method Post -Headers $headers -Uri "$baseUrl/registration-token" -TimeoutSec 30
    $token = [string]$registration.token
    if ([string]::IsNullOrWhiteSpace($token)) { throw 'GitHub returned an empty registration token.' }
    if ($env:GITHUB_ACTIONS -eq 'true') { Write-Output "::add-mask::$token" }
    Invoke-Command -Session $session -ArgumentList $installer, $name, $token, "https://github.com/$repository" -ScriptBlock {
        param($source, $runnerName, $registrationToken, $repoUrl)
        if (Test-Path -LiteralPath 'C:\actions-runner') {
            throw 'C:\actions-runner appeared after preflight; nothing was installed.'
        }
        if (@(Get-CimInstance Win32_Service -Filter "Name LIKE 'actions.runner.%'").Count -gt 0) {
            throw 'An Actions runner service appeared after preflight; nothing was installed.'
        }
        New-Item -ItemType Directory -Path 'C:\actions-runner' -ErrorAction Stop | Out-Null
        $install = [scriptblock]::Create($source)
        & $install -RunnerName $runnerName -Token $registrationToken -RepoUrl $repoUrl -Labels 'STA-SidePC' -DisableUpdate
        $service = @(Get-CimInstance Win32_Service -Filter "Name LIKE 'actions.runner.%'" |
            Where-Object { $_.Name -like "*.$runnerName" })
        if ($service.Count -ne 1 -or $service[0].State -ne 'Running') {
            throw 'The expected runner service was not found running. Investigate before retrying.'
        }
    }
    $online = $false
    for ($attempt = 0; $attempt -lt 12; $attempt++) {
        Start-Sleep -Seconds 5
        $response = Invoke-RestMethod -Headers $headers -Uri "${baseUrl}?name=$([uri]::EscapeDataString($name))" -TimeoutSec 30
        $runner = @($response.runners | Where-Object { $_.name -ieq $name -and $_.status -eq 'online' })
        if ($runner.Count -eq 1) { $online = $true; break }
    }
    if (-not $online) {
        throw 'The runner did not appear online within one minute. Investigate before retrying.'
    }
    Write-Output "Runner $name is online. Perform a representative test before cutover."
}
finally {
    if ($session) { Remove-PSSession -Session $session }
}
