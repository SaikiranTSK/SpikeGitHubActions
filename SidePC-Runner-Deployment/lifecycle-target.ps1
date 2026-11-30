param(
    [Parameter(Mandatory)] [ValidateSet('preflight', 'stage', 'update', 'backup', 'unregister', 'finalize')] [string] $Phase,
    [Parameter(Mandatory)] [string] $Name,
    [Parameter(Mandatory)] [long] $RunnerId,
    [Parameter(Mandatory)] [long] $RunId,
    [string] $Version,
    [string] $Digest,
    [string] $RemovalToken
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = 'C:\actions-runner'
$backupRoot = 'C:\actions-runner-backups'
$requestDir = Join-Path $backupRoot "run-$RunId"
$work = Join-Path $root '_work'
$repoUrl = 'https://github.com/philips-internal/STA-jenkinsToGithubActions'
if ($RunId -le 0 -or $RunnerId -le 0 -or $Name -notmatch '^[A-Za-z0-9][A-Za-z0-9 _-]{0,99}$') {
    throw 'Invalid target request.'
}
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'An elevated target session is required.'
}
if ([Environment]::GetEnvironmentVariable('TAF_SUT_NAME', 'Machine') -ine $Name) {
    throw 'Target identity does not match the request.'
}

function Assert-PlainDirectory([string] $path) {
    $item = Get-Item -LiteralPath $path -Force
    if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Expected a non-reparse directory.'
    }
}

function Get-RunnerState {
    Assert-PlainDirectory $root
    Assert-PlainDirectory $work
    $config = Get-Content -LiteralPath (Join-Path $root '.runner') -Raw | ConvertFrom-Json
    if ($config.AgentName -ine $Name -or [long]$config.AgentId -ne $RunnerId -or
        $config.GitHubUrl.TrimEnd('/') -ine $repoUrl -or $config.WorkFolder -cne '_work') {
        throw 'Runner configuration does not match the request.'
    }
    $serviceName = [IO.File]::ReadAllText((Join-Path $root '.service')).Trim()
    if ($serviceName -notmatch '^actions\.runner\.[A-Za-z0-9._-]+$') { throw 'Unexpected runner service name.' }
    $services = @(Get-CimInstance Win32_Service | Where-Object { $_.Name -ceq $serviceName })
    if ($services.Count -ne 1 -or $services[0].PathName.Trim('"') -ine "$root\bin\RunnerService.exe") {
        throw 'Runner service identity or executable does not match.'
    }
    return [pscustomobject]@{ Config = $config; Service = $services[0]; ServiceName = $serviceName }
}

function Assert-UpdatePolicy($state) {
    if (-not $state.Config.PSObject.Properties['DisableUpdate'] -or $state.Config.DisableUpdate -ne $true) {
        throw 'Automatic updates are not disabled for this runner.'
    }
    if ($state.Service.StartName -notin @('LocalSystem', 'NT AUTHORITY\SYSTEM')) {
        throw 'Only LocalSystem runner services are supported for updates.'
    }
    if ($Version -notmatch '^\d+\.\d+\.\d+$' -or $Digest -notmatch '^[0-9a-f]{64}$') {
        throw 'Invalid approved update.'
    }
    $current = (& (Join-Path $root 'bin\Runner.Listener.exe') --version | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or $current -notmatch '^\d+\.\d+\.\d+$' -or [version]$current -ge [version]$Version) {
        throw 'Runner must be older than the approved version.'
    }
}

function New-ProtectedRequestDirectory {
    if (-not (Test-Path -LiteralPath $backupRoot)) {
        New-Item -ItemType Directory -Path $backupRoot | Out-Null
        $acl = Get-Acl -LiteralPath $backupRoot
        $acl.SetAccessRuleProtection($true, $false)
        foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
            $rule = New-Object Security.AccessControl.FileSystemAccessRule(
                (New-Object Security.Principal.SecurityIdentifier($sid)), 'FullControl',
                'ContainerInherit,ObjectInherit', 'None', 'Allow')
            $acl.AddAccessRule($rule)
        }
        Set-Acl -LiteralPath $backupRoot -AclObject $acl
    }
    Assert-PlainDirectory $backupRoot
    $acl = Get-Acl -LiteralPath $backupRoot
    foreach ($rule in $acl.Access) {
        if ($rule.AccessControlType -eq 'Allow') {
            $sid = $rule.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value
            if ($sid -notin @('S-1-5-18', 'S-1-5-32-544')) { throw 'Backup root has untrusted access.' }
        }
    }
    if (Test-Path -LiteralPath $requestDir) { throw 'Request backup already exists; investigate before retrying.' }
    New-Item -ItemType Directory -Path $requestDir | Out-Null
    Assert-PlainDirectory $requestDir
}

