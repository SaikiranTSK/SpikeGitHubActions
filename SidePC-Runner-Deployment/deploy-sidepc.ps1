param(
    # Ephemeral Code Hub runner hosts file used to pin the Side PC hostname to its approved PGN address.
    [string] $HostsFile = (Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'),
    [scriptblock] $ResolveHost = {
        param($name)
        @([System.Net.Dns]::GetHostAddresses($name) | ForEach-Object { $_.IPAddressToString })
    },
    [switch] $StrictBhargavaKerberos
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$repository = 'philips-internal/STA-jenkinsToGithubActions'
if ($env:TARGET_REPOSITORY -cne $repository) {
    throw 'This deployment is restricted to the intended internal repository.'
}
# Only install is implemented. Update and uninstall will be added as further actions.
$supportedActions = @('install')
if ($supportedActions -cnotcontains [string]$env:SIDEPC_ACTION) {
    throw 'Unsupported lifecycle action. Only install is currently implemented.'
}
foreach ($key in @('SIDEPC_SYSTEM_NAME', 'SIDEPC_PASSWORD', 'RUNNER_REGISTRATION_PAT')) {
    if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($key))) {
        throw "Required input or secret $key is missing."
    }
}

$name = $env:SIDEPC_SYSTEM_NAME.Trim()
if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9 _-]{0,99}$') {
    throw 'Invalid SystemName.'
}
$inventory = @(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'sidepc-inventory.json') -Raw |
    ConvertFrom-Json | ForEach-Object { $_ })
