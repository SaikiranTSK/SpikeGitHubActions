. (Join-Path $PSScriptRoot 'install-runner.ps1')

Describe 'Standalone Kerberos runner setup' {
    BeforeEach {
        $script:TargetName = 'Bhargava'
        $script:Mode = 'Install'
        $script:Confirmation = 'Bhargava'
        $script:RunnerVersion = '2.337.0'
        $script:RunnerSha256 = 'a' * 64
        $script:ConfigPath = Join-Path $TestDrive 'targets.json'
        $script:testConfig = @{
            repository = 'SaikiranTSK/SpikeGitHubActions'
            targets = @(@{
                name = 'Bhargava'; host = 'bhargava.example.test'
                approved = $true; transport = 'http'; port = 5985
            })
        }
        $script:testConfig | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $script:ConfigPath
        $env:OS = 'Windows_NT'
        $env:GITHUB_REF = 'refs/heads/main'
        $env:GITHUB_RUN_ATTEMPT = '1'
        $env:GITHUB_REPOSITORY = 'SaikiranTSK/SpikeGitHubActions'
        $env:KERBEROS_USERNAME = 'EXAMPLE\deployment'
        $env:KERBEROS_PASSWORD = 'mock-password'
        $env:RUNNER_ADMIN_TOKEN = 'mock-admin-token'
        $script:remoteAction = $null
        Mock New-PSSession {
            return [Runtime.Serialization.FormatterServices]::GetUninitializedObject(
                [Management.Automation.Runspaces.PSSession])
        }
        Mock Invoke-Command { $script:remoteAction = $ScriptBlock }
        Mock Remove-PSSession {}
        Mock Invoke-RestMethod {
            if ($Method -eq 'Post') { return @{ token = 'mock-registration-token' } }
            return @{ runners = @() }
        }
        Mock Invoke-WebRequest { [IO.File]::WriteAllText($OutFile, 'mock runner package') }
        Mock Get-FileHash { [pscustomobject]@{ Hash = 'a' * 64 } }
        Mock Copy-Item {}
    }

    It 'validates without staging, package downloads or token creation' {
        $script:Mode = 'Validate'
        $script:Confirmation = ''
        $script:RunnerVersion = ''
        $script:RunnerSha256 = ''
        $result = Invoke-KerberosRunnerSetup
        $result | Should Match 'Target unchanged'
        Assert-MockCalled New-PSSession -Times 1 -Exactly -Scope It -ParameterFilter {
            $Authentication -eq 'Kerberos' -and -not $UseSSL -and
            $ComputerName -eq 'bhargava.example.test' -and $Credential.UserName -eq 'EXAMPLE\deployment'
        }
        Assert-MockCalled Invoke-Command -Times 1 -Exactly -Scope It -ParameterFilter { $ArgumentList[0] -eq 'Preflight' }
        Assert-MockCalled Invoke-WebRequest -Times 0 -Scope It
        Assert-MockCalled Copy-Item -Times 0 -Scope It
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Method -eq 'Post' }
    }

    It 'rejects unapproved, duplicate, IP, short-host and invalid transport entries before remote access' {
        foreach ($case in @('unapproved', 'duplicate', 'ip', 'short', 'transport')) {
            $badConfig = @{
                repository = 'SaikiranTSK/SpikeGitHubActions'
                targets = @(@{ name = 'Bhargava'; host = 'bhargava.example.test'; approved = $true; transport = 'http'; port = 5985 })
            }
            if ($case -eq 'unapproved') { $badConfig.targets[0].approved = $false }
            if ($case -eq 'duplicate') { $badConfig.targets += $badConfig.targets[0] }
            if ($case -eq 'ip') { $badConfig.targets[0].host = '10.0.0.1' }
            if ($case -eq 'short') { $badConfig.targets[0].host = 'bhargava' }
            if ($case -eq 'transport') { $badConfig.targets[0].transport = 'ntlm' }
            $badConfig | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $script:ConfigPath
            { Invoke-KerberosRunnerSetup } | Should Throw
        }
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It
        Assert-MockCalled New-PSSession -Times 0 -Scope It
    }

    It 'requires repository binding, main, a fresh dispatch and exact install confirmation' {
        $env:GITHUB_REPOSITORY = 'other/repository'
        { Invoke-KerberosRunnerSetup } | Should Throw
        $env:GITHUB_REPOSITORY = 'SaikiranTSK/SpikeGitHubActions'
        $env:GITHUB_REF = 'refs/heads/feature'
        { Invoke-KerberosRunnerSetup } | Should Throw
        $env:GITHUB_REF = 'refs/heads/main'
        $env:GITHUB_RUN_ATTEMPT = '2'
        { Invoke-KerberosRunnerSetup } | Should Throw
        $env:GITHUB_RUN_ATTEMPT = '1'
        $script:Confirmation = 'bhargava'
        { Invoke-KerberosRunnerSetup } | Should Throw
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It
    }

    It 'does not fall back or create a token after a Kerberos failure' {
        Mock New-PSSession { throw 'Mock domain unavailable 0x80090311' }
        { Invoke-KerberosRunnerSetup } | Should Throw 'No fallback'
        Assert-MockCalled New-PSSession -Times 1 -Exactly -Scope It -ParameterFilter { $Authentication -eq 'Kerberos' }
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Method -eq 'Post' }
        Assert-MockCalled Copy-Item -Times 0 -Scope It
    }

    It 'stops on remote preflight failure before downloading or minting a token' {
        Mock Invoke-Command { throw 'Runner directory already exists' }
        { Invoke-KerberosRunnerSetup } | Should Throw 'already exists'
        Assert-MockCalled Invoke-WebRequest -Times 0 -Scope It
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Method -eq 'Post' }
        Assert-MockCalled Remove-PSSession -Times 1 -Exactly -Scope It
    }

    It 'executes remote guards and refuses a different computer, existing runner directory or service' {
        $originalComputer = $env:COMPUTERNAME
        $originalArchitecture = $env:PROCESSOR_ARCHITECTURE
        $env:COMPUTERNAME = 'BHARGAVA'
        $env:PROCESSOR_ARCHITECTURE = 'AMD64'
        $principal = [pscustomobject]@{}
        $principal | Add-Member -MemberType ScriptMethod -Name IsInRole -Value { return $true }
        Mock New-Object { return $principal } -ParameterFilter { $TypeName -eq 'Security.Principal.WindowsPrincipal' }
        Mock Invoke-Command { & $ScriptBlock @ArgumentList }
        Mock Test-Path { return $true } -ParameterFilter { $LiteralPath -eq 'C:\actions-runner' }
        try {
            { Invoke-KerberosRunnerSetup } | Should Throw 'Runner directory already exists'
            Mock Test-Path { return $false } -ParameterFilter { $LiteralPath -eq 'C:\actions-runner' }
            Mock Get-CimInstance { return [pscustomobject]@{ Name = 'actions.runner.old' } }
            { Invoke-KerberosRunnerSetup } | Should Throw 'existing runner service'
            $env:COMPUTERNAME = 'WRONG-PC'
            { Invoke-KerberosRunnerSetup } | Should Throw 'does not match'
        } finally {
            $env:COMPUTERNAME = $originalComputer
            $env:PROCESSOR_ARCHITECTURE = $originalArchitecture
        }
        Assert-MockCalled Invoke-WebRequest -Times 0 -Scope It
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Method -eq 'Post' }
    }

    It 'refuses a running portable runner or a non-administrator session during actual preflight' {
        $originalComputer = $env:COMPUTERNAME
        $originalArchitecture = $env:PROCESSOR_ARCHITECTURE
        $env:COMPUTERNAME = 'BHARGAVA'
        $env:PROCESSOR_ARCHITECTURE = 'AMD64'
        $principal = [pscustomobject]@{}
        $principal | Add-Member -MemberType ScriptMethod -Name IsInRole -Value { return $true }
        Mock New-Object { return $principal } -ParameterFilter { $TypeName -eq 'Security.Principal.WindowsPrincipal' }
        Mock Invoke-Command { & $ScriptBlock @ArgumentList }
        Mock Test-Path { return $false } -ParameterFilter { $LiteralPath -eq 'C:\actions-runner' }
        Mock Get-CimInstance { return @() }
        Mock Get-Process { return [pscustomobject]@{ ProcessName = 'Runner.Listener' } }
        try {
            { Invoke-KerberosRunnerSetup } | Should Throw 'existing runner service or process'
            $principal | Add-Member -MemberType ScriptMethod -Name IsInRole -Value { return $false } -Force
            { Invoke-KerberosRunnerSetup } | Should Throw 'administrator privileges'
        } finally {
            $env:COMPUTERNAME = $originalComputer
            $env:PROCESSOR_ARCHITECTURE = $originalArchitecture
        }
        Assert-MockCalled Invoke-WebRequest -Times 0 -Scope It
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Method -eq 'Post' }
    }

    It 'checks all GitHub runner pages and refuses a matching host label' {
        Mock Invoke-RestMethod {
            if ($Uri -like '*page=1') {
                return @{ runners = @(1..100 | ForEach-Object { @{ name = "other-$_"; labels = @() } }) }
            }
            return @{ runners = @(@{ name = 'legacy'; labels = @(@{ name = 'BHARGAVA.example.test' }) }) }
        }
        { Invoke-KerberosRunnerSetup } | Should Throw 'Nothing will be replaced'
        Assert-MockCalled New-PSSession -Times 0 -Scope It
        Assert-MockCalled Invoke-RestMethod -Times 2 -Exactly -Scope It
    }

    It 'requires a valid pinned checksum and rejects a corrupt download before staging or creating a token' {
        $script:RunnerSha256 = ''
        { Invoke-KerberosRunnerSetup } | Should Throw 'checksum'
        $script:RunnerSha256 = 'b' * 64
        { Invoke-KerberosRunnerSetup } | Should Throw 'checksum mismatch'
        Assert-MockCalled Invoke-Command -Times 0 -Scope It -ParameterFilter { $ArgumentList[0] -eq 'Stage' }
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Method -eq 'Post' }
    }

    It 'cleans up staging and refuses token creation if remote package verification fails' {
        Mock Invoke-Command {
            if ($ArgumentList[0] -eq 'Verify') { throw 'Remote package checksum mismatch' }
        }
        { Invoke-KerberosRunnerSetup } | Should Throw 'checksum mismatch'
        Assert-MockCalled Invoke-Command -Times 1 -Exactly -Scope It -ParameterFilter { $ArgumentList[0] -eq 'Cleanup' }
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Method -eq 'Post' }
    }

    It 'rechecks registration after staging to stop concurrent registrations' {
        $script:listCalls = 0
        Mock Invoke-RestMethod {
            $script:listCalls++
            if ($script:listCalls -eq 1) { return @{ runners = @() } }
            return @{ runners = @(@{ name = 'Bhargava'; labels = @() }) }
        }
        { Invoke-KerberosRunnerSetup } | Should Throw 'Nothing will be replaced'
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Method -eq 'Post' }
        Assert-MockCalled Invoke-Command -Times 1 -Exactly -Scope It -ParameterFilter { $ArgumentList[0] -eq 'Cleanup' }
    }

    It 'supports later approved PCs and HTTPS without changing the installer' {
        $script:testConfig.targets[0].name = 'TestPC02'
        $script:testConfig.targets[0].host = 'testpc02.example.test'
        $script:testConfig.targets[0].transport = 'https'
        $script:testConfig.targets[0].port = 5986
        $script:testConfig | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $script:ConfigPath
        $script:TargetName = 'TestPC02'
        $script:Confirmation = 'TestPC02'
        $result = Invoke-KerberosRunnerSetup
        ($result -join "`n") | Should Match 'TestPC02.*installed'
        Assert-MockCalled New-PSSession -Times 1 -Exactly -Scope It -ParameterFilter {
            $ComputerName -eq 'testpc02.example.test' -and $UseSSL -and $Port -eq 5986 -and $Authentication -eq 'Kerberos'
        }
        Assert-MockCalled Invoke-RestMethod -Times 1 -Exactly -Scope It -ParameterFilter { $Method -eq 'Post' }
        Assert-MockCalled Invoke-Command -Times 1 -Exactly -Scope It -ParameterFilter {
            $ArgumentList[0] -eq 'Install' -and $ArgumentList[4] -eq 'TestPC02' -and $ArgumentList[6] -eq 'mock-registration-token'
        }
        Assert-MockCalled Invoke-Command -Times 1 -Exactly -Scope It -ParameterFilter { $ArgumentList[0] -eq 'Cleanup' }
        Assert-MockCalled Remove-PSSession -Times 1 -Exactly -Scope It
    }

    It 'fails visibly on cleanup failure rather than returning success' {
        Mock Invoke-Command {
            if ($ArgumentList[0] -eq 'Cleanup') { throw 'Connection lost' }
        }
        { Invoke-KerberosRunnerSetup } | Should Throw 'Remote staging cleanup failed'
        Assert-MockCalled Remove-PSSession -Times 1 -Exactly -Scope It
    }
}