function Get-WorkManifest([string] $path) {
    Assert-PlainDirectory $path
    $items = New-Object 'System.Collections.Generic.List[object]'
    $pending = New-Object 'System.Collections.Generic.Stack[string]'
    $pending.Push($path)
    while ($pending.Count -gt 0) {
        $dir = $pending.Pop()
        foreach ($item in @(Get-ChildItem -LiteralPath $dir -Force)) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Work folder contains a reparse point.' }
            $relative = $item.FullName.Substring($path.Length).TrimStart('\')
            if ($item.PSIsContainer) {
                $items.Add("D:$relative")
                $pending.Push($item.FullName)
            } else {
                $hash = (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash
                $items.Add("F:$relative`:$($item.Length):$hash")
            }
        }
    }
    return @($items | Sort-Object)
}

function Assert-BackupMatches {
    $backup = Join-Path $requestDir '_work'
    $sourceManifest = @(Get-WorkManifest $work)
    $backupManifest = @(Get-WorkManifest $backup)
    if ($sourceManifest.Count -ne $backupManifest.Count -or
        ($sourceManifest -join "`0") -cne ($backupManifest -join "`0")) {
        throw 'Work backup verification failed.'
    }
}

function Stop-Runner($state) {
    if ($state.Service.State -cne 'Running' -or $state.Service.StartMode -notin @('Auto', 'Manual')) {
        throw 'Expected a running service with a supported start mode.'
    }
    Set-Service -Name $state.ServiceName -StartupType Disabled
    Stop-Service -Name $state.ServiceName -ErrorAction Stop
    (Get-Service -Name $state.ServiceName).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(60))
}

function Move-RunnerDirectory([string] $source, [string] $destination) {
    for ($attempt = 0; ; $attempt++) {
        try {
            [IO.Directory]::Move($source, $destination)
            return
        } catch {
            $cause = $_.Exception.InnerException
            if ($cause -isnot [IO.IOException]) { throw }
            $code = $cause.HResult -band 0xffff
            if ($attempt -ge 19 -or $code -notin @(5, 32, 33) -or
                -not (Test-Path -LiteralPath $source) -or (Test-Path -LiteralPath $destination)) { throw }
            Start-Sleep -Seconds 1
        }
    }
}

function Read-Marker([string] $expected) {
    Assert-PlainDirectory $requestDir
    $marker = Get-Content -LiteralPath (Join-Path $requestDir 'request.json') -Raw | ConvertFrom-Json
    if ($marker.operation -cne $expected -or [long]$marker.runner_id -ne $RunnerId -or
        [long]$marker.run_id -ne $RunId -or $marker.name -cne $Name) {
        throw 'Invalid lifecycle backup marker.'
    }
    return $marker
}