$entries = @($inventory | Where-Object { $_.name -ieq $name })
if ($entries.Count -ne 1) {
    throw 'SystemName must match exactly one approved inventory entry.'
}
$entry = $entries[0]
if ($null -eq $entry.PSObject.Properties['approved'] -or $entry.approved -isnot [bool] -or -not $entry.approved) {
    throw 'The selected inventory entry has not been approved for deployment.'
}
foreach ($property in @('host', 'username', 'winrmPort', 'winrmTransport', 'winrmAuthentication', 'pgnAddress')) {
    if ($null -eq $entry.PSObject.Properties[$property]) {
        throw "The approved inventory entry is missing $property."
    }
}
$name = [string]$entry.name
$hostName = [string]$entry.host
$username = [string]$entry.username
if ($hostName -notmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,62}(\.[A-Za-z0-9][A-Za-z0-9-]{0,62})+$') {
    throw 'The approved inventory entry must use a fully qualified hostname.'
}
if ([string]::IsNullOrWhiteSpace($username)) {
    throw 'The approved inventory entry has an empty username.'
}
$port = 0
if (-not [int]::TryParse([string]$entry.winrmPort, [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
    throw 'The approved inventory entry has an invalid WinRM port.'
}
$transport = [string]$entry.winrmTransport
$authentication = [string]$entry.winrmAuthentication
if ($transport -notin @('http', 'https') -or $authentication -notin @('Kerberos', 'Negotiate') -or
    ($transport -ieq 'http' -and $authentication -ine 'Kerberos')) {
    throw 'Invalid approved WinRM transport or authentication. HTTP requires Kerberos.'
}
$parsedAddress = $null
if (-not [Net.IPAddress]::TryParse([string]$entry.pgnAddress, [ref]$parsedAddress) -or
    $parsedAddress.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or
    $parsedAddress.IPAddressToString -cne [string]$entry.pgnAddress) {
    throw 'The approved inventory entry has an invalid pgnAddress (IPv4 required).'
}
$pgnAddress = $parsedAddress.IPAddressToString
$connection = [string]$env:SIDEPC_CONNECTION
if ([string]::IsNullOrWhiteSpace($connection)) { $connection = 'inventory' }
if ($StrictBhargavaKerberos -and
    ($name -cne 'Bhargava_BLR' -or $hostName -ine 'INGBTCPIC5DT152.code1.emi.philips.com' -or
     $pgnAddress -cne '10.232.113.161' -or $port -ne 5985 -or $transport -ine 'http' -or
     $authentication -ine 'Kerberos' -or $connection -cne 'inventory' -or $env:GITHUB_RUN_ATTEMPT -cne '1')) {
    throw 'The dedicated workflow requires the approved Bhargava HTTP Kerberos inventory entry and a first attempt.'
}
if ($connection -ceq 'bhargava-http-negotiate') {
    if ($name -ine 'Bhargava_BLR' -or $hostName -ine 'INGBTCPIC5DT152.code1.emi.philips.com' -or
        $pgnAddress -cne '10.232.113.161' -or $port -ne 5985 -or $transport -ine 'http') {
        throw 'HTTP Negotiate exception is restricted to the approved Bhargava PGN endpoint on HTTP port 5985.'
    }
    if ($env:SIDEPC_HTTP_NEGOTIATE_INSTALL_AUTHORIZED -cne 'true') {
        throw 'HTTP Negotiate installation requires separate security and target-owner approval for registration-token delivery.'
    }
    if ([string]::IsNullOrWhiteSpace($env:SIDEPC_USER)) {
        throw 'Repository secret SIDEPC_USER is required for the Bhargava HTTP Negotiate exception.'
    }
    $username = $env:SIDEPC_USER
    $authentication = 'Negotiate'
    Write-Warning 'HTTP Negotiate may select NTLM and does not independently verify the server. A real registration token will be sent over the session after preflight.'
} elseif ($connection -cne 'inventory') {
    throw 'Unknown connection selection.'
}
Write-Output "Action: $env:SIDEPC_ACTION; target: $name ($hostName via PGN $pgnAddress, WinRM $transport/$port, $authentication)."

$headers = @{
    Authorization = "Bearer $env:RUNNER_REGISTRATION_PAT"
    Accept = 'application/vnd.github+json'
    'X-GitHub-Api-Version' = '2022-11-28'
}
$baseUrl = "https://api.github.com/repos/$repository/actions/runners"
$pinMarker = '# sta-sidepc-pin-' + [guid]::NewGuid().ToString('N')
$pinEntry = "`r`n$pgnAddress`t$hostName`t$pinMarker`r`n"
$hostsEncoding = [Text.Encoding]::GetEncoding(28591)
$pinned = $false
$trustedChanged = $false
$trustedBefore = $null
$newTrusted = $null
$trustedPath = 'WSMan:\localhost\Client\TrustedHosts'
$session = $null
$stage = $null
$stageOwned = $false
$stageMarker = $null
$cmdHash = $null
$psHash = $null
$token = $null
try {
    $runners = @()
    $page = 1
    do {
        $response = Invoke-RestMethod -Headers $headers -Uri "${baseUrl}?per_page=100&page=$page"
        $batch = @($response.runners)
        $runners += $batch
        $page++
    } while ($batch.Count -eq 100)
    if (@($runners | Where-Object {
        $_.name -ieq $name -or $_.name -ieq $hostName -or @($_.labels | Where-Object {
            $_.name -ieq $name -or $_.name -ieq $hostName
        }).Count -gt 0
    }).Count -gt 0) {
        throw 'An existing GitHub runner matches the system name or hostname. Investigate it before installation.'
    }
    Write-Output 'PASS: no matching GitHub runner is registered.'

    # The hostname can resolve to several networks; only the PGN address is allowlisted for Code Hub.
    $answers = @(& $ResolveHost $hostName)
    foreach ($answer in $answers) { Write-Output "DNS answer: $answer" }
    if ($answers -notcontains $pgnAddress) {
        throw "The approved pgnAddress $pgnAddress is not one of the DNS answers for $hostName. Update the inventory only after verifying the address."
    }
    $tcp = Test-NetConnection -ComputerName $pgnAddress -Port $port -WarningAction SilentlyContinue -ErrorAction Stop
    if (-not $tcp -or -not $tcp.TcpTestSucceeded) {
        throw "TCP $port to the approved PGN address $pgnAddress is not reachable from this runner."
    }
    Write-Output "PASS: TCP $port reachable at $pgnAddress."

    $hostsLines = @()
    if (Test-Path -LiteralPath $HostsFile) { $hostsLines = @([IO.File]::ReadAllLines($HostsFile)) }
    $hostPattern = '(^|\s)' + [regex]::Escape($hostName) + '(\s|#|$)'
    if (@($hostsLines | Where-Object { $_ -notmatch '^\s*#' -and $_ -imatch $hostPattern }).Count -gt 0) {
        throw "The runner hosts file already contains an entry for $hostName. Refusing to override it."
    }
    try {
        [IO.File]::AppendAllText($HostsFile, $pinEntry, [Text.Encoding]::ASCII)
        $pinned = $true
    } catch {
        throw 'Could not pin the hostname to the PGN address; the runner hosts file is not writable.'
    }
    try { $null = & (Join-Path $env:SystemRoot 'System32\ipconfig.exe') /flushdns 2>&1 } catch { }
    $effective = $false
    for ($attempt = 0; $attempt -lt 5 -and -not $effective; $attempt++) {
        $resolved = @(& $ResolveHost $hostName)
        if ($resolved.Count -eq 1 -and $resolved[0] -ceq $pgnAddress) { $effective = $true } else { Start-Sleep -Seconds 2 }
    }
    if (-not $effective) {
        throw "Pinning $hostName to $pgnAddress did not take effect on this runner."
    }
    Write-Output "PASS: $hostName pinned to $pgnAddress on this runner."

    if ($connection -ceq 'bhargava-http-negotiate') {
        $trustedBefore = [string](Get-Item -Path $trustedPath -ErrorAction Stop).Value
        $trustedEntries = @($trustedBefore -split ',' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($hostName -notin @($trustedEntries | ForEach-Object { $_.Trim() })) {
            $newTrusted = if ($trustedBefore) { "$trustedBefore,$hostName" } else { $hostName }
            Set-Item -Path $trustedPath -Value $newTrusted -Force -ErrorAction Stop
            $trustedChanged = $true
        }
    }
    $credential = [pscredential]::new($username, [Net.NetworkCredential]::new('', $env:SIDEPC_PASSWORD).SecurePassword)
    try {
        $session = New-PSSession -ComputerName $hostName -Port $port -UseSSL:($transport -ieq 'https') `
            -Credential $credential -Authentication $authentication -ErrorAction Stop
    } catch {
        $githubEnv = [Environment]::GetEnvironmentVariable('GITHUB_ENV')
        if ($StrictBhargavaKerberos -and -not [string]::IsNullOrWhiteSpace($githubEnv)) {
            try { 'SIDEPC_KERBEROS_SESSION_FAILED=true' | Out-File -LiteralPath $githubEnv -Encoding utf8 -Append -ErrorAction Stop }
            catch { Write-Warning 'Could not schedule same-runner Kerberos diagnostics.' }
        }
        throw
    }
    $credential = $null
    Write-Output 'PASS: WinRM session to the Side PC.'
    $sutName = Invoke-Command -Session $session -ArgumentList ($hostName.Split('.')[0]) -ScriptBlock {
        param($expectedComputer)
        if ($env:COMPUTERNAME -ine $expectedComputer) {
            throw 'The connected computer name does not match the approved inventory hostname.'
        }
        $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            throw 'The remote session does not have elevated administrator privileges.'
        }
        if (Test-Path -LiteralPath 'C:\actions-runner') {
            throw 'C:\actions-runner already exists. Investigate existing or partial installation; nothing was removed.'
        }
        if (@(Get-CimInstance Win32_Service -Filter "Name LIKE 'actions.runner.%'" -ErrorAction Stop).Count -gt 0) {
            throw 'An Actions runner service already exists on this PC. Nothing was removed.'
        }
        [Environment]::GetEnvironmentVariable('TAF_SUT_NAME', 'Machine')
    }
    Write-Output 'PASS: remote preflight (administrator, no existing runner folder or service).'
    $sutName = @($sutName)
    if ($sutName.Count -ne 1 -or $sutName[0] -isnot [string] -or
        $sutName[0].Trim() -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$') {
        throw 'The Side PC machine environment variable TAF_SUT_NAME is missing or not a valid runner label. Nothing was changed.'
    }
    $sutName = $sutName[0].Trim()
    # The runner is named after the Side PC's own TAF_SUT_NAME, even when it differs from the inventory name.
    $runnerName = $sutName
    if ($runnerName -ieq $name) {
        Write-Output "TAF_SUT_NAME $runnerName matches the inventory name."
    } else {
        Write-Output "NOTE: TAF_SUT_NAME $runnerName differs from the inventory name $name; using TAF_SUT_NAME as the runner name."
    }
    if ($StrictBhargavaKerberos) {
        $runners = @()
        $page = 1
        do {
            $response = Invoke-RestMethod -Headers $headers -Uri "${baseUrl}?per_page=100&page=$page"
            $batch = @($response.runners)
            $runners += $batch
            $page++
        } while ($batch.Count -eq 100)
    }
    if (@($runners | Where-Object {
        $_.name -ieq $runnerName -or @($_.labels | Where-Object { $_.name -ieq $runnerName -or $_.name -ieq $hostName }).Count -gt 0
    }).Count -gt 0) {
        throw "An existing GitHub runner already uses the runner name $runnerName or the host label $hostName. Investigate it before installation."
    }
    # install.ps1 always adds the runner name as a label; the only other custom label is the host FQDN.
    $extraLabels = if ($hostName -ine $runnerName) { $hostName } else { '' }
    $labels = @($runnerName, $extraLabels) | Where-Object { $_ }
    Write-Output ("Runner name: $runnerName; labels: self-hosted, Windows, X64, {0}" -f ($labels -join ', '))

    $installerDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'GitHub-Runner-Client'
    if ($StrictBhargavaKerberos) {
        $stageMarker = [guid]::NewGuid().ToString('N')
        $stage = "C:\STA-Runner-Setup\kerberos-$stageMarker"
        $cmdHash = (Get-FileHash -LiteralPath (Join-Path $installerDir 'install.cmd') -Algorithm SHA256 -ErrorAction Stop).Hash
        $psHash = (Get-FileHash -LiteralPath (Join-Path $installerDir 'install.ps1') -Algorithm SHA256 -ErrorAction Stop).Hash
        try {
            Invoke-Command -Session $session -ArgumentList $stage, $stageMarker -ScriptBlock {
                param($path, $marker)
                $ErrorActionPreference = 'Stop'
                $parent = 'C:\STA-Runner-Setup'
                if (Test-Path -LiteralPath $parent) {
                    if ((Get-Item -LiteralPath $parent -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                        throw 'Staging parent is a reparse point.'
                    }
                } else { New-Item -ItemType Directory -Path $parent -ErrorAction Stop | Out-Null }
                if (Test-Path -LiteralPath $path) { throw 'The staging directory already exists.' }
                New-Item -ItemType Directory -Path $path -ErrorAction Stop | Out-Null
                try { [IO.File]::WriteAllText((Join-Path $path 'owner.txt'), $marker) }
                catch { Remove-Item -LiteralPath $path -ErrorAction Stop; throw }
            } -ErrorAction Stop
        } catch {
            Write-Output "Staging outcome uncertain; inspect $stage before retrying."
            throw
        }
        $stageOwned = $true
    } else {
        $stage = "C:\STA-Runner-Setup\$env:GITHUB_RUN_ID-$env:GITHUB_RUN_ATTEMPT"
        Invoke-Command -Session $session -ArgumentList $stage -ScriptBlock {
            param($path)
            if (Test-Path -LiteralPath $path) { throw 'The staging directory already exists.' }
            New-Item -ItemType Directory -Path $path -ErrorAction Stop | Out-Null
        }
    }
    foreach ($file in @('install.cmd', 'install.ps1')) {
        Copy-Item -LiteralPath (Join-Path $installerDir $file) -Destination $stage -ToSession $session -ErrorAction Stop
    }
    if ($StrictBhargavaKerberos) {
        Invoke-Command -Session $session -ArgumentList $stage, $cmdHash, $psHash -ScriptBlock {
            param($path, $expectedCmd, $expectedPs)
            $ErrorActionPreference = 'Stop'
            if ((Get-FileHash -LiteralPath (Join-Path $path 'install.cmd') -Algorithm SHA256).Hash -ine $expectedCmd -or
                (Get-FileHash -LiteralPath (Join-Path $path 'install.ps1') -Algorithm SHA256).Hash -ine $expectedPs) {
                throw 'Staged installer hash mismatch.'
            }
        } -ErrorAction Stop
    }

    $registration = Invoke-RestMethod -Method Post -Headers $headers -Uri "$baseUrl/registration-token"
    $token = [string]$registration.token
    if ([string]::IsNullOrWhiteSpace($token)) { throw 'GitHub returned an empty registration token.' }
    Write-Output "::add-mask::$token"
    $installScript = {
        param($path, $runnerName, $registrationToken, $repoUrl, $runnerLabels, $strict, $expectedHost, $expectedCmd, $expectedPs)
        if ($strict) {
            $ErrorActionPreference = 'Stop'
            if ($env:COMPUTERNAME -ine $expectedHost.Split('.')[0]) { throw 'Computer identity changed after preflight.' }
            $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
            if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Administrator required.' }
            $sut = [Environment]::GetEnvironmentVariable('TAF_SUT_NAME', 'Machine')
            if ([string]::IsNullOrWhiteSpace($sut) -or $sut.Trim() -cne $runnerName) { throw 'TAF_SUT_NAME changed after preflight.' }
            if (Test-Path -LiteralPath 'C:\actions-runner') { throw 'Runner directory appeared after preflight.' }
            if (@(Get-CimInstance Win32_Service -Filter "Name LIKE 'actions.runner.%'" -ErrorAction Stop).Count -gt 0) {
                throw 'Runner service appeared after preflight.'
            }
            if ((Get-FileHash -LiteralPath (Join-Path $path 'install.cmd') -Algorithm SHA256).Hash -ine $expectedCmd -or
                (Get-FileHash -LiteralPath (Join-Path $path 'install.ps1') -Algorithm SHA256).Hash -ine $expectedPs) {
                throw 'Staged installer hash mismatch.'
            }
        }
        if ($runnerLabels) {
            & (Join-Path $path 'install.cmd') $runnerName $registrationToken -RepoUrl $repoUrl -Labels $runnerLabels
        } else {
            & (Join-Path $path 'install.cmd') $runnerName $registrationToken -RepoUrl $repoUrl
        }
        if ($LASTEXITCODE -ne 0) { throw "Installer failed with exit code $LASTEXITCODE." }
        $service = @(Get-CimInstance Win32_Service -Filter "Name LIKE 'actions.runner.%'" |
            Where-Object { $_.Name -like "*.$runnerName" })
        if ($service.Count -ne 1 -or $service[0].State -ne 'Running') {
            throw 'The expected runner service was not found running. Investigate before retrying.'
        }
    }
    $installArguments = @($stage, $runnerName, $token, "https://github.com/$repository", $extraLabels)
    if ($StrictBhargavaKerberos) {
        $installArguments += @($true, $hostName, $cmdHash, $psHash)
    }
    Invoke-Command -Session $session -ArgumentList $installArguments -ScriptBlock $installScript -ErrorAction Stop
    $token = $null
    Write-Output "Runner $runnerName ($name) installed and its service is running. Check Settings > Actions > Runners to confirm it is Online."
}
finally {
    $token = $null
    $credential = $null
    $cleanupErrors = @()
    if ($session) {
        if ($stageOwned) {
            try {
                Invoke-Command -Session $session -ArgumentList $stage, $stageMarker -ScriptBlock {
                    param($path, $marker)
                    $ErrorActionPreference = 'Stop'
                    if (-not (Test-Path -LiteralPath $path)) { throw 'Staging directory disappeared.' }
                    if ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                        throw 'Staging directory is a reparse point.'
                    }
                    if ([IO.File]::ReadAllText((Join-Path $path 'owner.txt')) -cne $marker) { throw 'Staging marker mismatch.' }
                    foreach ($file in @('install.cmd', 'install.ps1', 'owner.txt')) {
                        $item = Join-Path $path $file
                        if (Test-Path -LiteralPath $item) { Remove-Item -LiteralPath $item -Force -ErrorAction Stop }
                    }
                    Remove-Item -LiteralPath $path -ErrorAction Stop
                } -ErrorAction Stop
            } catch { $cleanupErrors += "Staging cleanup failed; inspect $stage before retrying." }
        }
        try { Remove-PSSession -Session $session -ErrorAction Stop }
        catch { $cleanupErrors += "Session cleanup failed: $($_.Exception.Message)" }
    }
    if ($trustedChanged) {
        try {
            $currentTrusted = [string](Get-Item -Path $trustedPath -ErrorAction Stop).Value
            if ($currentTrusted -cne $newTrusted) { throw 'TrustedHosts changed concurrently; refusing to overwrite it.' }
            Set-Item -Path $trustedPath -Value $trustedBefore -Force -ErrorAction Stop
        } catch { $cleanupErrors += "TrustedHosts restore failed: $($_.Exception.Message)" }
    }
    if ($pinned) {
        try {
            $currentHosts = $hostsEncoding.GetString([IO.File]::ReadAllBytes($HostsFile))
            if (-not $currentHosts.Contains($pinEntry)) { throw 'The temporary hosts entry was changed or removed.' }
            [IO.File]::WriteAllBytes($HostsFile, $hostsEncoding.GetBytes($currentHosts.Replace($pinEntry, '')))
        } catch { $cleanupErrors += "Hosts-file cleanup failed: $($_.Exception.Message)" }
    }
    if ($cleanupErrors.Count -gt 0) { throw ($cleanupErrors -join '; ') }
}
