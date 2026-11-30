$deploymentScript = Join-Path $PSScriptRoot 'deploy-service-sidepc.ps1'

Describe 'Side PC deployment safeguards' {
    BeforeEach {
        $env:TARGET_REPOSITORY = 'philips-internal/STA-jenkinsToGithubActions'
        $env:SIDEPC_SYSTEM_NAME = 'TestPC'
        $env:SIDEPC_USERNAME = 'DOMAIN\test'
        $env:SIDEPC_PASSWORD = 'test-secret'
        $env:RUNNER_REGISTRATION_PAT = 'test-pat'
        $env:GITHUB_RUN_ID = '123'
        $env:GITHUB_RUN_ATTEMPT = '1'
        Mock Get-Content { '[{"name":"TestPC","host":"testpc.example.test","approved":true}]' }
        Mock Invoke-RestMethod {
            if ($Uri -like '*/registration-token') { return @{ token = 'temporary-token' } }
            if ($Uri -like '*?name=*') { return @{ runners = @(@{ name = 'TestPC'; status = 'online' }) } }
            return @{ runners = @() }
        }
        Mock New-PSSession {
            return [System.Runtime.Serialization.FormatterServices]::GetUninitializedObject(
                [System.Management.Automation.Runspaces.PSSession])
        }
        Mock Invoke-Command {
            if ($ScriptBlock.ToString() -like '*TAF_SUT_NAME*') { return 'TestPC' }
        }
        Mock Copy-Item {}
        Mock Remove-PSSession {}
        Mock Start-Sleep {}
    }

    It 'rejects a different repository' {
        $env:TARGET_REPOSITORY = 'other/repository'
        $failed = $false
        try { & $deploymentScript } catch { $failed = $true }
        $failed | Should Be $true
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It
    }

    It 'rejects unknown targets before accessing GitHub' {
        $env:SIDEPC_SYSTEM_NAME = 'Unknown'
        $failed = $false
        try { & $deploymentScript } catch { $failed = $true }
        $failed | Should Be $true
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It
    }

    It 'accepts an inventory entry even when its old approval flag is false' {
        Mock Get-Content { '[{"name":"TestPC","host":"testpc.example.test","approved":false}]' }
        & $deploymentScript
        Assert-MockCalled Invoke-RestMethod -Times 1 -Exactly -Scope It -ParameterFilter { $Uri -like '*/registration-token' }
    }

    It 'selects the requested host from a multi-entry inventory' {
        Mock Get-Content { '[{"name":"OtherPC","host":"other.example.test"},{"name":"TestPC","host":"testpc.example.test"}]' }
        & $deploymentScript
        Assert-MockCalled New-PSSession -Times 1 -Exactly -Scope It -ParameterFilter { $ComputerName -eq 'testpc.example.test' }
    }

    It 'rejects a target with a different machine identity before creating a token' {
        Mock Invoke-Command { return 'OtherPC' }
        { & $deploymentScript } | Should Throw
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Uri -like '*/registration-token' }
    }

    It 'rejects a missing credential before accessing GitHub' {
        $env:SIDEPC_PASSWORD = ''
        $failed = $false
        try { & $deploymentScript } catch { $failed = $true }
        $failed | Should Be $true
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It
    }

    It 'rejects duplicate inventory names' {
        Mock Get-Content { '[{"name":"TestPC","host":"first.example.test","approved":true},{"name":"testpc","host":"second.example.test","approved":true}]' }
        $failed = $false
        try { & $deploymentScript } catch { $failed = $true }
        $failed | Should Be $true
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It
    }

    It 'rejects a runner that is already registered' {
        Mock Invoke-RestMethod { return @{ runners = @(@{ name = 'TestPC'; labels = @() }) } }
        $failed = $false
        try { & $deploymentScript } catch { $failed = $true }
        $failed | Should Be $true
        Assert-MockCalled New-PSSession -Times 0 -Scope It
    }

    It 'stops when remote preflight fails, before creating a token' {
        Mock Invoke-Command { throw 'Existing runner service' }
        $failed = $false
        try { & $deploymentScript } catch { $failed = $true }
        $failed | Should Be $true
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It -ParameterFilter { $Uri -like '*/registration-token' }
    }

    It 'stops if token creation fails' {
        Mock Invoke-RestMethod {
            if ($Uri -like '*/registration-token') { throw 'Registration API failed' }
            return @{ runners = @() }
        }
        $failed = $false
        try { & $deploymentScript } catch { $failed = $true }
        $failed | Should Be $true
        Assert-MockCalled Invoke-Command -Times 1 -Exactly -Scope It
        Assert-MockCalled Remove-PSSession -Times 1 -Exactly -Scope It
    }

    It 'fails if the new runner never comes online' {
        Mock Invoke-RestMethod {
            if ($Uri -like '*/registration-token') { return @{ token = 'temporary-token' } }
            return @{ runners = @() }
        }
        $failed = $false
        try { & $deploymentScript } catch { $failed = $true }
        $failed | Should Be $true
        Assert-MockCalled Invoke-RestMethod -Times 12 -Exactly -Scope It -ParameterFilter { $Uri -like '*?name=*' }
    }

    It 'runs the installer remotely and verifies the runner' {
        & $deploymentScript
        Assert-MockCalled Invoke-Command -Times 2 -Exactly -Scope It
        Assert-MockCalled Invoke-RestMethod -Times 1 -Exactly -Scope It -ParameterFilter { $Uri -like '*/registration-token' }
        Assert-MockCalled Remove-PSSession -Times 1 -Exactly -Scope It
    }

    It 'passes the selected name and registration token to the remote installer' {
        $global:SidePcServiceChecks = 0
        $env:GITHUB_ACTIONS = 'false'
        Mock Get-Content {
            if ($LiteralPath -like '*install.ps1') {
                return 'param($RunnerName, $Token, $RepoUrl, $Labels, [switch]$DisableUpdate) if ($RunnerName -ne "TestPC" -or $Token -ne "temporary-token" -or $Labels -ne "STA-SidePC" -or -not $DisableUpdate) { throw "Incorrect installer arguments" }'
            }
            return '[{"name":"TestPC","host":"testpc.example.test","approved":false}]'
        }
        Mock Test-Path { $false }
        Mock New-Item {}
        Mock Get-CimInstance {
            $global:SidePcServiceChecks++
            if ($global:SidePcServiceChecks -gt 1) { return @{ Name = 'actions.runner.example.TestPC'; State = 'Running' } }
        }
        Mock Invoke-Command {
            if ($ScriptBlock.ToString() -like '*TAF_SUT_NAME*') { return 'TestPC' }
            & $ScriptBlock @ArgumentList
        }
        try {
            $output = @(& $deploymentScript)
            $output -join "`n" | Should Not Match 'temporary-token'
            Assert-MockCalled Get-CimInstance -Times 2 -Exactly -Scope It
        } finally {
            Remove-Variable SidePcServiceChecks -Scope Global
        }
    }
}
