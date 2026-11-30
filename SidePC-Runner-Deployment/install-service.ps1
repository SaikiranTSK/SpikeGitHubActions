param([switch] $RunService)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:Repository = 'philips-internal/STA-jenkinsToGithubActions'
$script:Api = "https://api.github.com/repos/$script:Repository"
$script:Root = 'C:\ProgramData\SidePcInstallService'

function Write-ServiceEvent([string] $message, [string] $type = 'Information') {
    Write-EventLog -LogName Application -Source SidePcInstallService -EventId 100 -EntryType $type -Message $message
}

function Read-RequiredFile([string] $name, [switch] $PreserveWhitespace) {
    $value = [IO.File]::ReadAllText((Join-Path $script:Root $name))
    if (-not $PreserveWhitespace) { $value = $value.Trim() }
    if ([string]::IsNullOrEmpty($value)) { throw "Required service file $name is empty." }
    return $value
}

function New-GitHubHeaders([string] $token) {
    return @{
        Authorization = "Bearer $token"
        Accept = 'application/vnd.github+json'
        'X-GitHub-Api-Version' = '2022-11-28'
        'User-Agent' = 'SidePcInstallService'
    }
}

function Set-InstallStatus($headers, $record) {
    $operation = 'install'
    if ($record.PSObject.Properties['operation']) {
        $operation = [string]$record.operation
        if ($operation -cnotin @('install', 'update', 'uninstall', 'diagnostics')) { throw 'Invalid journal operation.' }
    }
    $body = @{
        state = $record.state
        context = "sidepc-$operation/$($record.run_id)"
        description = $record.description
    } | ConvertTo-Json -Compress
    Invoke-RestMethod -Method Post -Headers $headers -Uri "$script:Api/statuses/$($record.sha)" `
        -ContentType 'application/json' -Body $body -TimeoutSec 30 -ErrorAction Stop | Out-Null
}

function Save-InstallRecord([string] $path, $record) {
    $suffix = [guid]::NewGuid().ToString('N')
    $temp = "$path.$suffix.tmp"
    $backup = "$path.$suffix.bak"
    try {
        [IO.File]::WriteAllText($temp, ($record | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
        for ($attempt = 0; ; $attempt++) {
            try {
                [IO.File]::Replace($temp, $path, $backup)
                break
            } catch {
                $cause = $_.Exception.InnerException
                if ($attempt -ge 4 -or $cause -isnot [IO.IOException] -or
                    ($cause.HResult -band 0xffff) -notin @(32, 33)) { throw }
                Start-Sleep -Milliseconds 200
            }
        }
    } finally {
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
        if ([IO.File]::Exists($backup)) { [IO.File]::Delete($backup) }
    }
}

function New-InstallClaim([string] $path, $record) {
    $file = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes(($record | ConvertTo-Json -Compress))
        $file.Write($bytes, 0, $bytes.Length)
        $file.Flush($true)
    } finally { $file.Dispose() }
}

function Read-InstallPayload($memory, [long] $runId, [ValidateSet('install', 'update', 'uninstall', 'diagnostics')] [string] $operation = 'install') {
    $memory.Position = 0
    Add-Type -AssemblyName System.IO.Compression
    $zip = [IO.Compression.ZipArchive]::new($memory, [IO.Compression.ZipArchiveMode]::Read, $true)
    try {
        if ($zip.Entries.Count -ne 1 -or $zip.Entries[0].FullName -cne "$operation-request.json" -or
            $zip.Entries[0].Length -gt 4096) { throw 'Invalid request contents.' }
        $reader = [IO.StreamReader]::new($zip.Entries[0].Open())
        try { $payload = $reader.ReadToEnd() | ConvertFrom-Json } finally { $reader.Dispose() }
    } finally { $zip.Dispose() }
    if (@($payload.PSObject.Properties).Count -ne 2 -or [string]$payload.run_id -cne [string]$runId -or
        [string]$payload.system_name -notmatch '^[A-Za-z0-9][A-Za-z0-9 _-]{0,99}$') {
        throw 'Invalid install request payload.'
    }
    return [string]$payload.system_name
}

function Read-InstallArtifact($headers, [long] $runId, [ValidateSet('install', 'update', 'uninstall', 'diagnostics')] [string] $operation = 'install') {
    $response = Invoke-RestMethod -Headers $headers -Uri "$script:Api/actions/runs/$runId/artifacts?per_page=100" -TimeoutSec 30 -ErrorAction Stop
    $artifacts = @($response.artifacts | Where-Object { $_.name -ceq "sidepc-$operation-$runId" -and -not $_.expired })
    if ($artifacts.Count -ne 1 -or [long]$artifacts[0].size_in_bytes -gt 1MB) { throw 'Invalid install request artifact.' }

    $request = [Net.HttpWebRequest]::Create("$script:Api/actions/artifacts/$($artifacts[0].id)/zip")
    $request.AllowAutoRedirect = $false
    $request.Timeout = 30000
    $request.UserAgent = 'SidePcInstallService'
    $request.Headers.Add('Authorization', $headers.Authorization)
    $redirect = $request.GetResponse()
    try {
        if ([int]$redirect.StatusCode -ne 302) { throw 'Unexpected artifact download response.' }
        $url = [uri]$redirect.Headers['Location']
        if ($url.Scheme -cne 'https' -or $url.UserInfo -or $url.Port -ne 443) { throw 'Invalid artifact redirect.' }
    } finally { $redirect.Dispose() }

    $download = [Net.HttpWebRequest]::Create($url)
    $download.AllowAutoRedirect = $false
    $download.Timeout = 30000
    $download.UserAgent = 'SidePcInstallService'
    $response = $download.GetResponse()
    try {
        if ([int]$response.StatusCode -ne 200 -or $response.ContentLength -gt 1MB) {
            throw 'Invalid artifact download.'
        }
        $stream = $response.GetResponseStream()
        $buffer = New-Object byte[] 8192
        $memory = New-Object IO.MemoryStream
        try {
            while (($count = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                if ($memory.Length + $count -gt 1MB) { throw 'Artifact download is too large.' }
                $memory.Write($buffer, 0, $count)
            }
            return Read-InstallPayload $memory $runId $operation
        } finally { $memory.Dispose(); $stream.Dispose() }
    } finally { $response.Dispose() }
}

function Invoke-RequestedLifecycle([string] $operation, [string] $name, [long] $runId, $settings, $readHeaders, [string] $mainSha) {
    & (Join-Path $script:Root 'SidePC-Runner-Deployment\lifecycle-sidepc.ps1') `
        -Operation $operation -Name $name -RunId $runId -Settings $settings `
        -ReadHeaders $readHeaders -MainSha $mainSha `
        -AdminToken (Read-RequiredFile 'runner-admin-token.txt') `
        -WinrmPassword (Read-RequiredFile 'winrm-password.txt' -PreserveWhitespace) *> $null
}

function Get-SafeLifecycleFailure([string] $message) {
    switch -Exact ($message) {
        'Expected exactly one online, idle runner.' { return 'Runner not uniquely online and idle' }
        'Runner is no longer online and idle.' { return 'Runner became busy or offline' }
        'Automatic updates are not disabled for this runner.' { return 'Runner automatic updates are enabled' }
        'Only LocalSystem runner services are supported for updates.' { return 'Runner service account is unsupported' }
        'Runner must be older than the approved version.' { return 'Runner version is not older than approved version' }
        'Target identity does not match the request.' { return 'Target identity mismatch' }
        'Runner configuration does not match the request.' { return 'Runner configuration mismatch' }
        'Work folder contains a reparse point.' { return 'Work folder contains a reparse point' }
        'Work backup verification failed.' { return 'Work backup verification failed' }
        default { return 'Investigate service log' }
    }
}

function Process-LifecycleRun($run, [string] $operation, $readHeaders, $statusHeaders, $settings, [string] $journal, [string] $mainSha) {
    if ($operation -cnotin @('update', 'uninstall')) { throw 'Invalid lifecycle operation.' }
    $id = [long]$run.id
    if ($id -le 0 -or $run.run_attempt -ne 1 -or $run.event -cne 'workflow_dispatch' -or
        $run.head_branch -cne 'main' -or $run.conclusion -cne 'success' -or
        $run.head_repository.full_name -cne $script:Repository -or
        $run.head_sha -notmatch '^[0-9a-f]{40}$') { return }
    $path = Join-Path $journal "$id.json"
    if (Test-Path -LiteralPath $path) { return }
    $record = [pscustomobject]@{
        run_id = $id; sha = [string]$run.head_sha; operation = $operation
        state = 'pending'; description = "$operation in progress"; reported = $false
    }
    New-InstallClaim $path $record
    $phase = 'validating the request'
    try {
        if ($run.head_sha -cne $mainSha) { throw 'The request commit is no longer the main branch head.' }
        $name = Read-InstallArtifact $readHeaders $id $operation
        $phase = "performing $operation"
        Invoke-RequestedLifecycle $operation $name $id $settings $readHeaders $mainSha
        $record.state = 'success'
        $record.description = "$operation completed"
    } catch {
        $record.state = 'failure'
        $reason = Get-SafeLifecycleFailure ([string]$_.Exception.Message)
        $record.description = "$operation failed: $reason"
        Write-ServiceEvent "Lifecycle request $id failed while ${phase}; $reason; error type: $($_.Exception.GetType().Name)." 'Error'
    }
    Save-InstallRecord $path $record
    try {
        Set-InstallStatus $statusHeaders $record
        $record.reported = $true
        Save-InstallRecord $path $record
    } catch {
        Write-ServiceEvent "Could not report lifecycle request $id; will retry status reporting." 'Error'
    }
}

function Invoke-RequestedInstall([string] $name, [long] $runId, $settings) {
    $keys = @('TARGET_REPOSITORY', 'SIDEPC_SYSTEM_NAME', 'SIDEPC_USERNAME', 'SIDEPC_PASSWORD',
        'RUNNER_REGISTRATION_PAT', 'GITHUB_RUN_ID', 'GITHUB_RUN_ATTEMPT', 'GITHUB_ACTIONS')
    $old = @{}
    foreach ($key in $keys) { $old[$key] = [Environment]::GetEnvironmentVariable($key, 'Process') }
    try {
        $env:TARGET_REPOSITORY = $script:Repository
        $env:SIDEPC_SYSTEM_NAME = $name
        $env:SIDEPC_USERNAME = [string]$settings.winrm_username
        $env:SIDEPC_PASSWORD = Read-RequiredFile 'winrm-password.txt' -PreserveWhitespace
        $env:RUNNER_REGISTRATION_PAT = Read-RequiredFile 'runner-admin-token.txt'
        $env:GITHUB_RUN_ID = [string]$runId
        $env:GITHUB_RUN_ATTEMPT = '1'
        $env:GITHUB_ACTIONS = 'false'
        & (Join-Path $script:Root 'SidePC-Runner-Deployment\deploy-service-sidepc.ps1') *> $null
    } finally {
        foreach ($key in $keys) { [Environment]::SetEnvironmentVariable($key, $old[$key], 'Process') }
    }
}

function Process-InstallRun($run, $readHeaders, $statusHeaders, $settings, [string] $journal, [string] $mainSha) {
    $id = [long]$run.id
    if ($id -le 0 -or $run.run_attempt -ne 1 -or $run.event -cne 'workflow_dispatch' -or
        $run.head_branch -cne 'main' -or $run.conclusion -cne 'success' -or
        $run.head_repository.full_name -cne $script:Repository -or
        $run.head_sha -notmatch '^[0-9a-f]{40}$') { return }
    $path = Join-Path $journal "$id.json"
    if (Test-Path -LiteralPath $path) { return }
    $record = [pscustomobject]@{
        run_id = $id
        sha = [string]$run.head_sha
        state = 'pending'
        description = 'Installation in progress'
        reported = $false
    }
    New-InstallClaim $path $record
    $phase = 'validating the request'
    try {
        if ($run.head_sha -cne $mainSha) { throw 'The request commit is no longer the main branch head.' }
        $name = Read-InstallArtifact $readHeaders $id
        $phase = 'installing the runner'
        Invoke-RequestedInstall $name $id $settings
        $record.state = 'success'
        $record.description = 'Runner installed and online'
    } catch {
        $record.state = 'failure'
        $record.description = 'Install failed; investigate service log'
        Write-ServiceEvent "Install request $id failed while ${phase}; error type: $($_.Exception.GetType().Name)." 'Error'
    }
    Save-InstallRecord $path $record
    try {
        Set-InstallStatus $statusHeaders $record
        $record.reported = $true
        Save-InstallRecord $path $record
    } catch {
        Write-ServiceEvent "Could not report install request $id; will retry status reporting." 'Error'
    }
}

function Start-DiagnosticRun($run, $readHeaders, $statusHeaders, [string] $journal, [string] $mainSha) {
    $id = [long]$run.id
    if ($id -le 0 -or $run.run_attempt -ne 1 -or $run.event -cne 'workflow_dispatch' -or
        $run.head_branch -cne 'main' -or $run.conclusion -cne 'success' -or
        $run.head_repository.full_name -cne $script:Repository -or
        $run.head_sha -notmatch '^[0-9a-f]{40}$') { return }
    $path = Join-Path $journal "$id.json"
    if (Test-Path -LiteralPath $path) { return }
    $record = [pscustomobject]@{
        run_id = $id; sha = [string]$run.head_sha; operation = 'diagnostics'
        state = 'pending'; description = 'Diagnostics in progress'; reported = $false
    }
    New-InstallClaim $path $record
    try {
        if ($run.head_sha -cne $mainSha) { throw 'The request commit is no longer the main branch head.' }
        $name = Read-InstallArtifact $readHeaders $id 'diagnostics'
        $job = Start-Job -ArgumentList $script:Root, $id, $name -ScriptBlock {
            param($root, $runId, $systemName)
            try {
                & (Join-Path $root 'SidePC-Runner-Deployment\sidepc-diagnostic-service.ps1') `
                    -Run -Root $root -RunId $runId -SystemName $systemName
            } catch {
                if ($_.Exception.Message -ceq 'Diagnostics are not enabled and configured on the service host.') {
                    return 'disabled'
                }
                if ($_.Exception -is [UnauthorizedAccessException]) { return 'access-denied' }
                if ($_.Exception -is [IO.DirectoryNotFoundException] -or $_.Exception -is [Management.Automation.ItemNotFoundException]) {
                    return 'directory-missing'
                }
                return 'worker-error'
            }
        }
        return [pscustomobject]@{ job = $job; record = $record; path = $path; started = [DateTime]::UtcNow }
    } catch {
        $record.state = 'failure'
        $record.description = 'Diagnostics request failed; investigate service log'
        Write-ServiceEvent "Diagnostics request $id could not start; error type: $($_.Exception.GetType().Name)." 'Error'
        Save-InstallRecord $path $record
        try {
            Set-InstallStatus $statusHeaders $record
            $record.reported = $true
            Save-InstallRecord $path $record
        } catch { Write-ServiceEvent "Could not report diagnostics request $id; will retry status reporting." 'Error' }
    }
}

