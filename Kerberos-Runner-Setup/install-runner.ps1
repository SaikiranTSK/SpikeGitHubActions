[CmdletBinding()]
param(
    [string] $TargetName,
    [ValidateSet('Validate', 'Install')]
    [string] $Mode = 'Validate',
    [string] $Confirmation,
    [string] $RunnerVersion,
    [string] $RunnerSha256,
    [string] $ConfigPath = (Join-Path $PSScriptRoot 'approved-targets.json')
)

function Get-ApprovedKerberosTarget {
    param([string] $Path, [string] $Name, [string] $Repository)
    $config = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json
    if ($Repository -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$' -or
        $config.repository -cne $Repository) {
        throw 'The workflow repository must exactly match the reviewed repository in approved-targets.json.'
    }
    if ($Name -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$') { throw 'Invalid target name.' }
    $matches = @($config.targets | Where-Object { $_.name -ieq $Name })
    if ($matches.Count -ne 1 -or $matches[0].name -cne $Name) {
        throw 'Select exactly one target using its exact approved name.'
    }
    $target = $matches[0]
    if ($target.approved -isnot [bool] -or -not $target.approved) { throw 'Target installation is not approved.' }
    if ($target.host -notmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,62}(\.[A-Za-z0-9][A-Za-z0-9-]{0,62})+$') {
        throw 'Kerberos requires an approved FQDN, never an IP address or short name.'
    }
    $ip = $null
    if ([Net.IPAddress]::TryParse($target.host, [ref]$ip)) { throw 'IP addresses are not Kerberos targets.' }
    if (-not (($target.transport -ceq 'http' -and $target.port -eq 5985) -or
              ($target.transport -ceq 'https' -and $target.port -eq 5986))) {
        throw 'Only approved HTTP/5985 or HTTPS/5986 WinRM endpoints are supported.'
    }
    return $target
}

function Assert-NoRegisteredRunner {
    param([string] $Api, [hashtable] $Headers, [string[]] $Names)
    $page = 1
    do {
        $response = Invoke-RestMethod -Uri "${Api}?per_page=100&page=$page" -Headers $Headers -ErrorAction Stop
        foreach ($runner in @($response.runners)) {
            if ($Names -icontains $runner.name -or
                @($runner.labels | Where-Object { $Names -icontains $_.name }).Count -gt 0) {
                throw 'An existing GitHub runner matches this target or host. Nothing will be replaced.'
            }
        }
        $page++
    } while (@($response.runners).Count -eq 100)
}