switch ($Phase) {
    'preflight' {
        $state = Get-RunnerState
        if ($state.Service.State -cne 'Running' -or $state.Service.StartMode -notin @('Auto', 'Manual')) {
            throw 'Runner service is not running normally.'
        }
        if ($Version) { Assert-UpdatePolicy $state }
    }
    'stage' {
        $state = Get-RunnerState
        Assert-UpdatePolicy $state
        New-ProtectedRequestDirectory
        $archive = Join-Path $requestDir 'runner.zip'
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -UseBasicParsing -Uri "https://github.com/actions/runner/releases/download/v$Version/actions-runner-win-x64-$Version.zip" -OutFile $archive -TimeoutSec 300
        if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ine $Digest) { throw 'Runner package hash mismatch.' }
        $staged = Join-Path $requestDir 'package'
        Expand-Archive -LiteralPath $archive -DestinationPath $staged
        Assert-PlainDirectory (Join-Path $staged 'bin')
        Assert-PlainDirectory (Join-Path $staged 'externals')
        $stagedVersion = (& (Join-Path $staged 'bin\Runner.Listener.exe') --version | Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or $stagedVersion -cne $Version) { throw 'Staged runner version mismatch.' }
        @{ operation = 'update'; runner_id = $RunnerId; run_id = $RunId; name = $Name
           version = $Version; service = $state.ServiceName; start_mode = $state.Service.StartMode
           start_account = $state.Service.StartName } |
            ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $requestDir 'request.json') -Encoding UTF8
    }
    'update' {
        $marker = Read-Marker 'update'
        $state = Get-RunnerState
        Assert-UpdatePolicy $state
        if ($marker.version -cne $Version -or $marker.service -cne $state.ServiceName -or
            $marker.start_mode -cne $state.Service.StartMode -or
            $marker.start_account -cne $state.Service.StartName) { throw 'Runner changed after staging.' }
        $staged = Join-Path $requestDir 'package'
        foreach ($part in @('bin', 'externals')) {
            Assert-PlainDirectory (Join-Path $staged $part)
            if (Test-Path -LiteralPath (Join-Path $root "$part.previous-$RunId")) { throw 'Previous binary backup exists.' }
        }
        Stop-Runner $state
        foreach ($part in @('bin', 'externals')) {
            Move-RunnerDirectory (Join-Path $root $part) (Join-Path $root "$part.previous-$RunId")
            Move-RunnerDirectory (Join-Path $staged $part) (Join-Path $root $part)
        }
        $installedVersion = (& (Join-Path $root 'bin\Runner.Listener.exe') --version | Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or $installedVersion -cne $Version) { throw 'Updated binary verification failed.' }
        $after = Get-RunnerState
        if ($after.ServiceName -cne $marker.service -or $after.Service.StartName -cne $marker.start_account) {
            throw 'Runner service changed during update.'
        }
        $startType = if ($marker.start_mode -ceq 'Auto') { 'Automatic' } else { 'Manual' }
        Set-Service -Name $marker.service -StartupType Manual
        try {
            Start-Service -Name $marker.service
            (Get-Service -Name $marker.service).WaitForStatus('Running', [TimeSpan]::FromSeconds(60))
            Set-Service -Name $marker.service -StartupType $startType
        } catch {
            Set-Service -Name $marker.service -StartupType Disabled
            Stop-Service -Name $marker.service -ErrorAction Stop
            throw
        }
    }
    'backup' {
        $state = Get-RunnerState
        New-ProtectedRequestDirectory
        @{ operation = 'uninstall'; runner_id = $RunnerId; run_id = $RunId; name = $Name
           service = $state.ServiceName; start_mode = $state.Service.StartMode } |
            ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $requestDir 'request.json') -Encoding UTF8
        Stop-Runner $state
        $null = @(Get-WorkManifest $work)
        $backup = Join-Path $requestDir '_work'
        & robocopy.exe $work $backup /E /COPY:DAT /DCOPY:DAT /XJ /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
        if ($LASTEXITCODE -ge 8) { throw 'Work backup copy failed.' }
        Assert-BackupMatches
        [IO.File]::WriteAllText((Join-Path $requestDir 'backup-verified.txt'), 'verified')
    }
    'unregister' {
        $marker = Read-Marker 'uninstall'
        if (-not (Test-Path -LiteralPath (Join-Path $requestDir 'backup-verified.txt') -PathType Leaf)) {
            throw 'Verified backup marker is missing.'
        }
        $state = Get-RunnerState
        if ($state.ServiceName -cne $marker.service -or $state.Service.State -cne 'Stopped' -or
            $state.Service.StartMode -cne 'Disabled') { throw 'Runner service changed after backup.' }
        Assert-BackupMatches
        if ([string]::IsNullOrWhiteSpace($RemovalToken)) { throw 'Removal token is missing.' }
        Push-Location $root
        try {
            & (Join-Path $root 'config.cmd') remove --token $RemovalToken | Out-Null
            if ($LASTEXITCODE -ne 0) { throw 'Runner unregister failed.' }
        } finally { Pop-Location }
        if (@(Get-CimInstance Win32_Service | Where-Object { $_.Name -ceq $marker.service }).Count -ne 0 -or
            (Test-Path -LiteralPath (Join-Path $root '.runner'))) {
            throw 'Runner unregistration did not complete.'
        }
    }
    'finalize' {
        $marker = Read-Marker 'uninstall'
        if (-not (Test-Path -LiteralPath (Join-Path $requestDir 'backup-verified.txt') -PathType Leaf)) {
            throw 'Verified backup marker is missing.'
        }
        Assert-PlainDirectory $root
        if (@(Get-CimInstance Win32_Service | Where-Object { $_.Name -ceq $marker.service }).Count -ne 0 -or
            (Test-Path -LiteralPath (Join-Path $root '.runner'))) { throw 'Runner is still configured.' }
        Assert-BackupMatches
        $destination = Join-Path $requestDir 'installation'
        if (Test-Path -LiteralPath $destination) { throw 'Installation backup already exists.' }
        [IO.Directory]::Move($root, $destination)
        if (Test-Path -LiteralPath $root) { throw 'Installation folder still exists.' }
    }
}
