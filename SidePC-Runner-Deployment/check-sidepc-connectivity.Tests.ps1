$checkScript = Join-Path $PSScriptRoot 'check-sidepc-connectivity.ps1'

Describe 'Read-only Side PC connectivity check' {
    BeforeEach {
        $env:SIDEPC_SYSTEM_NAME = 'TestPC'
        $env:SIDEPC_PASSWORD = 'test-secret'
        $env:SIDEPC_WINRM_PORT = '5986'
        $env:SIDEPC_WINRM_TRANSPORT = 'https'
        $env:SIDEPC_WINRM_AUTHENTICATION = 'Negotiate'
        $env:GITHUB_STEP_SUMMARY = ''
        Mock Get-Content { '[{"name":"TestPC","host":"testpc.example.test","username":"DOMAIN\\test","approved":true}]' }
        Mock Resolve-DnsName { [pscustomobject]@{ Type = 'A' } }
        Mock Test-NetConnection { $true }
        Mock New-PSSession {
            [System.Runtime.Serialization.FormatterServices]::GetUninitializedObject(
                [System.Management.Automation.Runspaces.PSSession])
        }
        Mock Invoke-Command { [pscustomobject]@{ Elevated = $true; SystemName = 'TestPC' } }
        Mock Remove-PSSession {}
        Mock Invoke-RestMethod {}
        Mock Copy-Item {}
    }

    It 'uses the selected inventory username for WinRM' {
        & $checkScript
        Assert-MockCalled New-PSSession -Times 1 -Exactly -Scope It -ParameterFilter {
            $Credential.UserName -eq 'DOMAIN\test'
        }
    }

    It 'selects the requested PC from a multi-entry inventory' {
        Mock Get-Content { '[{"name":"OtherPC","host":"other.example.test","username":"DOMAIN\\other","approved":true},{"name":"TestPC","host":"testpc.example.test","username":"DOMAIN\\test","approved":true}]' }
        & $checkScript
        Assert-MockCalled New-PSSession -Times 1 -Exactly -Scope It -ParameterFilter {
            $ComputerName -eq 'testpc.example.test' -and $Credential.UserName -eq 'DOMAIN\test'
        }
    }

    It 'rejects unapproved inventory before network access' {
        Mock Get-Content { '[{"name":"TestPC","host":"testpc.example.test","approved":false}]' }
        { & $checkScript } | Should Throw
        Assert-MockCalled Resolve-DnsName -Times 0 -Scope It
    }

    It 'rejects duplicate names before network access' {
        Mock Get-Content { '[{"name":"TestPC","host":"a.example.test","approved":true},{"name":"testpc","host":"b.example.test","approved":true}]' }
        { & $checkScript } | Should Throw
        Assert-MockCalled Resolve-DnsName -Times 0 -Scope It
    }

    It 'rejects insecure authentication configuration' {
        $env:SIDEPC_WINRM_TRANSPORT = 'http'
        { & $checkScript } | Should Throw
        Assert-MockCalled Resolve-DnsName -Times 0 -Scope It
    }

    It 'rejects an invalid port before network access' {
        $env:SIDEPC_WINRM_PORT = '65536'
        { & $checkScript } | Should Throw
        Assert-MockCalled Resolve-DnsName -Times 0 -Scope It
    }

    It 'stops when DNS fails' {
        Mock Resolve-DnsName { throw 'DNS failed' }
        { & $checkScript } | Should Throw
        Assert-MockCalled Test-NetConnection -Times 0 -Scope It
    }

    It 'stops when the WinRM port is unreachable' {
        Mock Test-NetConnection { $false }
        { & $checkScript } | Should Throw
        Assert-MockCalled New-PSSession -Times 0 -Scope It
    }

    It 'stops when authentication fails' {
        Mock New-PSSession { throw 'WinRM failed' }
        { & $checkScript } | Should Throw
        Assert-MockCalled Invoke-Command -Times 0 -Scope It
    }

    It 'rejects a non-elevated session and closes it' {
        Mock Invoke-Command { [pscustomobject]@{ Elevated = $false; SystemName = 'TestPC' } }
        { & $checkScript } | Should Throw
        Assert-MockCalled Remove-PSSession -Times 1 -Exactly -Scope It
    }

    It 'rejects a mismatched machine identity and closes the session' {
        Mock Invoke-Command { [pscustomobject]@{ Elevated = $true; SystemName = 'OtherPC' } }
        { & $checkScript } | Should Throw
        Assert-MockCalled Remove-PSSession -Times 1 -Exactly -Scope It
    }

    It 'rejects a missing machine identity' {
        Mock Invoke-Command { [pscustomobject]@{ Elevated = $true; SystemName = $null } }
        { & $checkScript } | Should Throw
        Assert-MockCalled Remove-PSSession -Times 1 -Exactly -Scope It
    }

    It 'checks and closes a valid session without copying or calling GitHub' {
        & $checkScript
        Assert-MockCalled Invoke-Command -Times 1 -Exactly -Scope It
        Assert-MockCalled Remove-PSSession -Times 1 -Exactly -Scope It
        Assert-MockCalled Invoke-RestMethod -Times 0 -Scope It
        Assert-MockCalled Copy-Item -Times 0 -Scope It
    }

    It 'rejects a missing username before network access' {
        Mock Get-Content { '[{"name":"TestPC","host":"testpc.example.test","approved":true}]' }
        { & $checkScript } | Should Throw
        Assert-MockCalled Resolve-DnsName -Times 0 -Scope It
    }
}