function Complete-DiagnosticRun($active, $statusHeaders) {
    $timedOut = $false
    if ($active.job.State -notin @('Completed', 'Failed', 'Stopped') -and
        [DateTime]::UtcNow -gt $active.started.AddMinutes(45)) {
        Stop-Job -Job $active.job -ErrorAction SilentlyContinue
        $timedOut = $true
    }
    if ($active.job.State -notin @('Completed', 'Failed', 'Stopped')) { return $false }
    $record = $active.record
    try {
        $outcome = @(Receive-Job -Job $active.job -ErrorAction Stop)
        if ($active.job.State -cne 'Completed' -or $outcome.Count -ne 1 -or
            $outcome[0] -cnotin @('success', 'failure', 'disabled', 'access-denied', 'directory-missing', 'worker-error')) {
            throw 'Diagnostics worker failed.'
        }
        switch ([string]$outcome[0]) {
            'success' { $record.state = 'success'; $record.description = 'Diagnostics report ready' }
            'failure' { $record.state = 'failure'; $record.description = 'Diagnostics report ready with errors' }
            'disabled' { $record.state = 'failure'; $record.description = 'Diagnostics disabled or not configured' }
            'access-denied' { $record.state = 'failure'; $record.description = 'Diagnostics service access denied' }
            'directory-missing' { $record.state = 'failure'; $record.description = 'Diagnostics directory or file missing' }
            default { $record.state = 'failure'; $record.description = 'Diagnostics worker failed; inspect service host' }
        }
    } catch {
        $record.state = 'failure'
        $record.description = 'Diagnostics failed; investigate service log'
        if ($timedOut) { $record.description = 'Diagnostics timed out; no report is available' }
        Write-ServiceEvent "Diagnostics request $($record.run_id) failed; error type: $($_.Exception.GetType().Name)." 'Error'
    } finally { Remove-Job -Job $active.job -Force -ErrorAction SilentlyContinue }
    Save-InstallRecord $active.path $record
    try {
        Set-InstallStatus $statusHeaders $record
        $record.reported = $true
        Save-InstallRecord $active.path $record
    } catch { Write-ServiceEvent "Could not report diagnostics request $($record.run_id); will retry status reporting." 'Error' }
    return $true
}