function Invoke-KerberosRunnerSetup {
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    if ($env:OS -cne 'Windows_NT' -or $env:GITHUB_REF -cne 'refs/heads/main' -or
        $env:GITHUB_RUN_ATTEMPT -cne '1') {
        throw 'Run a fresh dispatch from main on the approved Windows bootstrap runner.'
    }
    $target = Get-ApprovedKerberosTarget -Path $ConfigPath -Name $TargetName -Repository $env:GITHUB_REPOSITORY
    if ($Mode -eq 'Install' -and $Confirmation -cne $target.name) { throw 'Installation confirmation must equal the target name.' }
    foreach ($secret in @('KERBEROS_USERNAME', 'KERBEROS_PASSWORD', 'RUNNER_ADMIN_TOKEN')) {
        if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($secret))) { throw "Missing secret $secret." }
    }
    if ($Mode -eq 'Install' -and ($RunnerVersion -cnotmatch '^\d+\.\d+\.\d+$' -or $RunnerSha256 -notmatch '^[a-fA-F0-9]{64}$')) {
        throw 'Install requires an approved runner version and its Windows x64 SHA256 checksum.'
    }
    $headers = @{
        Authorization = "Bearer $env:RUNNER_ADMIN_TOKEN"
        Accept = 'application/vnd.github+json'
        'X-GitHub-Api-Version' = '2022-11-28'
    }
    $api = "https://api.github.com/repos/$env:GITHUB_REPOSITORY/actions/runners"
    $names = @([string]$target.name, [string]$target.host, $target.host.Split('.')[0])
    Assert-NoRegisteredRunner -Api $api -Headers $headers -Names $names
    $credential = [pscredential]::new($env:KERBEROS_USERNAME,
        [Net.NetworkCredential]::new('', $env:KERBEROS_PASSWORD).SecurePassword)
    $session = $null
    $stage = $null
    $localStage = $null
    $registration = $null
    $token = $null
    $remoteAction = {
        param($phase, $expectedHost, $path, $expectedHash, $runnerName, $repoUrl, $registrationToken)
        $ErrorActionPreference = 'Stop'
        Set-StrictMode -Version Latest
        if ($env:COMPUTERNAME -ine $expectedHost.Split('.')[0]) { throw 'Remote computer does not match the approved host.' }
        $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Remote administrator privileges required.' }
        if ($phase -ne 'Cleanup') {
            if (-not [Environment]::Is64BitOperatingSystem -or $env:PROCESSOR_ARCHITECTURE -ine 'AMD64' -or
                $PSVersionTable.PSVersion.Major -lt 5) { throw 'Windows x64 and 64-bit PowerShell 5+ required.' }
            if (Test-Path -LiteralPath 'C:\actions-runner') { throw 'Runner directory already exists; investigate manually.' }
            if (@(Get-CimInstance Win32_Service -Filter "Name LIKE 'actions.runner.%'" -ErrorAction Stop).Count -gt 0 -or
                @(Get-Process -ErrorAction Stop | Where-Object { $_.ProcessName -in @('Runner.Listener', 'Runner.Worker') }).Count -gt 0) {
                throw 'An existing runner service or process was found; nothing will be replaced.'
            }
        }
        if ($phase -eq 'Preflight') { return }
        if ($path -cnotmatch '^C:\\ProgramData\\kerberos-runner-[a-f0-9]{32}$') { throw 'Unexpected staging path.' }
        foreach ($parent in @('C:\ProgramData', $path)) {
            if ((Test-Path -LiteralPath $parent) -and
                ((Get-Item -LiteralPath $parent -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw 'Refusing a staging reparse point.'
            }
        }
        $zip = Join-Path $path 'runner.zip'
        if ($phase -eq 'Stage') {
            if (Test-Path -LiteralPath $path) { throw 'Staging path already exists.' }
            New-Item -ItemType Directory -Path $path -ErrorAction Stop | Out-Null
            $acl = Get-Acl -LiteralPath $path
            $acl.SetAccessRuleProtection($true, $false)
            foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
                $identity = [Security.Principal.SecurityIdentifier]::new($sid)
                $rule = [Security.AccessControl.FileSystemAccessRule]::new(
                    $identity, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')
                $acl.AddAccessRule($rule)
            }
            Set-Acl -LiteralPath $path -AclObject $acl
            return
        }
        if ($phase -eq 'Cleanup') {
            if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force -ErrorAction Stop }
            Remove-Item -LiteralPath $path -ErrorAction Stop
            return
        }
        if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ine $expectedHash) { throw 'Remote runner package checksum mismatch.' }
        if ($phase -eq 'Verify') { return }
        if ($phase -ne 'Install') { throw 'Unsupported remote phase.' }
        New-Item -ItemType Directory -Path 'C:\actions-runner' -ErrorAction Stop | Out-Null
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::ExtractToDirectory($zip, 'C:\actions-runner')
        # The runner reads this environment variable instead of receiving a token argument.
        $env:ACTIONS_RUNNER_INPUT_TOKEN = $registrationToken
        $registrationToken = $null
        Push-Location 'C:\actions-runner'
        try {
            $output = @(& .\config.cmd --unattended --url $repoUrl --name $runnerName `
                --labels $expectedHost --work _work --runasservice --windowslogonaccount 'NT AUTHORITY\NETWORK SERVICE' 2>&1)
            if ($LASTEXITCODE -ne 0) {
                throw 'Runner configuration failed. Inspect restricted target diagnostics; output is not published because it may contain a token.'
            }
            $serviceName = Get-Content -LiteralPath '.service' -Raw -ErrorAction Stop
            $serviceName = $serviceName.Trim()
            if ($serviceName -notlike 'actions.runner.*') { throw 'Unexpected runner service identity.' }
            $service = Get-Service -Name $serviceName -ErrorAction Stop
            if ($service.Status -ne 'Running') { Start-Service -Name $serviceName -ErrorAction Stop }
            (Get-Service -Name $serviceName).WaitForStatus('Running', [TimeSpan]::FromSeconds(30))
        } finally {
            $env:ACTIONS_RUNNER_INPUT_TOKEN = $null
            $output = $null
            Pop-Location
        }
    }
    try {
        try {
            $session = New-PSSession -ComputerName $target.host -Port $target.port `
                -UseSSL:($target.transport -ceq 'https') -Authentication Kerberos -Credential $credential -ErrorAction Stop
        } catch {
            throw 'Kerberos session failed. From this bootstrap runner verify target WinRM, domain DNS/KDC reachability, time, SPN, trust and credentials. TCP 5985 or laptop VPN success alone is insufficient. No fallback was attempted.'
        }
        Invoke-Command -Session $session -ScriptBlock $remoteAction -ArgumentList 'Preflight', $target.host -ErrorAction Stop
        if ($Mode -eq 'Validate') {
            Write-Output 'Validation passed: Kerberos authenticated, remote administrator checks passed, and no existing matching runner was found. Target unchanged; outbound runner connectivity is not yet verified.'
            return
        }
        $localStage = Join-Path ([IO.Path]::GetTempPath()) ("kerberos-runner-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $localStage -ErrorAction Stop | Out-Null
        $zip = Join-Path $localStage 'runner.zip'
        $url = "https://github.com/actions/runner/releases/download/v$RunnerVersion/actions-runner-win-x64-$RunnerVersion.zip"
        Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing -ErrorAction Stop
        if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ine $RunnerSha256) { throw 'Downloaded runner package checksum mismatch.' }
        $candidate = 'C:\ProgramData\kerberos-runner-' + [guid]::NewGuid().ToString('N')
        try {
            Invoke-Command -Session $session -ScriptBlock $remoteAction -ArgumentList 'Stage', $target.host, $candidate -ErrorAction Stop
        } catch { throw "Remote staging creation failed; inspect $candidate before retrying." }
        $stage = $candidate
        Copy-Item -LiteralPath $zip -Destination (Join-Path $stage 'runner.zip') -ToSession $session -ErrorAction Stop
        Invoke-Command -Session $session -ScriptBlock $remoteAction -ArgumentList 'Verify', $target.host, $stage, $RunnerSha256 -ErrorAction Stop
        Assert-NoRegisteredRunner -Api $api -Headers $headers -Names $names
        $registration = Invoke-RestMethod -Method Post -Uri "$api/registration-token" -Headers $headers -ErrorAction Stop
        $token = [string]$registration.token
        if ([string]::IsNullOrWhiteSpace($token) -or $token -notmatch '^[A-Za-z0-9_-]+$') { throw 'Invalid registration token response.' }
        Write-Output "::add-mask::$token"
        Invoke-Command -Session $session -ScriptBlock $remoteAction -ArgumentList 'Install', $target.host, $stage, $RunnerSha256, $target.name, "https://github.com/$env:GITHUB_REPOSITORY", $token -ErrorAction Stop
    } finally {
        $token = $null
        $registration = $null
        $credential = $null
        $cleanupErrors = @()
        if ($session) {
            if ($stage) {
                try { Invoke-Command -Session $session -ScriptBlock $remoteAction -ArgumentList 'Cleanup', $target.host, $stage -ErrorAction Stop }
                catch { $cleanupErrors += "Remote staging cleanup failed; inspect $stage." }
            }
            try { Remove-PSSession -Session $session -ErrorAction Stop }
            catch { $cleanupErrors += 'Session cleanup failed.' }
        }
        if ($localStage) {
            try {
                $localZip = Join-Path $localStage 'runner.zip'
                if (Test-Path -LiteralPath $localZip) { Remove-Item -LiteralPath $localZip -Force -ErrorAction Stop }
                Remove-Item -LiteralPath $localStage -ErrorAction Stop
            } catch { $cleanupErrors += 'Local package cleanup failed; inspect bootstrap runner temporary storage.' }
        }
        if ($cleanupErrors.Count -gt 0) { throw ($cleanupErrors -join ' ') }
    }
    Write-Output "Runner $($target.name) installed; Windows service is running. Confirm Online in repository Settings > Actions > Runners."
}

if ($MyInvocation.InvocationName -ne '.') { Invoke-KerberosRunnerSetup }
