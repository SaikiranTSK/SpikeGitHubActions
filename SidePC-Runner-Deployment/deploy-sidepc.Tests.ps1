$deploymentScript = Join-Path $PSScriptRoot 'deploy-sidepc.ps1'

Describe 'Side PC deployment safeguards' {
    BeforeEach {
        $env:TARGET_REPOSITORY = 'philips-internal/STA-jenkinsToGithubActions'
        $env:SIDEPC_ACTION = 'install'
        $global:SidePcTestSut = 'SUT01'
        $env:SIDEPC_SYSTEM_NAME = 'TestPC'
        $env:SIDEPC_PASSWORD = 'test-secret'
        $env:SIDEPC_CONNECTION = 'inventory'
        $env:SIDEPC_USER = ''
        $env:SIDEPC_HTTP_NEGOTIATE_INSTALL_AUTHORIZED = ''
        $env:RUNNER_REGISTRATION_PAT = 'test-pat'
        $env:GITHUB_RUN_ID = '123'
        $env:GITHUB_RUN_ATTEMPT = '1'
        $global:SidePcTestHosts = Join-Path $TestDrive "hosts-$([guid]::NewGuid().ToString('N'))"
        [IO.File]::WriteAllText($global:SidePcTestHosts, "127.0.0.1`tlocalhost`r`n")
        # Before pinning, the hostname resolves to a room address and the PGN address.
        $global:SidePcTestResolver = {
            param($n)
            if ([IO.File]::ReadAllText($global:SidePcTestHosts) -match [regex]::Escape($n)) { @('10.0.0.1') }
            else { @('10.0.0.2', '10.0.0.1') }
        }
        $global:SidePcTestEntry = '{"name":"TestPC","host":"testpc.example.test","username":"DOMAIN\\test","winrmPort":5985,"winrmTransport":"http","winrmAuthentication":"Kerberos","pgnAddress":"10.0.0.1","approved":true}'
        Mock Get-Content { "[$global:SidePcTestEntry]" }
        Mock Invoke-RestMethod {
            if ($Uri -like '*/registration-token') { return @{ token = 'temporary-token' } }
            return @{ runners = @() }
        }
        Mock Test-NetConnection { [pscustomobject]@{ TcpTestSucceeded = $true } }
        Mock New-PSSession {
            return [System.Runtime.Serialization.FormatterServices]::GetUninitializedObject(
                [System.Management.Automation.Runspaces.PSSession])
        }
        Mock Invoke-Command {
            if ($ScriptBlock.ToString() -like '*TAF_SUT_NAME*') { return $global:SidePcTestSut }
        }
        Mock Copy-Item {}
        Mock Remove-PSSession {}
        Mock Start-Sleep {}
        $global:SidePcTrusted = 'existing-host'
        Mock Get-Item { [pscustomobject]@{ Value = $global:SidePcTrusted } } -ParameterFilter { $Path -eq 'WSMan:\localhost\Client\TrustedHosts' }
        Mock Set-Item { $global:SidePcTrusted = $Value } -ParameterFilter { $Path -eq 'WSMan:\localhost\Client\TrustedHosts' }
    }

    AfterAll {
        Remove-Variable -Scope Global -Name SidePcTestHosts, SidePcTestEntry, SidePcTestResolver, SidePcTestSut, SidePcTrusted, SidePcOriginalComputer -ErrorAction SilentlyContinue
    }

    function Invoke-Deployment {
        & $deploymentScript -HostsFile $global:SidePcTestHosts -ResolveHost $global:SidePcTestResolver
    }

    function Test-DeploymentFails {
        try { Invoke-Deployment | Out-Null } catch { return $true }
        return $false
    }

    function Set-BhargavaException {
        $env:SIDEPC_SYSTEM_NAME = 'Bhargava_BLR'
        $env:SIDEPC_CONNECTION = 'bhargava-http-negotiate'
        $env:SIDEPC_HTTP_NEGOTIATE_INSTALL_AUTHORIZED = 'true'
        $env:SIDEPC_USER = 'DOMAIN\approved-user'
        $global:SidePcTestEntry = '{"name":"Bhargava_BLR","host":"INGBTCPIC5DT152.code1.emi.philips.com","username":"DOMAIN\\inventory","winrmPort":5985,"winrmTransport":"http","winrmAuthentication":"Kerberos","pgnAddress":"10.232.113.161","approved":true}'
        $global:SidePcTestResolver = {
            param($n)
            if ([IO.File]::ReadAllText($global:SidePcTestHosts) -match [regex]::Escape($n)) { @('10.232.113.161') }
            else { @('10.0.0.2', '10.232.113.161') }
        }
    }

    function Set-BhargavaKerberos {
        Set-BhargavaException
        $env:SIDEPC_CONNECTION = 'inventory'
    }

    It 'uses only explicit HTTP Kerberos for the strict Bhargava installation' {
        Set-BhargavaKerberos
        & $deploymentScript -HostsFile $global:SidePcTestHosts -ResolveHost $global:SidePcTestResolver -StrictBhargavaKerberos | Out-Null
        Assert-MockCalled New-PSSession -Times 1 -Exactly -Scope It -ParameterFilter {
            $Authentication -eq 'Kerberos' -and -not $UseSSL -and
            $ComputerName -eq 'INGBTCPIC5DT152.code1.emi.philips.com'
        }
        Assert-MockCalled Set-Item -Times 0 -Scope It
        Assert-MockCalled Invoke-RestMethod -Times 1 -Exactly -Scope It -ParameterFilter { $Uri -like '*/registration-token' }
        Assert-MockCalled Invoke-Command -Times 1 -Exactly -Scope It -ParameterFilter {
            $ArgumentList.Count -eq 9 -and $ArgumentList[1] -eq 'SUT01' -and
            $ArgumentList[5] -eq $true -and $ArgumentList[7] -match '^[A-Fa-f0-9]{64}$' -and
            $ArgumentList[8] -match '^[A-Fa-f0-9]{64}$' -and $ScriptBlock.ToString() -like '*Runner service appeared after preflight*'
        }
        Assert-MockCalled Invoke-Command -Times 1 -Exactly -Scope It -ParameterFilter { $ScriptBlock.ToString() -like '*Staging marker mismatch*' }
        [IO.File]::ReadAllText($global:SidePcTestHosts) | Should Be "127.0.0.1`tlocalhost`r`n"
    }

    It 'rejects strict Kerberos on the wrong target, authentication, or rerun before contacting GitHub' {
        Set-BhargavaKerberos
        foreach ($change in @('target', 'auth', 'retry')) {
            Set-BhargavaKerberos
            $env:GITHUB_RUN_ATTEMPT = '1'
            if ($change -eq 'target') { $global:SidePcTestEntry = $global:SidePcTestEntry.Replace('10.232.113.161', '10.232.113.162') }
            if ($change -eq 'auth') { $global:SidePcTestEntry = $global:SidePcTestEntry.Replace('"Kerberos"', '"Negotiate"') }
            if ($change -eq 'retry') { $env:GITHUB_RUN_ATTEMPT = '2' }
            $failed = try {
                & $deploymentScript -HostsFile $global:SidePcTestHosts -ResolveHost $global:SidePcTestResolver -StrictBhargavaKerberos | Out-Null
                $false
            } catch { $true }
            $failed | Should Be $true
        }
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It
    }

    It 'does not stage or request a token if strict Kerberos preflight finds an existing runner' {
        Set-BhargavaKerberos
        Mock Invoke-Command { throw 'Existing runner service' }
        $failed = try {
            & $deploymentScript -HostsFile $global:SidePcTestHosts -ResolveHost $global:SidePcTestResolver -StrictBhargavaKerberos | Out-Null
            $false
        } catch { $true }
        $failed | Should Be $true
        Assert-MockCalled Copy-Item -Times 0 -Scope It
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Uri -like '*/registration-token' }
        [IO.File]::ReadAllText($global:SidePcTestHosts) | Should Be "127.0.0.1`tlocalhost`r`n"
    }

    It 'does not fall back when strict Kerberos authentication fails' {
        Set-BhargavaKerberos
        Mock New-PSSession { throw 'Kerberos authentication failed' }
        $previousGitHubEnv = [Environment]::GetEnvironmentVariable('GITHUB_ENV')
        $env:GITHUB_ENV = Join-Path $TestDrive 'kerberos-env'
        try {
            $failed = try {
                & $deploymentScript -HostsFile $global:SidePcTestHosts -ResolveHost $global:SidePcTestResolver -StrictBhargavaKerberos | Out-Null
                $false
            } catch { $true }
            [IO.File]::ReadAllText($env:GITHUB_ENV) | Should Match 'SIDEPC_KERBEROS_SESSION_FAILED=true'
        } finally { [Environment]::SetEnvironmentVariable('GITHUB_ENV', $previousGitHubEnv) }
        $failed | Should Be $true
        Assert-MockCalled New-PSSession -Times 1 -Exactly -Scope It -ParameterFilter { $Authentication -eq 'Kerberos' }
        Assert-MockCalled Set-Item -Times 0 -Scope It
        Assert-MockCalled Copy-Item -Times 0 -Scope It
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Uri -like '*/registration-token' }
    }

    It 'does not schedule Kerberos diagnostics when the remote preflight fails' {
        Set-BhargavaKerberos
        $previousGitHubEnv = [Environment]::GetEnvironmentVariable('GITHUB_ENV')
        $env:GITHUB_ENV = Join-Path $TestDrive 'preflight-env'
        Mock Invoke-Command { throw 'Existing runner service' }
        try {
            $failed = try {
                & $deploymentScript -HostsFile $global:SidePcTestHosts -ResolveHost $global:SidePcTestResolver -StrictBhargavaKerberos | Out-Null
                $false
            } catch { $true }
            $failed | Should Be $true
            Test-Path -LiteralPath $env:GITHUB_ENV | Should Be $false
        } finally { [Environment]::SetEnvironmentVariable('GITHUB_ENV', $previousGitHubEnv) }
    }

    It 'checks a fresh runner list before staging in strict Kerberos mode' {
        Set-BhargavaKerberos
        $global:SidePcListCalls = 0
        Mock Invoke-RestMethod {
            $global:SidePcListCalls++
            if ($global:SidePcListCalls -eq 1) { return @{ runners = @() } }
            return @{ runners = @(@{ name = 'SUT01'; labels = @() }) }
        }
        $failed = try {
            & $deploymentScript -HostsFile $global:SidePcTestHosts -ResolveHost $global:SidePcTestResolver -StrictBhargavaKerberos | Out-Null
            $false
        } catch { $true }
        $failed | Should Be $true
        Assert-MockCalled Copy-Item -Times 0 -Scope It
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Uri -like '*/registration-token' }
    }

    It 'cleans up owned staging and does not request a token when staged hashes differ' {
        Set-BhargavaKerberos
        Mock Invoke-Command {
            if ($ScriptBlock.ToString() -like '*expectedCmd*' -and $ScriptBlock.ToString() -notlike '*registrationToken*') {
                throw 'Staged installer hash mismatch.'
            }
            if ($ScriptBlock.ToString() -like '*TAF_SUT_NAME*') { return $global:SidePcTestSut }
        }
        $failed = try {
            & $deploymentScript -HostsFile $global:SidePcTestHosts -ResolveHost $global:SidePcTestResolver -StrictBhargavaKerberos | Out-Null
            $false
        } catch { $true }
        $failed | Should Be $true
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Uri -like '*/registration-token' }
        Assert-MockCalled Invoke-Command -Times 1 -Exactly -Scope It -ParameterFilter { $ScriptBlock.ToString() -like '*Staging marker mismatch*' }
    }

    It 'requires installation-specific approval and an account before accessing GitHub' {
        Set-BhargavaException
        $env:SIDEPC_HTTP_NEGOTIATE_INSTALL_AUTHORIZED = ''
        Test-DeploymentFails | Should Be $true
        $env:SIDEPC_HTTP_NEGOTIATE_INSTALL_AUTHORIZED = 'true'
        $env:SIDEPC_USER = ''
        Test-DeploymentFails | Should Be $true
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It
    }

    It 'restricts the exception to the approved Bhargava endpoint' {
        $env:SIDEPC_CONNECTION = 'bhargava-http-negotiate'
        $env:SIDEPC_HTTP_NEGOTIATE_INSTALL_AUTHORIZED = 'true'
        $env:SIDEPC_USER = 'DOMAIN\approved-user'
        Test-DeploymentFails | Should Be $true
        Set-BhargavaException
        $global:SidePcTestEntry = $global:SidePcTestEntry.Replace('10.232.113.161', '10.232.113.162')
        Test-DeploymentFails | Should Be $true
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It
    }

    It 'uses HTTP Negotiate with the approved account and restores TrustedHosts and hosts' {
        Set-BhargavaException
        Invoke-Deployment | Out-Null
        Assert-MockCalled New-PSSession -Times 1 -Exactly -Scope It -ParameterFilter {
            $Authentication -eq 'Negotiate' -and -not $UseSSL -and
            $ComputerName -eq 'INGBTCPIC5DT152.code1.emi.philips.com' -and $Credential.UserName -eq 'DOMAIN\approved-user'
        }
        Assert-MockCalled Invoke-RestMethod -Times 1 -Exactly -Scope It -ParameterFilter { $Uri -like '*/registration-token' }
        $global:SidePcTrusted | Should Be 'existing-host'
        [IO.File]::ReadAllText($global:SidePcTestHosts) | Should Be "127.0.0.1`tlocalhost`r`n"
    }

    It 'restores both settings when existing runner preflight fails before staging or token creation' {
        Set-BhargavaException
        Mock Invoke-Command { throw 'Existing runner service' }
        Test-DeploymentFails | Should Be $true
        Assert-MockCalled Copy-Item -Times 0 -Scope It
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Uri -like '*/registration-token' }
        $global:SidePcTrusted | Should Be 'existing-host'
        [IO.File]::ReadAllText($global:SidePcTestHosts) | Should Be "127.0.0.1`tlocalhost`r`n"
    }

    It 'rejects the actual remote preflight when a runner directory or service exists' {
        Set-BhargavaException
        $global:SidePcOriginalComputer = $env:COMPUTERNAME
        $env:COMPUTERNAME = 'INGBTCPIC5DT152'
        Mock New-Object {
            $principal = [pscustomobject]@{}
            $principal | Add-Member -MemberType ScriptMethod -Name IsInRole -Value { return $true }
            return $principal
        } -ParameterFilter { $TypeName -eq 'Security.Principal.WindowsPrincipal' }
        Mock Invoke-Command { & $ScriptBlock @ArgumentList }
        try {
            Mock Test-Path { return $true } -ParameterFilter { $LiteralPath -eq 'C:\actions-runner' }
            $failure = try { Invoke-Deployment | Out-Null; '' } catch { $_.Exception.Message }
            $failure | Should Match 'C:\\actions-runner already exists'
            Mock Test-Path { return $false } -ParameterFilter { $LiteralPath -eq 'C:\actions-runner' }
            Mock Get-CimInstance { return [pscustomobject]@{ Name = 'actions.runner.existing' } }
            $failure = try { Invoke-Deployment | Out-Null; '' } catch { $_.Exception.Message }
            $failure | Should Match 'An Actions runner service already exists'
        } finally {
            $env:COMPUTERNAME = $global:SidePcOriginalComputer
        }
        Assert-MockCalled Copy-Item -Times 0 -Scope It
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Uri -like '*/registration-token' }
        $global:SidePcTrusted | Should Be 'existing-host'
        [IO.File]::ReadAllText($global:SidePcTestHosts) | Should Be "127.0.0.1`tlocalhost`r`n"
    }

    It 'restores both settings when the authenticated session cannot be established' {
        Set-BhargavaException
        Mock New-PSSession { throw 'Authentication failed' }
        Test-DeploymentFails | Should Be $true
        $global:SidePcTrusted | Should Be 'existing-host'
        [IO.File]::ReadAllText($global:SidePcTestHosts) | Should Be "127.0.0.1`tlocalhost`r`n"
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Uri -like '*/registration-token' }
    }

    It 'does not modify an existing TrustedHosts entry' {
        Set-BhargavaException
        $global:SidePcTrusted = 'existing-host, INGBTCPIC5DT152.code1.emi.philips.com'
        Invoke-Deployment | Out-Null
        Assert-MockCalled Set-Item -Times 0 -Scope It
        $global:SidePcTrusted | Should Be 'existing-host, INGBTCPIC5DT152.code1.emi.philips.com'
    }

    It 'checks the connected computer name before staging or token creation' {
        Set-BhargavaException
        Mock Invoke-Command {
            if ($ScriptBlock.ToString() -like '*expectedComputer*') {
                $env:COMPUTERNAME = 'unexpected-computer'
                try { & $ScriptBlock @ArgumentList }
                finally { $env:COMPUTERNAME = $global:SidePcOriginalComputer }
            }
        }
        $global:SidePcOriginalComputer = $env:COMPUTERNAME
        Test-DeploymentFails | Should Be $true
        Assert-MockCalled Copy-Item -Times 0 -Scope It
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Uri -like '*/registration-token' }
        $global:SidePcTrusted | Should Be 'existing-host'
        [IO.File]::ReadAllText($global:SidePcTestHosts) | Should Be "127.0.0.1`tlocalhost`r`n"
    }

    It 'keeps concurrent TrustedHosts changes but still removes the hosts pin' {
        Set-BhargavaException
        Mock Invoke-Command { $global:SidePcTrusted = 'concurrent-change'; throw 'Existing runner service' }
        Test-DeploymentFails | Should Be $true
        $global:SidePcTrusted | Should Be 'concurrent-change'
        [IO.File]::ReadAllText($global:SidePcTestHosts) | Should Be "127.0.0.1`tlocalhost`r`n"
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Uri -like '*/registration-token' }
    }

    It 'rejects a different repository' {
        $env:TARGET_REPOSITORY = 'other/repository'
        Test-DeploymentFails | Should Be $true
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It
    }

    It 'rejects lifecycle actions that are not implemented yet' {
        foreach ($action in @('update', 'uninstall', 'Install', '')) {
            $env:SIDEPC_ACTION = $action
            Test-DeploymentFails | Should Be $true
        }
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It
    }

    It 'rejects unknown targets before accessing GitHub' {
        $env:SIDEPC_SYSTEM_NAME = 'Unknown'
        Test-DeploymentFails | Should Be $true
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It
    }

    It 'rejects unapproved inventory entries' {
        $global:SidePcTestEntry = $global:SidePcTestEntry.Replace('"approved":true', '"approved":false')
        Test-DeploymentFails | Should Be $true
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It
    }

    It 'rejects a missing credential before accessing GitHub' {
        $env:SIDEPC_PASSWORD = ''
        Test-DeploymentFails | Should Be $true
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It
    }

    It 'rejects duplicate inventory names' {
        Mock Get-Content { "[$global:SidePcTestEntry,$($global:SidePcTestEntry.Replace('"TestPC"', '"testpc"'))]" }
        Test-DeploymentFails | Should Be $true
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It
    }

    It 'rejects entries without an approved PGN address or with HTTP Negotiate' {
        $original = $global:SidePcTestEntry
        foreach ($entry in @(
            $original.Replace(',"pgnAddress":"10.0.0.1"', ''),
            $original.Replace('"10.0.0.1"', '"testpc.example.test"'),
            $original.Replace('"Kerberos"', '"Negotiate"'),
            $original.Replace('"testpc.example.test"', '"testpc"'))) {
            $global:SidePcTestEntry = $entry
            Test-DeploymentFails | Should Be $true
        }
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It
    }

    It 'rejects a runner that is already registered' {
        Mock Invoke-RestMethod { return @{ runners = @(@{ name = 'TestPC'; labels = @() }) } }
        Test-DeploymentFails | Should Be $true
        Assert-MockCalled New-PSSession -Times 0 -Scope It
    }

    It 'stops when the PGN address is not a DNS answer for the hostname' {
        $global:SidePcTestResolver = { param($n) @('10.0.0.2') }
        Test-DeploymentFails | Should Be $true
        Assert-MockCalled New-PSSession -Times 0 -Scope It
        [IO.File]::ReadAllText($global:SidePcTestHosts) | Should Be "127.0.0.1`tlocalhost`r`n"
    }

    It 'stops when WinRM is unreachable at the PGN address' {
        Mock Test-NetConnection { [pscustomobject]@{ TcpTestSucceeded = $false } }
        Test-DeploymentFails | Should Be $true
        Assert-MockCalled Test-NetConnection -Times 1 -Exactly -Scope It -ParameterFilter { $ComputerName -eq '10.0.0.1' -and $Port -eq 5985 }
        Assert-MockCalled New-PSSession -Times 0 -Scope It
    }

    It 'refuses to override an existing hosts entry for the Side PC' {
        [IO.File]::AppendAllText($global:SidePcTestHosts, "10.0.0.2 testpc.example.test`r`n")
        Test-DeploymentFails | Should Be $true
        Assert-MockCalled New-PSSession -Times 0 -Scope It
    }

    It 'stops and removes the pin when it does not take effect' {
        $global:SidePcTestResolver = { param($n) @('10.0.0.2', '10.0.0.1') }
        Test-DeploymentFails | Should Be $true
        Assert-MockCalled New-PSSession -Times 0 -Scope It
        [IO.File]::ReadAllText($global:SidePcTestHosts) | Should Not Match 'testpc'
    }

    It 'stops when remote preflight fails, before creating a token' {
        Mock Invoke-Command { throw 'Existing runner service' }
        Test-DeploymentFails | Should Be $true
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Uri -like '*/registration-token' }
        [IO.File]::ReadAllText($global:SidePcTestHosts) | Should Not Match 'testpc'
    }

    It 'stops if token creation fails' {
        Mock Invoke-RestMethod {
            if ($Uri -like '*/registration-token') { throw 'Registration API failed' }
            return @{ runners = @() }
        }
        Test-DeploymentFails | Should Be $true
        Assert-MockCalled Invoke-Command -Times 2 -Exactly -Scope It
        Assert-MockCalled Remove-PSSession -Times 1 -Exactly -Scope It
    }

    It 'succeeds once the service is running without polling GitHub for online status' {
        $output = Invoke-Deployment
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Uri -like '*?name=*' }
        Assert-MockCalled Start-Sleep -Times 0 -Scope It -ParameterFilter { $Seconds -eq 5 }
        ($output -join "`n") | Should Match 'installed and its service is running'
    }

    It 'stops before creating a token when TAF_SUT_NAME is missing or not a valid label' {
        foreach ($value in @($null, '', '  ', 'bad,label', 'has space')) {
            $global:SidePcTestSut = $value
            Test-DeploymentFails | Should Be $true
        }
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Uri -like '*/registration-token' }
        Assert-MockCalled Copy-Item -Times 0 -Scope It
    }

    It 'stops when an existing runner already uses the TAF_SUT_NAME label' {
        Mock Invoke-RestMethod {
            if ($Uri -like '*/registration-token') { return @{ token = 'temporary-token' } }
            return @{ runners = @(@{ name = 'Other'; labels = @(@{ name = 'sut01' }) }) }
        }
        Test-DeploymentFails | Should Be $true
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Uri -like '*/registration-token' }
        Assert-MockCalled Copy-Item -Times 0 -Scope It
    }

    It 'stops when an existing runner already has the host FQDN label' {
        Mock Invoke-RestMethod {
            if ($Uri -like '*/registration-token') { return @{ token = 'temporary-token' } }
            return @{ runners = @(@{ name = 'Other'; labels = @(@{ name = 'TESTPC.example.test' }) }) }
        }
        Test-DeploymentFails | Should Be $true
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Uri -like '*/registration-token' }
    }

    It 'names the runner TAF_SUT_NAME and labels it only with the host FQDN' {
        $output = Invoke-Deployment
        Assert-MockCalled Invoke-Command -Times 1 -Exactly -Scope It -ParameterFilter {
            $ArgumentList.Count -eq 5 -and $ArgumentList[1] -ceq 'SUT01' -and $ArgumentList[4] -ceq 'testpc.example.test'
        }
        ($output -join "`n") | Should Match 'differs from the inventory name TestPC'
    }

    It 'uses TAF_SUT_NAME as the runner name when it matches the inventory name' {
        $global:SidePcTestSut = 'testpc'
        Invoke-Deployment | Out-Null
        Assert-MockCalled Invoke-Command -Times 1 -Exactly -Scope It -ParameterFilter {
            $ArgumentList.Count -eq 5 -and $ArgumentList[1] -ceq 'testpc' -and $ArgumentList[4] -ceq 'testpc.example.test'
        }
    }

    It 'connects by hostname through the pinned PGN address, installs, verifies and unpins' {
        Mock ConvertTo-SecureString { throw 'Module could not be loaded' }
        Invoke-Deployment | Out-Null
        Assert-MockCalled New-PSSession -Times 1 -Exactly -Scope It -ParameterFilter {
            $ComputerName -eq 'testpc.example.test' -and $Port -eq 5985 -and $Authentication -eq 'Kerberos' -and
            -not $UseSSL -and $Credential.UserName -eq 'DOMAIN\test' -and
            $Credential.GetNetworkCredential().Password -eq 'test-secret'
        }
        Assert-MockCalled Copy-Item -Times 2 -Exactly -Scope It
        Assert-MockCalled Invoke-RestMethod -Times 1 -Exactly -Scope It -ParameterFilter { $Uri -like '*/registration-token' }
        Assert-MockCalled Remove-PSSession -Times 1 -Exactly -Scope It
        $hosts = [IO.File]::ReadAllText($global:SidePcTestHosts)
        $hosts | Should Match 'localhost'
        $hosts | Should Not Match 'testpc'
    }
}