function Sync-InstallRecords($statusHeaders, [string] $journal, [long] $activeDiagnosticId = 0) {
    foreach ($file in Get-ChildItem -LiteralPath $journal -Filter '*.json' -File) {
        $record = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json
        if ($activeDiagnosticId -gt 0 -and $record.run_id -eq $activeDiagnosticId -and
            $record.PSObject.Properties['operation'] -and $record.operation -ceq 'diagnostics' -and
            $record.state -ceq 'pending') { continue }
        if ($record.state -eq 'pending') {
            $record.state = 'error'
            $record.description = 'Service interrupted; investigate before retrying'
            $record.reported = $false
            Save-InstallRecord $file.FullName $record
        }
        if (-not $record.reported) {
            Set-InstallStatus $statusHeaders $record
            $record.reported = $true
            Save-InstallRecord $file.FullName $record
        }
    }
}

function Start-InstallService {
    $mutex = [Threading.Mutex]::new($false, 'Global\SidePcInstallService')
    if (-not $mutex.WaitOne(0)) { throw 'Another install service instance is running.' }
    try {
        . (Join-Path $script:Root 'SidePC-Runner-Deployment\sidepc-diagnostic-storage.ps1')
        $journal = Join-Path $script:Root 'journal'
        if (-not (Test-Path -LiteralPath $journal -PathType Container)) { throw 'Protected journal directory is missing.' }
        $settings = Get-Content -LiteralPath (Join-Path $script:Root 'settings.json') -Raw | ConvertFrom-Json
        if ([string]::IsNullOrWhiteSpace([string]$settings.winrm_username)) { throw 'WinRM username is missing.' }
        $readHeaders = New-GitHubHeaders (Read-RequiredFile 'github-token.txt')
        $statusHeaders = New-GitHubHeaders (Read-RequiredFile 'status-token.txt')
        $null = Read-RequiredFile 'runner-admin-token.txt'
        $null = Read-RequiredFile 'winrm-password.txt' -PreserveWhitespace
        $startFile = Join-Path $journal 'start.txt'
        if (-not (Test-Path -LiteralPath $startFile)) {
            $started = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
            $stream = [IO.File]::Open($startFile, [IO.FileMode]::CreateNew)
            try {
                $bytes = [Text.Encoding]::ASCII.GetBytes($started)
                $stream.Write($bytes, 0, $bytes.Length)
                $stream.Flush($true)
            } finally { $stream.Dispose() }
        }
        $since = [DateTimeOffset]::Parse([IO.File]::ReadAllText($startFile))
        $lifecycleStartFile = Join-Path $journal 'lifecycle-start.txt'
        if (-not (Test-Path -LiteralPath $lifecycleStartFile)) {
            $started = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
            $stream = [IO.File]::Open($lifecycleStartFile, [IO.FileMode]::CreateNew)
            try {
                $bytes = [Text.Encoding]::ASCII.GetBytes($started)
                $stream.Write($bytes, 0, $bytes.Length)
                $stream.Flush($true)
            } finally { $stream.Dispose() }
        }
        $lifecycleSince = [DateTimeOffset]::Parse([IO.File]::ReadAllText($lifecycleStartFile))
        $diagnosticStartFile = Join-Path $journal 'diagnostics-start.txt'
        if (-not (Test-Path -LiteralPath $diagnosticStartFile)) {
            $started = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
            $stream = [IO.File]::Open($diagnosticStartFile, [IO.FileMode]::CreateNew)
            try {
                $bytes = [Text.Encoding]::ASCII.GetBytes($started)
                $stream.Write($bytes, 0, $bytes.Length)
                $stream.Flush($true)
            } finally { $stream.Dispose() }
        }
        $diagnosticSince = [DateTimeOffset]::Parse([IO.File]::ReadAllText($diagnosticStartFile))
        $activeDiagnostic = $null
        $nextDiagnosticCleanup = [DateTime]::MinValue
        Sync-InstallRecords $statusHeaders $journal
        Write-ServiceEvent 'Install service is ready to receive new requests.'
        while ($true) {
            try {
                if ($activeDiagnostic -and (Complete-DiagnosticRun $activeDiagnostic $statusHeaders)) {
                    $activeDiagnostic = $null
                }
                if ([DateTime]::UtcNow -ge $nextDiagnosticCleanup) {
                    $nextDiagnosticCleanup = [DateTime]::UtcNow.AddHours(6)
                    try {
                        $diagnosticDirectory = Join-Path $script:Root 'diagnostic-results'
                        if (Test-Path -LiteralPath $diagnosticDirectory) {
                            Remove-ExpiredDiagnosticReports $diagnosticDirectory
                        }
                    } catch {
                        Write-ServiceEvent "Diagnostics report cleanup failed; error type: $($_.Exception.GetType().Name)." 'Error'
                    }
                }
                $activeId = 0
                if ($activeDiagnostic) { $activeId = [long]$activeDiagnostic.record.run_id }
                Sync-InstallRecords $statusHeaders $journal $activeId
                $main = Invoke-RestMethod -Headers $readHeaders -Uri "$script:Api/commits/main" -TimeoutSec 30 -ErrorAction Stop
                $runs = @()
                $page = 1
                do {
                    $result = Invoke-RestMethod -Headers $readHeaders -Uri "$script:Api/actions/workflows/sidepc-install-request.yml/runs?event=workflow_dispatch&branch=main&status=success&per_page=100&page=$page" -TimeoutSec 30 -ErrorAction Stop
                    $batch = @($result.workflow_runs)
                    $runs += @($batch | Where-Object { [DateTimeOffset]::Parse($_.created_at) -ge $since })
                    $page++
                    if ($page -gt 101 -and $batch.Count -eq 100) { throw 'Too many workflow runs to poll safely.' }
                } while ($batch.Count -eq 100 -and [DateTimeOffset]::Parse($batch[-1].created_at) -ge $since)
                foreach ($run in ($runs | Sort-Object created_at)) {
                    Process-InstallRun $run $readHeaders $statusHeaders $settings $journal ([string]$main.sha)
                }
                foreach ($operation in @('update', 'uninstall')) {
                    $runs = @()
                    $page = 1
                    do {
                        $result = Invoke-RestMethod -Headers $readHeaders -Uri "$script:Api/actions/workflows/sidepc-$operation-request.yml/runs?event=workflow_dispatch&branch=main&status=success&per_page=100&page=$page" -TimeoutSec 30 -ErrorAction Stop
                        $batch = @($result.workflow_runs)
                        $runs += @($batch | Where-Object { [DateTimeOffset]::Parse($_.created_at) -ge $lifecycleSince })
                        $page++
                        if ($page -gt 101 -and $batch.Count -eq 100) { throw 'Too many workflow runs to poll safely.' }
                    } while ($batch.Count -eq 100 -and [DateTimeOffset]::Parse($batch[-1].created_at) -ge $lifecycleSince)
                    foreach ($run in ($runs | Sort-Object created_at)) {
                        Process-LifecycleRun $run $operation $readHeaders $statusHeaders $settings $journal ([string]$main.sha)
                    }
                }
                if (-not $activeDiagnostic) {
                    $runs = @()
                    $page = 1
                    do {
                        $result = Invoke-RestMethod -Headers $readHeaders -Uri "$script:Api/actions/workflows/sidepc-diagnostics-request.yml/runs?event=workflow_dispatch&branch=main&status=success&per_page=100&page=$page" -TimeoutSec 30 -ErrorAction Stop
                        $batch = @($result.workflow_runs)
                        $runs += @($batch | Where-Object { [DateTimeOffset]::Parse($_.created_at) -ge $diagnosticSince })
                        $page++
                        if ($page -gt 101 -and $batch.Count -eq 100) { throw 'Too many workflow runs to poll safely.' }
                    } while ($batch.Count -eq 100 -and [DateTimeOffset]::Parse($batch[-1].created_at) -ge $diagnosticSince)
                    foreach ($run in ($runs | Sort-Object created_at)) {
                        $activeDiagnostic = Start-DiagnosticRun $run $readHeaders $statusHeaders $journal ([string]$main.sha)
                        if ($activeDiagnostic) { break }
                    }
                }
            } catch {
                Write-ServiceEvent "Install polling failed; error type: $($_.Exception.GetType().Name)." 'Error'
            }
            Start-Sleep -Seconds 30
        }
    } finally {
        $mutex.ReleaseMutex()
        $mutex.Dispose()
    }
}

if ($RunService) {
    try { Start-InstallService } catch {
        Write-ServiceEvent "Install service stopped; error type: $($_.Exception.GetType().Name)." 'Error'
        throw
    }
}
