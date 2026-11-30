param(
    [Parameter(Mandatory)] [ValidateSet('update', 'uninstall')] [string] $Operation,
    [Parameter(Mandatory)] [string] $Name,
    [Parameter(Mandatory)] [long] $RunId,
    [Parameter(Mandatory)] $Settings,
    [Parameter(Mandatory)] [hashtable] $ReadHeaders,
    [Parameter(Mandatory)] [string] $MainSha,
    [Parameter(Mandatory)] [string] $AdminToken,
    [Parameter(Mandatory)] [string] $WinrmPassword
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repository = 'philips-internal/STA-jenkinsToGithubActions'
$api = "https://api.github.com/repos/$repository"
if ($RunId -le 0 -or $MainSha -notmatch '^[0-9a-f]{40}$' -or
    $Name -notmatch '^[A-Za-z0-9][A-Za-z0-9 _-]{0,99}$' -or
    [string]::IsNullOrWhiteSpace($AdminToken) -or [string]::IsNullOrEmpty($WinrmPassword)) {
    throw 'Invalid lifecycle request.'
}
$inventory = @(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'sidepc-inventory.json') -Raw |
    ConvertFrom-Json | ForEach-Object { $_ })
$entries = @($inventory | Where-Object { $_.name -ieq $Name })
if ($entries.Count -ne 1 -or [string]$entries[0].host -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$') {
    throw 'Invalid or ambiguous inventory entry.'
}
$Name = [string]$entries[0].name
$hostName = [string]$entries[0].host
$adminHeaders = @{
    Authorization = "Bearer $AdminToken"
    Accept = 'application/vnd.github+json'
    'X-GitHub-Api-Version' = '2022-11-28'
    'User-Agent' = 'SidePcInstallService'
}

function Get-RegisteredRunners {
    $all = @()
    $page = 1
    do {
        $response = Invoke-RestMethod -Headers $adminHeaders -Uri "$api/actions/runners?per_page=100&page=$page" -TimeoutSec 30
        $batch = @($response.runners)
        $all += $batch
        $page++
        if ($page -gt 101 -and $batch.Count -eq 100) { throw 'Too many registered runners.' }
    } while ($batch.Count -eq 100)
    return $all
}

$matches = @(Get-RegisteredRunners | Where-Object { $_.name -ieq $Name })
if ($matches.Count -ne 1 -or $matches[0].busy -ne $false -or $matches[0].status -cne 'online') {
    throw 'Expected exactly one online, idle runner.'
}
$runnerId = [long]$matches[0].id
if ($runnerId -le 0) { throw 'Invalid runner ID.' }

$version = ''
$digest = ''
if ($Operation -eq 'update') {
    . (Join-Path $PSScriptRoot 'runner-version-gate.ps1')
    $approval = Get-ApprovedRunnerVersion -Headers $ReadHeaders
    if ($approval.MainSha -cne $MainSha) { throw 'The main branch changed during validation.' }
    $version = [string]$approval.Version
    if ($version -notmatch '^\d+\.\d+\.\d+$') { throw 'Invalid approved version.' }
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/actions/runner/releases/tags/v$version" `
        -Headers @{ 'User-Agent' = 'SidePcInstallService'; Accept = 'application/vnd.github+json' } -TimeoutSec 30
    $assets = @($release.assets | Where-Object { $_.name -ceq "actions-runner-win-x64-$version.zip" })
    if ($release.prerelease -or $release.draft -or $assets.Count -ne 1 -or
        [string]$assets[0].digest -notmatch '^sha256:[0-9a-f]{64}$') {
        throw 'Official runner release digest is unavailable.'
    }
    $digest = ([string]$assets[0].digest).Substring(7)
}

$secure = ConvertTo-SecureString $WinrmPassword -AsPlainText -Force
$credential = New-Object System.Management.Automation.PSCredential([string]$Settings.winrm_username, $secure)
$session = $null
try {
    $session = New-PSSession -ComputerName $hostName -Credential $credential -Authentication Kerberos
    $targetSource = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'lifecycle-target.ps1') -Raw
    $remote = {
        param($source, $phase, $systemName, $id, $requestId, $approvedVersion, $sha256, $removalToken)
        & ([scriptblock]::Create($source)) -Phase $phase -Name $systemName -RunnerId $id `
            -RunId $requestId -Version $approvedVersion -Digest $sha256 -RemovalToken $removalToken
    }
    $args = @($targetSource, 'preflight', $Name, $runnerId, $RunId, $version, $digest, '')
    Write-ServiceEvent "Lifecycle request ${RunId}: target preflight."
    Invoke-Command -Session $session -ScriptBlock $remote -ArgumentList $args | Out-Null
    if ($Operation -eq 'update') {
        $args[1] = 'stage'
        Write-ServiceEvent "Lifecycle request ${RunId}: staging the update."
        Invoke-Command -Session $session -ScriptBlock $remote -ArgumentList $args | Out-Null
    }
    $current = @(Get-RegisteredRunners | Where-Object { $_.id -eq $runnerId -and $_.name -ieq $Name })
    if ($current.Count -ne 1 -or $current[0].busy -ne $false -or $current[0].status -cne 'online') {
        throw 'Runner is no longer online and idle.'
    }
    if ($Operation -eq 'update') {
        $args[1] = 'update'
        Write-ServiceEvent "Lifecycle request ${RunId}: applying the update."
        Invoke-Command -Session $session -ScriptBlock $remote -ArgumentList $args | Out-Null
        $online = $false
        for ($attempt = 0; $attempt -lt 12; $attempt++) {
            Start-Sleep -Seconds 5
            $current = @(Get-RegisteredRunners | Where-Object { $_.id -eq $runnerId -and $_.name -ieq $Name -and $_.status -ceq 'online' })
            if ($current.Count -eq 1) { $online = $true; break }
        }
        if (-not $online) { throw 'Updated runner did not come online; investigate before retrying.' }
    } else {
        $args[1] = 'backup'
        Write-ServiceEvent "Lifecycle request ${RunId}: backing up work."
        Invoke-Command -Session $session -ScriptBlock $remote -ArgumentList $args | Out-Null
        $removal = Invoke-RestMethod -Method Post -Headers $adminHeaders -Uri "$api/actions/runners/remove-token" -TimeoutSec 30
        if ([string]::IsNullOrWhiteSpace([string]$removal.token)) { throw 'Empty removal token.' }
        $args[1] = 'unregister'
        $args[7] = [string]$removal.token
        Write-ServiceEvent "Lifecycle request ${RunId}: unregistering the runner."
        Invoke-Command -Session $session -ScriptBlock $remote -ArgumentList $args | Out-Null
        $args[7] = ''
        if (@(Get-RegisteredRunners | Where-Object { $_.id -eq $runnerId -or $_.name -ieq $Name }).Count -ne 0) {
            throw 'Runner registration still exists; installation folder was retained.'
        }
        $args[1] = 'finalize'
        Write-ServiceEvent "Lifecycle request ${RunId}: preserving the installation folder."
        Invoke-Command -Session $session -ScriptBlock $remote -ArgumentList $args | Out-Null
    }
} finally {
    if ($session) { Remove-PSSession -Session $session }
    $secure.Dispose()
}
